//! HTTP/1.1 on std sockets: the loopback control server with its routes. (The upstream MCP client
//! is `external.rs`.)

use std::collections::{HashMap, HashSet, VecDeque};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::thread;
use std::time::Duration;

use rustls::{ServerConnection, StreamOwned};
use serde_json::{json, Value};

use crate::attach::client::{dial_loop, mint_detailed, DialGrant, DialTuning};
use crate::attach::store;
use crate::attach::{
    grant_json, new_grant_id, now_epoch_secs, valid_session, GrantInfo, Registry, GRANT_COUNTER,
};
use crate::auth::AuthPolicy;
use crate::direct_bind::{self, CliFn, TlsHolder, WhoIs, WhoIsMode};
use crate::mcp::{answer_request, error_response, parse_request_bytes, UPSTREAMS};

/// How often direct bind retries while the tailnet address or certificate is not ready.
const DIRECT_BIND_RETRY: Duration = Duration::from_secs(30);

// ---------------------------------------------------------------------------
// HTTP control server
// ---------------------------------------------------------------------------

pub fn serve() {
    // The lease ceiling is an operator choice made at start; a bad value stops the daemon before it binds.
    let lease = match crate::lease_cap::Config::from_env() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(64);
        }
    };
    let bind = std::env::var("BIND").unwrap_or_else(|_| "127.0.0.1:8790".to_string());
    let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
    match store::init_from_env() {
        Some(path) => eprintln!("grants: persisted at {}", path.display()),
        None => eprintln!("grants: persistence off (MCP_GRANTS_FILE=off)"),
    }
    match crate::audit::init_from_env() {
        Some(path) => eprintln!("audit: profile mappings recorded at {}", path.display()),
        None => eprintln!("audit: off (MCP_AUDIT_FILE=off)"),
    }
    let policy: Arc<AuthPolicy> = match AuthPolicy::from_env() {
        Ok(p) => Arc::new(p),
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(2);
        }
    };
    eprintln!("auth: {}", policy.describe());
    let direct = match direct_bind::Config::from_env() {
        Ok(d) => d,
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(2);
        }
    };
    // The router picks the browser backend (managed child or external listener) and may exit 64.
    let ups = crate::backend::build_for_daemon(&crate::backend::EnvIn::from_env());
    if let Ok(mut g) = UPSTREAMS.lock() {
        *g = ups;
    }

    let listener = match TcpListener::bind(&bind) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("failed to bind {bind}: {e}");
            std::process::exit(1);
        }
    };
    eprintln!("reverse-attach control server listening on {bind}");
    resume_grants(&registry);
    let sessions = Arc::new(McpSessions::default());
    if let Some(cfg) = direct {
        start_direct(cfg, &registry, &policy, &sessions, lease);
    }

    for stream in listener.incoming() {
        match stream {
            Ok(s) => {
                let reg = registry.clone();
                let pol = policy.clone();
                let ses = sessions.clone();
                let peer_is_loopback = s.peer_addr().map(|a| a.ip().is_loopback()).unwrap_or(false);
                let _ = s.set_read_timeout(Some(Duration::from_secs(30)));
                thread::spawn(move || {
                    if let Err(e) = handle_conn(s, reg, pol, &ses, peer_is_loopback, None, lease) {
                        eprintln!("connection error: {e}");
                    }
                });
            }
            Err(e) => eprintln!("accept error: {e}"),
        }
    }
}

/// Per-connection context for the standalone tailnet listener.
struct DirectCtx {
    peer: SocketAddr,
    cfg: direct_bind::Config,
    whois: Arc<WhoIs>,
    audit_path: Option<PathBuf>,
}

fn start_direct(
    cfg: direct_bind::Config,
    registry: &Registry,
    policy: &Arc<AuthPolicy>,
    sessions: &Arc<McpSessions>,
    lease: crate::lease_cap::Config,
) {
    let holder: TlsHolder = Arc::new(RwLock::new(None));
    let cli: Arc<CliFn> = Arc::new(direct_bind::tailscale_cli);
    let cert_dir = match direct_bind::cert_dir() {
        Ok(dir) => dir,
        Err(e) => {
            eprintln!("direct-bind: disabled: {e}");
            return;
        }
    };
    direct_bind::spawn_renewal(holder.clone(), cli.clone(), cert_dir);
    let whois = Arc::new(WhoIs::new(cli));
    let audit_path = direct_audit_path();
    if let Some(path) = &audit_path {
        eprintln!("direct-bind: whois audit records at {}", path.display());
    }
    eprintln!(
        "direct-bind: enabled on tailnet port {} (whois {})",
        cfg.port,
        match cfg.mode {
            WhoIsMode::Audit => "audit",
            WhoIsMode::Enforce => "enforce",
        }
    );
    let registry = registry.clone();
    let policy = policy.clone();
    let sessions = sessions.clone();
    thread::spawn(move || {
        accept_direct(
            cfg, holder, whois, audit_path, registry, policy, sessions, lease,
        )
    });
}

fn direct_audit_path() -> Option<PathBuf> {
    match std::env::var("MCP_DIRECT_AUDIT_FILE") {
        Ok(v) if v == "off" => None,
        Ok(v) if !v.trim().is_empty() => Some(PathBuf::from(v)),
        _ => {
            let base = std::env::var_os("XDG_CONFIG_HOME")
                .filter(|v| !v.is_empty())
                .map(PathBuf::from)
                .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))?;
            Some(base.join("oab-computer/direct-whois.jsonl"))
        }
    }
}

fn append_audit(path: Option<&std::path::Path>, record: &Value) {
    let Some(path) = path else { return };
    if let Err(e) = crate::audit::append(path, record) {
        eprintln!(
            "direct-bind: could not append whois audit {}: {e}",
            path.display()
        );
    }
}

/// Accept loop for the standalone listener. Binding and certificate startup are retried inside
/// the process: Tailscale may not be up when the user service starts, but later readiness must not
/// require a daemon restart.
#[allow(clippy::too_many_arguments)]
fn accept_direct(
    cfg: direct_bind::Config,
    holder: TlsHolder,
    whois: Arc<WhoIs>,
    audit_path: Option<PathBuf>,
    registry: Registry,
    policy: Arc<AuthPolicy>,
    sessions: Arc<McpSessions>,
    lease: crate::lease_cap::Config,
) {
    let cli: Arc<CliFn> = Arc::new(direct_bind::tailscale_cli);
    loop {
        let tls_ready = holder.read().unwrap_or_else(|p| p.into_inner()).is_some();
        if !tls_ready {
            thread::sleep(DIRECT_BIND_RETRY);
            continue;
        }
        let ip = match direct_bind::tailnet_ipv4(&*cli) {
            Ok(ip) => ip,
            Err(e) => {
                eprintln!("direct-bind: no tailnet IPv4 yet: {e}");
                thread::sleep(DIRECT_BIND_RETRY);
                continue;
            }
        };
        let listener = match TcpListener::bind((ip, cfg.port)) {
            Ok(l) => l,
            Err(e) => {
                eprintln!("direct-bind: cannot bind {ip}:{}: {e}", cfg.port);
                thread::sleep(DIRECT_BIND_RETRY);
                continue;
            }
        };
        eprintln!("direct-bind: HTTPS listening on {ip}:{}", cfg.port);
        for stream in listener.incoming() {
            match stream {
                Ok(tcp) => {
                    let peer = match tcp.peer_addr() {
                        Ok(p) => p,
                        Err(e) => {
                            eprintln!("direct-bind: no peer address: {e}");
                            continue;
                        }
                    };
                    // Only tailnet peers may reach the direct listener. A LAN host that can route to
                    // the tailnet address is refused before TLS and before any WhoIs lookup.
                    let tailnet_peer = match peer.ip() {
                        std::net::IpAddr::V4(v4) => direct_bind::is_tailnet_ipv4(v4),
                        std::net::IpAddr::V6(_) => false,
                    };
                    if !tailnet_peer {
                        eprintln!("direct-bind: refused non-tailnet peer {peer}");
                        continue;
                    }
                    let _ = tcp.set_read_timeout(Some(Duration::from_secs(30)));
                    // Read the holder for every new connection so a renewed certificate is used
                    // without dropping the listening socket or any connection already open.
                    let tls_now = holder.read().unwrap_or_else(|p| p.into_inner()).clone();
                    let Some(tls_now) = tls_now else {
                        eprintln!("direct-bind: connection arrived before a certificate was ready");
                        continue;
                    };
                    let conn = match ServerConnection::new(tls_now) {
                        Ok(c) => c,
                        Err(e) => {
                            eprintln!("direct-bind: TLS setup failed: {e}");
                            continue;
                        }
                    };
                    let stream = StreamOwned::new(conn, tcp);
                    let ctx = Arc::new(DirectCtx {
                        peer,
                        cfg: cfg.clone(),
                        whois: whois.clone(),
                        audit_path: audit_path.clone(),
                    });
                    let reg = registry.clone();
                    let pol = policy.clone();
                    let ses = sessions.clone();
                    thread::spawn(move || {
                        if let Err(e) = handle_conn(stream, reg, pol, &ses, false, Some(ctx), lease)
                        {
                            eprintln!("direct connection error: {e}");
                        }
                    });
                }
                Err(e) => eprintln!("direct-bind accept error: {e}"),
            }
        }
    }
}

pub(crate) struct HttpRequest {
    pub(crate) method: String,
    pub(crate) path: String,
    /// Lossy text, for the routes that take a JSON control body (`/attach`).
    pub(crate) body: String,
    /// The body as received; `/mcp` parses these bytes, as Swift does.
    pub(crate) body_bytes: Vec<u8>,
    pub(crate) authorization: Option<String>,
    pub(crate) ts_login: Option<String>,
    /// Present when the request was relayed by `tailscale serve` (or any proxy);
    /// such a request is never "local", whatever its TCP peer says.
    pub(crate) forwarded_for: Option<String>,
    pub(crate) peer_is_loopback: bool,
    pub(crate) content_type: Option<String>,
    pub(crate) mcp_session_id: Option<String>,
}

fn read_http_request(
    stream: &mut impl Read,
    peer_is_loopback: bool,
) -> Result<HttpRequest, String> {
    let mut buf: Vec<u8> = Vec::new();
    let mut tmp = [0u8; 4096];

    // Read until we have the full headers.
    let header_end = loop {
        if let Some(pos) = find_subslice(&buf, b"\r\n\r\n") {
            break pos + 4;
        }
        let n = stream.read(&mut tmp).map_err(|e| format!("read: {e}"))?;
        if n == 0 {
            if let Some(pos) = find_subslice(&buf, b"\r\n\r\n") {
                break pos + 4;
            }
            return Err("connection closed before headers complete".to_string());
        }
        buf.extend_from_slice(&tmp[..n]);
        if buf.len() > 1_048_576 {
            return Err("request headers too large".to_string());
        }
    };

    let header_text = String::from_utf8_lossy(&buf[..header_end]).to_string();
    let mut lines = header_text.lines();
    let request_line = lines.next().ok_or_else(|| "empty request".to_string())?;
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or("").to_string();
    let path = parts.next().unwrap_or("").to_string();

    // Headers we care about.
    let mut content_length: usize = 0;
    let mut authorization = None;
    let mut ts_login = None;
    let mut forwarded_for = None;
    let mut content_type = None;
    let mut mcp_session_id = None;
    for line in lines {
        if let Some((name, value)) = line.split_once(':') {
            let name = name.trim();
            let value = value.trim();
            if name.eq_ignore_ascii_case("content-length") {
                content_length = value.parse::<usize>().unwrap_or(0);
            } else if name.eq_ignore_ascii_case("authorization") {
                authorization = Some(value.to_string());
            } else if name.eq_ignore_ascii_case("tailscale-user-login") {
                ts_login = Some(value.to_string());
            } else if name.eq_ignore_ascii_case("x-forwarded-for") {
                forwarded_for = Some(value.to_string());
            } else if name.eq_ignore_ascii_case("content-type") {
                content_type = Some(value.to_string());
            } else if name.eq_ignore_ascii_case("mcp-session-id") {
                mcp_session_id = Some(value.to_string());
            }
        }
    }
    // Cap the body before auth runs: an unauthenticated peer must not be able to
    // make us buffer an arbitrary Content-Length. 4 MiB covers every real request
    // (the largest is a tools/call with a screenshot-sized argument, far smaller).
    const MAX_BODY: usize = 4 * 1024 * 1024;
    if content_length > MAX_BODY {
        return Err(format!(
            "request body too large: {content_length} > {MAX_BODY}"
        ));
    }

    // Read remaining body bytes.
    let mut body_bytes: Vec<u8> = buf[header_end..].to_vec();
    while body_bytes.len() < content_length {
        let n = stream
            .read(&mut tmp)
            .map_err(|e| format!("read body: {e}"))?;
        if n == 0 {
            break;
        }
        body_bytes.extend_from_slice(&tmp[..n]);
    }
    body_bytes.truncate(content_length);

    let body = String::from_utf8_lossy(&body_bytes).to_string();

    Ok(HttpRequest {
        method,
        path,
        body,
        body_bytes,
        authorization,
        ts_login,
        forwarded_for,
        peer_is_loopback,
        content_type,
        mcp_session_id,
    })
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn write_raw(
    stream: &mut impl Write,
    status: u16,
    reason: &str,
    content_type: &str,
    body: &[u8],
    extra_headers: &[(&str, &str)],
) {
    let mut head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (k, v) in extra_headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(body);
    let _ = stream.flush();
}

/// How many `/mcp` sessions are remembered. Swift keeps every one; we drop the
/// oldest past this bound, so a client that initializes in a loop cannot grow
/// memory without limit. A dropped session's next POST gets 404 and the client
/// re-initializes, as after a restart.
const MAX_MCP_SESSIONS: usize = 1024;

/// `Mcp-Session-Id`s issued by `initialize` on `POST /mcp` (Swift
/// `MCPHTTPEndpoint.sessions`). In memory: a restart forgets them, and clients
/// re-initialize on the 404.
#[derive(Default)]
pub(crate) struct McpSessions {
    inner: Mutex<(HashSet<String>, VecDeque<String>)>,
}

impl McpSessions {
    fn open(&self) -> String {
        let id = new_session_id();
        if let Ok(mut g) = self.inner.lock() {
            let (set, order) = &mut *g;
            while order.len() >= MAX_MCP_SESSIONS {
                if let Some(old) = order.pop_front() {
                    set.remove(&old);
                }
            }
            set.insert(id.clone());
            order.push_back(id.clone());
        }
        id
    }

    fn contains(&self, id: &str) -> bool {
        self.inner.lock().map(|g| g.0.contains(id)).unwrap_or(false)
    }

    fn close(&self, id: &str) {
        if let Ok(mut g) = self.inner.lock() {
            let (set, order) = &mut *g;
            if set.remove(id) {
                order.retain(|s| s != id);
            }
        }
    }
}

/// A random lowercase UUID v4, the shape Swift issues (`UUID().uuidString.lowercased()`).
/// The id is not a credential (every request is authenticated on its own), but
/// it should not be guessable, so it comes from the kernel's CSPRNG.
fn new_session_id() -> String {
    let mut b = [0u8; 16];
    let random = std::fs::File::open("/dev/urandom").and_then(|mut f| f.read_exact(&mut b));
    if random.is_err() {
        // Unreachable on Linux; still unique within this process.
        let n = GRANT_COUNTER.fetch_add(1, Ordering::SeqCst);
        b[..8].copy_from_slice(&now_epoch_secs().to_be_bytes());
        b[8..].copy_from_slice(&n.to_be_bytes());
    }
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h: String = b.iter().map(|x| format!("{x:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &h[..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..]
    )
}

/// One `/mcp` answer, before it is written to the socket.
pub(crate) struct McpReply {
    pub(crate) status: u16,
    pub(crate) content_type: &'static str,
    pub(crate) body: String,
    /// `Mcp-Session-Id` to send, set only on `initialize`.
    pub(crate) session_id: Option<String>,
}

impl McpReply {
    fn text(status: u16, body: &str) -> McpReply {
        McpReply {
            status,
            content_type: "text/plain",
            body: body.to_string(),
            session_id: None,
        }
    }
}

/// `/mcp` after auth: MCP Streamable HTTP in JSON response mode, the same
/// checks in the same order as Swift `MCPHTTPEndpoint`:
/// - `POST`: `Content-Type` must start with `application/json` (else 415); a
///   body that fails the JSON-RPC envelope is 400 with the JSON-RPC error;
///   `initialize` opens a session and returns its `Mcp-Session-Id`; any other
///   request carrying an id we did not issue (or that was closed) is 404, so the
///   client re-initializes; a request with no id is served (stateless clients
///   such as curl probes); a notification is 202 with no body.
/// - `DELETE`: closes the session named by `Mcp-Session-Id`, if any; 204.
/// - `GET` and anything else: 405 (no server-initiated stream).
///
/// Direct callers, such as a CLI or the OpenAB Connect Screens pane, get the
/// full `owner` tool surface; profiles apply to reverse-attached sessions.
pub(crate) fn mcp_route(
    method: &str,
    content_type: Option<&str>,
    session_id: Option<&str>,
    body: &[u8],
    sessions: &McpSessions,
) -> McpReply {
    match method {
        "POST" => {}
        "DELETE" => {
            if let Some(sid) = session_id {
                sessions.close(sid);
            }
            return McpReply::text(204, "");
        }
        "GET" => return McpReply::text(405, "server-initiated streams not supported\n"),
        _ => return McpReply::text(405, "method not allowed\n"),
    }
    let json_body = content_type
        .map(|c| c.to_ascii_lowercase().starts_with("application/json"))
        .unwrap_or(false);
    if !json_body {
        return McpReply::text(415, "Content-Type must be application/json\n");
    }
    let req = match parse_request_bytes(body) {
        Ok(req) => req,
        Err((code, message)) => {
            return McpReply {
                status: 400,
                content_type: "application/json",
                body: error_response(&Value::Null, code, &message),
                session_id: None,
            }
        }
    };
    let mut issued = None;
    if req.method == "initialize" {
        issued = Some(sessions.open());
    } else if let Some(sid) = session_id {
        if !sessions.contains(sid) {
            return McpReply::text(404, "unknown session\n");
        }
    }
    match answer_request(&req, "owner", None) {
        Some(reply) => McpReply {
            status: 200,
            content_type: "application/json",
            body: reply,
            session_id: issued,
        },
        None => McpReply {
            session_id: issued,
            ..McpReply::text(202, "")
        },
    }
}

fn handle_mcp(stream: &mut impl Write, req: &HttpRequest, sessions: &McpSessions) {
    let reply = mcp_route(
        &req.method,
        req.content_type.as_deref(),
        req.mcp_session_id.as_deref(),
        &req.body_bytes,
        sessions,
    );
    let reason = match reply.status {
        200 => "OK",
        202 => "Accepted",
        204 => "No Content",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        415 => "Unsupported Media Type",
        _ => "",
    };
    let extra: Vec<(&str, &str)> = match reply.session_id.as_deref() {
        Some(sid) => vec![("Mcp-Session-Id", sid)],
        None => vec![],
    };
    write_raw(
        stream,
        reply.status,
        reason,
        reply.content_type,
        reply.body.as_bytes(),
        &extra,
    );
}

fn write_response(stream: &mut impl Write, status: u16, reason: &str, body: &str) {
    let response = format!(
        "HTTP/1.1 {status} {reason}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {len}\r\n\
         Connection: close\r\n\
         \r\n\
         {body}",
        status = status,
        reason = reason,
        len = body.len(),
        body = body,
    );
    let _ = stream.write_all(response.as_bytes());
    let _ = stream.flush();
}

/// Start the dial loop for one grant on its own thread.
#[allow(clippy::too_many_arguments)]
fn spawn_dial(
    registry: &Registry,
    grant_id: String,
    runtime: String,
    session: String,
    profile: String,
    secret: String,
    deadline_epoch_secs: u64,
    cancelled: Arc<AtomicBool>,
) {
    let registry = registry.clone();
    thread::spawn(move || {
        dial_loop(DialGrant {
            runtime,
            session,
            secret,
            profile,
            deadline_epoch_secs,
            registry,
            grant_id,
            cancelled,
            tuning: DialTuning::default(),
        });
    });
}

/// Re-dial every persisted grant still inside its deadline, under its original
/// id (#12). A runtime that has since forgotten the grant (pod replaced) answers
/// the handshake with 401 and the grant ends through the normal disposition.
fn resume_grants(registry: &Registry) {
    let grants = store::load();
    if grants.is_empty() {
        return;
    }
    if let Ok(mut map) = registry.lock() {
        for g in &grants {
            map.insert(
                g.id.clone(),
                GrantInfo {
                    id: g.id.clone(),
                    runtime: g.runtime.clone(),
                    session: g.session.clone(),
                    profile: g.profile.clone(),
                    requested_profile: g.requested_profile.clone(),
                    warning: crate::mcp::profile_warning(&g.requested_profile).map(String::from),
                    principal: g.principal.clone(),
                    state: "idle".to_string(),
                    ended: None,
                    expires_at_epoch_secs: g.expires_at_epoch_secs,
                    cancelled: Arc::new(AtomicBool::new(false)),
                    secret: g.secret.clone(),
                },
            );
        }
    }
    for g in grants {
        eprintln!(
            "grants: resuming {} as {} (session {}, {}s left)",
            g.id,
            g.profile,
            g.session,
            g.expires_at_epoch_secs.saturating_sub(now_epoch_secs())
        );
        if let Some(warning) = crate::mcp::profile_warning(&g.requested_profile) {
            eprintln!(
                "grant {} profile {} -> {}: {warning}",
                g.id, g.requested_profile, g.profile
            );
            crate::audit::profile_mapped(
                "resume",
                &g.id,
                &g.session,
                &g.principal,
                &g.requested_profile,
                &g.profile,
            );
        }
        let cancelled = registry
            .lock()
            .ok()
            .and_then(|m| m.get(&g.id).map(|x| x.cancelled.clone()))
            .unwrap_or_default();
        spawn_dial(
            registry,
            g.id,
            g.runtime,
            g.session,
            g.profile,
            g.secret,
            g.expires_at_epoch_secs,
            cancelled,
        );
    }
    // Rewrite without whatever expired while we were down.
    store::save(registry);
}

fn handle_conn(
    mut stream: impl Read + Write,
    registry: Registry,
    policy: Arc<AuthPolicy>,
    sessions: &McpSessions,
    peer_is_loopback: bool,
    direct: Option<Arc<DirectCtx>>,
    lease: crate::lease_cap::Config,
) -> Result<(), String> {
    let mut req = read_http_request(&mut stream, peer_is_loopback)?;
    if direct.is_some() {
        // A direct caller is not behind `tailscale serve`: any forwarded identity header is
        // merely its own claim and is never an authorization input on this path.
        req.ts_login = None;
        req.forwarded_for = None;
    }

    // Strip query string from path for routing.
    let route = req.path.split('?').next().unwrap_or("").to_string();

    if req.method == "GET" && route == "/healthz" {
        write_raw(&mut stream, 200, "OK", "text/plain", b"ok", &[]);
        return Ok(());
    }

    // Direct listener: an unknown path is a 404 before the auth check (owner decision, path-first).
    // The serve and loopback paths keep their auth-first order.
    if let Some(ctx) = direct.as_deref() {
        let known = route == "/mcp" || route == "/attach" || route.starts_with("/attach/");
        if !known {
            // Aligned with Swift: an unknown path is audited as a deny before the 404.
            let id = ctx.whois.lookup(ctx.peer.ip());
            let (line, record) = direct_bind::audit_record(
                &ctx.peer.to_string(),
                id.as_ref(),
                &ctx.cfg,
                false,
                "not-found",
                now_epoch_secs(),
            );
            eprintln!("{line}");
            append_audit(ctx.audit_path.as_deref(), &record);
            write_response(&mut stream, 404, "Not Found", "{\"error\":\"not found\"}");
            return Ok(());
        }
    }

    if let Some(ctx) = direct.as_deref() {
        let id = ctx.whois.lookup(ctx.peer.ip());
        let (whois_allowed, _reason) = direct_bind::binding_decision(id.as_ref(), &ctx.cfg);
        let auth_allowed = policy.check(&req).is_ok();
        let enforce = ctx.cfg.mode == WhoIsMode::Enforce;
        let served = auth_allowed && (!enforce || whois_allowed);
        let (line, record) = direct_bind::audit_record(
            &ctx.peer.to_string(),
            id.as_ref(),
            &ctx.cfg,
            served,
            if auth_allowed { "allow" } else { "deny" },
            now_epoch_secs(),
        );
        eprintln!("{line}");
        append_audit(ctx.audit_path.as_deref(), &record);
        if auth_allowed && enforce && !whois_allowed {
            write_response(&mut stream, 403, "Forbidden", "{\"error\":\"forbidden\"}");
            return Ok(());
        }
    }

    let principal = match policy.check(&req) {
        Ok(principal) => principal,
        Err(reason) => {
            eprintln!("deny {} {} : {reason}", req.method, route);
            write_response(
                &mut stream,
                401,
                "Unauthorized",
                "{\"error\":\"unauthorized\"}",
            );
            return Ok(());
        }
    };

    match (req.method.as_str(), route.as_str()) {
        (_, "/mcp") => {
            handle_mcp(&mut stream, &req, sessions);
            Ok(())
        }
        ("POST", "/attach") => handle_attach(&mut stream, &req.body, registry, &principal, lease),
        ("GET", "/attach") => handle_attachments(&mut stream, registry, lease),
        _ if route.starts_with("/attach/") => {
            let grant_id = route.trim_start_matches("/attach/");
            match req.method.as_str() {
                "GET" => handle_attachment(&mut stream, registry, grant_id),
                "DELETE" => handle_delete_attachment(&mut stream, registry, grant_id),
                _ => {
                    write_response(
                        &mut stream,
                        405,
                        "Method Not Allowed",
                        "{\"error\":\"method not allowed\"}",
                    );
                    Ok(())
                }
            }
        }
        _ => {
            let body = json!({ "error": "not found" }).to_string();
            write_response(&mut stream, 404, "Not Found", &body);
            Ok(())
        }
    }
}

fn bad_request(stream: &mut impl Write, message: &str) -> Result<(), String> {
    let body = json!({ "error": message }).to_string();
    write_response(stream, 400, "Bad Request", &body);
    Ok(())
}

/// A lease rejection: the message, `max_ttl_secs` and `max_ttl_profile`. The limit names the profile
/// whose ceiling it is, or `runtime` for the runtime's own cap, so a client can show it correctly.
fn bad_request_with(
    stream: &mut impl Write,
    message: &str,
    max_ttl_secs: u64,
    max_ttl_profile: &str,
) -> Result<(), String> {
    let body = json!({
        "error": message,
        "max_ttl_secs": max_ttl_secs,
        "max_ttl_profile": max_ttl_profile
    })
    .to_string();
    write_response(stream, 400, "Bad Request", &body);
    Ok(())
}

/// The `profile` a `POST /attach` body asks for, before validation. A missing
/// or non-string field falls back to [`crate::mcp::DEFAULT_PROFILE`] (`observe`),
/// so a caller that forgets the field never lends a shell (#59).
fn requested_profile(parsed: &Value) -> &str {
    parsed
        .get("profile")
        .and_then(|v| v.as_str())
        .unwrap_or(crate::mcp::DEFAULT_PROFILE)
}

/// The profile a `POST /attach` body resolves to, or the shared 400 message. A
/// retired `desktop` resolves to `observe` with a warning, never to `owner`.
pub(crate) fn resolve_attach_profile(
    parsed: &Value,
) -> Result<crate::mcp::ProfileResolution, &'static str> {
    crate::mcp::resolve_requested_profile(requested_profile(parsed))
        .ok_or(crate::mcp::PROFILE_REJECTION)
}

fn handle_attach(
    stream: &mut impl Write,
    body: &str,
    registry: Registry,
    principal: &str,
    lease: crate::lease_cap::Config,
) -> Result<(), String> {
    let parsed: Value = match serde_json::from_str(body) {
        Ok(v) => v,
        Err(e) => return bad_request(stream, &format!("invalid JSON: {e}")),
    };

    let runtime = parsed.get("runtime").and_then(|v| v.as_str()).unwrap_or("");
    let session = parsed.get("session").and_then(|v| v.as_str()).unwrap_or("");
    let ttl_secs = parsed
        .get("ttl_secs")
        .and_then(|v| v.as_u64())
        .unwrap_or(3600);
    let secret = parsed.get("secret").and_then(|v| v.as_str()).unwrap_or("");
    let admin_credential = parsed
        .get("admin_credential")
        .and_then(|v| v.as_str())
        .unwrap_or("");

    // Validation.
    if !(runtime.starts_with("ws://") || runtime.starts_with("wss://")) {
        return bad_request(stream, "runtime must start with ws:// or wss://");
    }
    if !valid_session(session) {
        return bad_request(stream, "session must match ^[a-z0-9-]{1,32}$");
    }
    // Only the known profiles. Anything else — including the old `sandbox` — must not
    // silently widen; `desktop` runs as `observe` and says so (#59).
    let resolved = match resolve_attach_profile(&parsed) {
        Ok(r) => r,
        Err(message) => return bad_request(stream, message),
    };
    let profile = resolved.profile.to_string();
    let max_lease = crate::lease_cap::ceiling(&profile, lease.max_lease_secs);
    if !(1..=max_lease).contains(&ttl_secs) {
        return bad_request_with(
            stream,
            &format!("ttl_secs must be in 1..={max_lease}"),
            max_lease,
            &profile,
        );
    }
    let has_secret = !secret.is_empty();
    let has_admin = !admin_credential.is_empty();
    if has_secret == has_admin {
        return bad_request(
            stream,
            "exactly one of secret / admin_credential must be provided",
        );
    }

    // Resolve secret + deadline.
    let (effective_secret, expires_in_secs): (String, u64) = if has_admin {
        match mint_detailed(runtime, session, admin_credential, ttl_secs) {
            Ok((s, expires_in)) => {
                // The runtime refuses a lease above its ceiling itself (400 with max_ttl_secs), so nothing is
                // refused after a 201: the stored deadline is the shorter of the request and what it reported.
                (s, ttl_secs.min(expires_in))
            }
            Err(f) => match f.max_ttl_secs {
                Some(n) => {
                    return bad_request_with(
                        stream,
                        &format!("the runtime allows a lease of at most {n} seconds"),
                        n,
                        "runtime",
                    )
                }
                None => return bad_request(stream, &format!("mint failed: {}", f.message)),
            },
        }
    } else {
        (secret.to_string(), ttl_secs)
    };

    let deadline = now_epoch_secs() + expires_in_secs;
    let grant_id = new_grant_id();
    let cancelled = Arc::new(AtomicBool::new(false));

    {
        let mut map = registry
            .lock()
            .map_err(|_| "registry poisoned".to_string())?;
        // Same replacement semantics as Swift AttachManager: one grant per
        // (runtime, session). A new grant cancels and removes the incumbent.
        let replaced: Vec<String> = map
            .iter()
            .filter(|(_, g)| g.runtime == runtime && g.session == session)
            .map(|(id, _)| id.clone())
            .collect();
        for id in replaced {
            if let Some(old) = map.remove(&id) {
                old.cancelled.store(true, Ordering::Release);
            }
        }
        map.insert(
            grant_id.clone(),
            GrantInfo {
                id: grant_id.clone(),
                runtime: runtime.to_string(),
                session: session.to_string(),
                profile: profile.clone(),
                requested_profile: resolved.requested.clone(),
                warning: resolved.warning.map(String::from),
                principal: principal.to_string(),
                state: "idle".to_string(),
                ended: None,
                expires_at_epoch_secs: deadline,
                cancelled: cancelled.clone(),
                secret: effective_secret.clone(),
            },
        );
    }
    store::save(&registry);
    if crate::lease_cap::exceeds_default(expires_in_secs) {
        crate::audit::lease_over_default(
            &grant_id, session, principal, &profile, max_lease, deadline,
        );
    }
    if let Some(warning) = resolved.warning {
        eprintln!(
            "grant {grant_id} profile {} -> {profile}: {warning}",
            resolved.requested
        );
        crate::audit::profile_mapped(
            "attach",
            &grant_id,
            session,
            principal,
            &resolved.requested,
            &profile,
        );
    }

    spawn_dial(
        &registry,
        grant_id.clone(),
        runtime.to_string(),
        session.to_string(),
        profile.clone(),
        effective_secret,
        deadline,
        cancelled,
    );

    let response = {
        let map = registry
            .lock()
            .map_err(|_| "registry poisoned".to_string())?;
        grant_json(
            map.get(&grant_id)
                .ok_or_else(|| "grant disappeared".to_string())?,
        )
    };
    write_response(stream, 202, "Accepted", &response.to_string());
    Ok(())
}

fn handle_attachments(
    stream: &mut impl Write,
    registry: Registry,
    lease: crate::lease_cap::Config,
) -> Result<(), String> {
    let grants: Vec<Value> = {
        let map = registry
            .lock()
            .map_err(|_| "registry poisoned".to_string())?;
        map.values().map(grant_json).collect()
    };
    let body = json!({
        "grants": grants,
        "max_lease_secs": lease.max_lease_secs,
        "owner_max_lease_secs": crate::lease_cap::ceiling("owner", lease.max_lease_secs),
    })
    .to_string();
    write_response(stream, 200, "OK", &body);
    Ok(())
}

fn handle_attachment(
    stream: &mut impl Write,
    registry: Registry,
    grant_id: &str,
) -> Result<(), String> {
    let grant = {
        let map = registry
            .lock()
            .map_err(|_| "registry poisoned".to_string())?;
        map.get(grant_id).map(grant_json)
    };
    match grant {
        Some(grant) => write_response(stream, 200, "OK", &grant.to_string()),
        None => write_response(stream, 404, "Not Found", "{\"error\":\"no such grant\"}"),
    }
    Ok(())
}

fn handle_delete_attachment(
    stream: &mut impl Write,
    registry: Registry,
    grant_id: &str,
) -> Result<(), String> {
    let removed = registry
        .lock()
        .map_err(|_| "registry poisoned".to_string())?
        .remove(grant_id);
    match removed {
        Some(grant) => {
            grant.cancelled.store(true, Ordering::Release);
            store::save(&registry);
            write_raw(stream, 204, "No Content", "text/plain", b"", &[]);
        }
        None => write_response(stream, 404, "Not Found", "{\"error\":\"no such grant\"}"),
    }
    Ok(())
}

#[cfg(test)]
mod mcp_socket_tests {
    //! `/mcp` over a real socket, so the headers `mcp_route` sees are the ones
    //! `read_http_request` parsed off the wire (the vectors call `mcp_route`
    //! directly).
    use super::*;
    use std::net::TcpStream;

    fn exchange(addr: std::net::SocketAddr, head: &str, body: &str) -> (u16, String, String) {
        exchange_bytes(addr, head, body.as_bytes())
    }

    fn exchange_bytes(
        addr: std::net::SocketAddr,
        head: &str,
        body: &[u8],
    ) -> (u16, String, String) {
        let mut s = TcpStream::connect(addr).unwrap();
        let mut req = format!(
            "{head}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            body.len()
        )
        .into_bytes();
        req.extend_from_slice(body);
        s.write_all(&req).unwrap();
        let mut raw = String::new();
        s.read_to_string(&mut raw).unwrap();
        let (h, b) = raw.split_once("\r\n\r\n").unwrap();
        let status = h.split_whitespace().nth(1).unwrap().parse().unwrap();
        (status, h.to_string(), b.to_string())
    }

    fn session_header(head: &str) -> Option<String> {
        head.lines()
            .find_map(|l| l.strip_prefix("Mcp-Session-Id: "))
            .map(str::to_string)
    }

    #[test]
    fn sessions_content_type_and_methods_over_the_socket() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let policy = Arc::new(AuthPolicy::new(None, vec![], true).unwrap());
        let sessions = Arc::new(McpSessions::default());
        thread::spawn(move || {
            for s in listener.incoming().flatten() {
                let _ = handle_conn(
                    s,
                    registry.clone(),
                    policy.clone(),
                    &sessions,
                    true,
                    None,
                    crate::lease_cap::Config::DEFAULT,
                );
            }
        });
        let post = "POST /mcp HTTP/1.1\r\nHost: x\r\nContent-Type: application/json";
        let init = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#;
        let ping = r#"{"jsonrpc":"2.0","id":2,"method":"ping"}"#;

        let (status, head, body) = exchange(addr, post, init);
        assert_eq!(status, 200, "{head}");
        let v: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(v["result"]["protocolVersion"], "2025-06-18");
        let sid = session_header(&head).expect("Mcp-Session-Id on initialize");
        assert_eq!(sid.len(), 36, "{sid}");
        assert_eq!(&sid[14..15], "4", "UUID v4: {sid}");

        // The header name is matched case-insensitively.
        let with_sid = format!("{post}\r\nmcp-session-id: {sid}");
        let (status, head, body) = exchange(addr, &with_sid, ping);
        assert_eq!(status, 200, "{head}");
        assert!(session_header(&head).is_none(), "{head}");
        assert_eq!(
            serde_json::from_str::<Value>(&body).unwrap()["result"],
            json!({})
        );

        let unknown = format!("{post}\r\nMcp-Session-Id: no-such-session");
        assert_eq!(exchange(addr, &unknown, ping).0, 404);

        let text = "POST /mcp HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain";
        assert_eq!(exchange(addr, text, ping).0, 415);
        let none = "POST /mcp HTTP/1.1\r\nHost: x";
        assert_eq!(exchange(addr, none, ping).0, 415);

        let (status, _, body) = exchange(addr, post, "{nope");
        assert_eq!(status, 400);
        let v: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(v["error"]["code"], -32700, "{v}");
        assert_eq!(v["id"], Value::Null, "{v}");

        // An invalid UTF-8 byte inside a JSON string is malformed JSON (Swift's
        // JSONDecoder rejects it); a lossy decode would turn it into U+FFFD
        // and serve the request.
        let mut bad = br#"{"jsonrpc":"2.0","id":3,"method":"ping","params":{"x":""#.to_vec();
        bad.push(0xff);
        bad.extend_from_slice(br#""}}"#);
        let (status, _, body) = exchange_bytes(addr, &with_sid, &bad);
        assert_eq!(status, 400, "{body}");
        let v: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(v["error"]["code"], -32700, "{v}");
        assert_eq!(v["id"], Value::Null, "{v}");

        assert_eq!(exchange(addr, "GET /mcp HTTP/1.1\r\nHost: x", "").0, 405);

        let delete = format!("DELETE /mcp HTTP/1.1\r\nHost: x\r\nMcp-Session-Id: {sid}");
        assert_eq!(exchange(addr, &delete, "").0, 204);
        assert_eq!(exchange(addr, &with_sid, ping).0, 404);
    }

    #[test]
    fn the_session_table_drops_the_oldest_past_its_bound() {
        let sessions = McpSessions::default();
        let first = sessions.open();
        let ids: Vec<String> = (0..MAX_MCP_SESSIONS).map(|_| sessions.open()).collect();
        assert!(!sessions.contains(&first), "the oldest is dropped");
        assert!(ids.iter().all(|id| sessions.contains(id)));
        assert_eq!(sessions.inner.lock().unwrap().0.len(), MAX_MCP_SESSIONS);
        sessions.close(&ids[0]);
        assert!(!sessions.contains(&ids[0]));
        assert_eq!(sessions.inner.lock().unwrap().1.len(), MAX_MCP_SESSIONS - 1);
    }
}

#[cfg(test)]
mod attach_profile_tests {
    use super::*;
    use crate::mcp::{
        local_tool_allowed, normalize_profile, upstream_tool_allowed, DEFAULT_PROFILE,
        DESKTOP_RETIRED_WARNING, PROFILE_REJECTION,
    };

    #[test]
    fn bare_attach_defaults_to_observe() {
        let bare = json!({"runtime": "ws://x:1", "session": "s", "secret": "k"});
        assert_eq!(requested_profile(&bare), "observe");
        // A null or non-string field is "not given", never a wider profile.
        for v in [Value::Null, json!(1), json!(true), json!(["owner"])] {
            let body = json!({"runtime": "ws://x:1", "session": "s", "profile": v});
            assert_eq!(requested_profile(&body), "observe", "{v}");
        }
    }

    #[test]
    fn the_default_is_a_known_profile_that_lends_no_shell() {
        assert_eq!(normalize_profile(DEFAULT_PROFILE), Some("observe"));
        for tool in ["bash", "mouse", "key"] {
            assert!(!local_tool_allowed(tool, DEFAULT_PROFILE), "{tool}");
        }
        assert!(!upstream_tool_allowed("browser_navigate", DEFAULT_PROFILE));
    }

    #[test]
    fn an_explicit_profile_is_passed_through_unchanged() {
        for p in ["owner", "desktop", "observe", "sandbox", ""] {
            let body = json!({"profile": p});
            assert_eq!(requested_profile(&body), p);
        }
    }

    #[test]
    fn desktop_resolves_to_observe_and_unknown_names_get_the_shared_400() {
        let d = resolve_attach_profile(&json!({"profile": "desktop"})).unwrap();
        assert_eq!(d.profile, "observe");
        assert_eq!(d.requested, "desktop");
        assert_eq!(d.warning, Some(DESKTOP_RETIRED_WARNING));
        let bare = resolve_attach_profile(&json!({})).unwrap();
        assert_eq!(
            (bare.profile, bare.requested.as_str()),
            ("observe", "observe")
        );
        assert_eq!(bare.warning, None);
        for p in ["sandbox", "Desktop", "OWNER", "browser", ""] {
            assert_eq!(
                resolve_attach_profile(&json!({ "profile": p })),
                Err(PROFILE_REJECTION),
                "{p}"
            );
        }
    }
}

#[cfg(test)]
mod lease_cap_handler_tests {
    //! `POST /attach` and `GET /attach` over a real socket with a configured lease cap, and the
    //! admin-credential flow against a fake runtime on loopback.
    use super::*;
    use crate::lease_cap::Config;
    use std::net::TcpStream;

    fn daemon(max_lease_secs: u64) -> std::net::SocketAddr {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let policy = Arc::new(AuthPolicy::new(None, vec![], true).unwrap());
        let sessions = Arc::new(McpSessions::default());
        thread::spawn(move || {
            for s in listener.incoming().flatten() {
                let _ = handle_conn(
                    s,
                    registry.clone(),
                    policy.clone(),
                    &sessions,
                    true,
                    None,
                    Config { max_lease_secs },
                );
            }
        });
        addr
    }

    fn call(addr: std::net::SocketAddr, method: &str, body: &str) -> (u16, Value) {
        let mut s = TcpStream::connect(addr).unwrap();
        let req = format!(
            "{method} /attach HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        s.write_all(req.as_bytes()).unwrap();
        let mut raw = String::new();
        s.read_to_string(&mut raw).unwrap();
        let (h, b) = raw.split_once("\r\n\r\n").unwrap();
        let status = h.split_whitespace().nth(1).unwrap().parse().unwrap();
        (status, serde_json::from_str(b).unwrap_or(Value::Null))
    }

    fn secret_body(ttl: u64) -> String {
        json!({"runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x", "ttl_secs": ttl})
            .to_string()
    }

    #[test]
    fn default_cap_is_24h_with_the_old_text_and_the_new_field() {
        let addr = daemon(86_400);
        for ttl in [86_401u64, 604_800, 0] {
            let (status, v) = call(addr, "POST", &secret_body(ttl));
            assert_eq!(status, 400, "{ttl}");
            assert_eq!(v["error"], "ttl_secs must be in 1..=86400", "{ttl}");
            assert_eq!(v["max_ttl_secs"], 86_400, "{ttl}");
        }
        assert_eq!(call(addr, "POST", &secret_body(86_400)).0, 202);
        let (status, v) = call(addr, "GET", "");
        assert_eq!(status, 200);
        assert_eq!(v["max_lease_secs"], 86_400);
        assert!(v["grants"].is_array());
    }

    #[test]
    fn a_configured_cap_accepts_up_to_it_and_rejects_above_with_the_new_message() {
        let addr = daemon(604_800);
        let (status, v) = call(addr, "POST", &secret_body(604_800));
        assert_eq!(status, 202, "{v}");
        let (status, v) = call(addr, "POST", &secret_body(604_801));
        assert_eq!(status, 400);
        assert_eq!(v["error"], "ttl_secs must be in 1..=604800");
        assert_eq!(v["max_ttl_secs"], 604_800);
        assert_eq!(call(addr, "GET", "").1["max_lease_secs"], 604_800);
    }

    #[test]
    fn three_hundred_sixty_five_days_round_trips_into_the_deadline() {
        let addr = daemon(crate::lease_cap::MAX_SECS);
        let before = now_epoch_secs();
        let (status, v) = call(addr, "POST", &secret_body(crate::lease_cap::MAX_SECS));
        assert_eq!(status, 202, "{v}");
        let left = v["expires_in_secs"].as_u64().unwrap();
        assert!(left > crate::lease_cap::MAX_SECS - 10, "{v}");
        assert!(before > 0);
    }

    #[test]
    fn owner_is_capped_at_thirty_days_and_other_profiles_keep_the_daemon_cap() {
        let addr = daemon(crate::lease_cap::MAX_SECS);
        let owner = |ttl: u64| {
            json!({"runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x", "ttl_secs": ttl, "profile": "owner"}).to_string()
        };
        let (status, v) = call(addr, "POST", &owner(2_592_001));
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["error"], "ttl_secs must be in 1..=2592000");
        assert_eq!(v["max_ttl_secs"], 2_592_000);
        assert_eq!(call(addr, "POST", &owner(2_592_000)).0, 202);
        assert_eq!(
            call(addr, "POST", &secret_body(crate::lease_cap::MAX_SECS)).0,
            202
        );
    }

    fn owner_body(ttl: u64) -> String {
        json!({"runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x", "ttl_secs": ttl, "profile": "owner"})
            .to_string()
    }

    #[test]
    fn discovery_reports_the_owner_ceiling_next_to_the_daemon_ceiling() {
        for (daemon_secs, owner_secs) in [
            (86_400u64, 86_400u64),
            (604_800, 604_800),
            (crate::lease_cap::MAX_SECS, 2_592_000),
        ] {
            let (status, v) = call(daemon(daemon_secs), "GET", "");
            assert_eq!(status, 200);
            assert_eq!(v["max_lease_secs"], daemon_secs, "{v}");
            assert_eq!(v["owner_max_lease_secs"], owner_secs, "{v}");
        }
    }

    #[test]
    fn a_rejection_names_the_profile_whose_ceiling_it_reports() {
        let addr = daemon(crate::lease_cap::MAX_SECS);
        let (status, v) = call(addr, "POST", &owner_body(2_592_001));
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["max_ttl_profile"], "owner", "{v}");
        let (status, v) = call(addr, "POST", &secret_body(crate::lease_cap::MAX_SECS + 1));
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["max_ttl_secs"], crate::lease_cap::MAX_SECS, "{v}");
        assert_eq!(v["max_ttl_profile"], "observe", "{v}");
    }

    fn owner_admin_body(port: u16, ttl: u64) -> String {
        json!({"runtime": format!("ws://127.0.0.1:{port}"), "session": "s",
               "admin_credential": "adm-cred-1", "ttl_secs": ttl, "profile": "owner"})
        .to_string()
    }

    #[test]
    fn owner_admin_mint_stores_the_runtime_lease_or_twenty_four_hours() {
        let addr = daemon(crate::lease_cap::MAX_SECS);
        // (runtime body, lowest and highest expires_in_secs the 202 may report) for a 30-day request.
        let cases: [(Value, u64, u64); 5] = [
            (
                json!({"secret": "o-1", "expires_in_secs": 604_799}),
                604_794,
                604_799,
            ),
            (
                json!({"secret": "o-2", "expires_in_secs": 2_592_000}),
                2_591_995,
                2_592_000,
            ),
            (
                json!({"secret": "o-3", "expires_in_secs": 2_700_000}),
                2_591_995,
                2_592_000,
            ),
            (json!({"secret": "o-4"}), 86_395, 86_400),
            (
                json!({"secret": "o-5", "expires_in_secs": 0}),
                86_395,
                86_400,
            ),
        ];
        for (body, lo, hi) in cases {
            let port = runtime("201 Created", body.to_string());
            let (status, v) = call(addr, "POST", &owner_admin_body(port, 2_592_000));
            assert_eq!(status, 202, "{body}: {v}");
            let left = v["expires_in_secs"].as_u64().unwrap();
            assert!((lo..=hi).contains(&left), "{body}: {left}");
        }
    }

    #[test]
    fn an_unknown_profile_wins_over_an_over_long_ttl() {
        let addr = daemon(crate::lease_cap::MAX_SECS);
        let body = json!({"runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x",
                          "ttl_secs": 999_999_999u64, "profile": "sandbox"})
        .to_string();
        let (status, v) = call(addr, "POST", &body);
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["error"], "profile must be one of [owner, observe]");
        assert!(v.get("max_ttl_secs").is_none(), "{v}");
    }

    #[test]
    fn owner_follows_a_daemon_ceiling_below_thirty_days() {
        // A 7-day and a 24-hour daemon: owner gets the daemon ceiling, never the 30-day bound.
        let addr = daemon(604_800);
        let (status, v) = call(addr, "POST", &owner_body(604_801));
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["max_ttl_secs"], 604_800);
        assert_eq!(call(addr, "POST", &owner_body(604_800)).0, 202);
        let addr = daemon(86_400);
        let (status, v) = call(addr, "POST", &owner_body(86_401));
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["max_ttl_secs"], 86_400);
        assert_eq!(v["max_ttl_profile"], "owner");
    }

    #[test]
    fn profile_cases_match_the_shared_vectors_over_http() {
        let doc: Value =
            serde_json::from_str(include_str!("../../../conformance/lease_cap_vectors.json"))
                .unwrap();
        assert_eq!(doc["owner_max_secs"], crate::lease_cap::OWNER_MAX_SECS);
        let cases = doc["profile_cases"].as_array().unwrap();
        assert!(cases.len() >= 8, "{}", cases.len());
        for c in cases {
            let profile = c["profile"].as_str().unwrap();
            let daemon_secs = c["daemon_secs"].as_u64().unwrap();
            let requested = c["requested_secs"].as_u64().unwrap();
            let status = c["status"].as_u64().unwrap() as u16;
            let effective = c["effective_max_secs"].as_u64().unwrap();
            let label = format!("{profile} on {daemon_secs}s, requested {requested}s");
            let body = json!({"runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x",
                              "ttl_secs": requested, "profile": profile})
            .to_string();
            let (got, v) = call(daemon(daemon_secs), "POST", &body);
            assert_eq!(got, status, "{label}: {v}");
            if status == 400 {
                assert_eq!(v["max_ttl_secs"], effective, "{label}");
                assert_eq!(v["max_ttl_profile"], profile, "{label}");
            }
        }
    }

    /// A grant over the 24 h default writes one `lease_over_default` record from `handle_attach`, carrying the
    /// profile, its ceiling and the stored deadline. A 24 h grant writes none.
    #[test]
    fn a_grant_over_the_default_is_audited_from_the_attach_handler() {
        let addr = daemon(crate::lease_cap::MAX_SECS);
        let grant = |session: &str, ttl: u64| {
            json!({"runtime": "ws://127.0.0.1:9", "session": session, "secret": "x", "ttl_secs": ttl, "profile": "owner"})
                .to_string()
        };
        let before = now_epoch_secs();
        assert_eq!(call(addr, "POST", &grant("audit-long", 2_592_000)).0, 202);
        assert_eq!(call(addr, "POST", &grant("audit-short", 86_400)).0, 202);
        let records = crate::audit::captured_lease_over_default();
        let long: Vec<&Value> = records
            .iter()
            .filter(|r| r["session"] == "audit-long")
            .collect();
        assert_eq!(long.len(), 1, "{records:?}");
        assert_eq!(long[0]["event"], "lease_over_default");
        assert_eq!(long[0]["profile"], "owner");
        assert_eq!(long[0]["cap_secs"], 2_592_000);
        let deadline = long[0]["expires_at_epoch_secs"].as_u64().unwrap();
        assert!(deadline >= before + 2_592_000 - 5, "{deadline}");
        assert!(deadline <= before + 2_592_000 + 5, "{deadline}");
        assert!(
            records.iter().all(|r| r["session"] != "audit-short"),
            "{records:?}"
        );
    }

    /// A fake runtime that answers every request with `status` and `body`.
    fn runtime(status: &'static str, body: String) -> u16 {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        thread::spawn(move || {
            for mut s in l.incoming().flatten() {
                let mut buf = [0u8; 4096];
                let _ = s.read(&mut buf);
                let out = format!(
                    "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
                let _ = s.write_all(out.as_bytes());
            }
        });
        port
    }

    fn admin_body(port: u16, ttl: u64) -> String {
        json!({"runtime": format!("ws://127.0.0.1:{port}"), "session": "s",
               "admin_credential": "adm-cred-1", "ttl_secs": ttl})
        .to_string()
    }

    #[test]
    fn a_runtime_400_with_its_cap_becomes_our_400_with_the_field() {
        let addr = daemon(604_800);
        let port = runtime(
            "400 Bad Request",
            r#"{"error":"x","max_ttl_secs":86400}"#.to_string(),
        );
        let (status, v) = call(addr, "POST", &admin_body(port, 604_800));
        assert_eq!(status, 400);
        assert_eq!(
            v["error"],
            "the runtime allows a lease of at most 86400 seconds"
        );
        assert_eq!(v["max_ttl_secs"], 86_400);
        assert_eq!(v["max_ttl_profile"], "runtime");
    }

    #[test]
    fn an_old_runtime_400_without_the_field_still_says_mint_failed() {
        let addr = daemon(604_800);
        let port = runtime("400 Bad Request", r#"{"error":"nope"}"#.to_string());
        let (status, v) = call(addr, "POST", &admin_body(port, 604_800));
        assert_eq!(status, 400);
        assert!(
            v["error"]
                .as_str()
                .unwrap()
                .starts_with("mint failed: mint HTTP 400"),
            "{v}"
        );
        assert!(v.get("max_ttl_secs").is_none(), "{v}");
    }

    #[test]
    fn above_24h_a_201_is_never_refused_and_the_deadline_follows_the_runtime() {
        let addr = daemon(604_800);
        // (runtime body, lowest and highest expires_in_secs the 202 may report)
        let cases: [(Value, u64, u64); 6] = [
            (
                json!({"secret": "a-1", "expires_in_secs": 604_799}),
                604_794,
                604_799,
            ), // shorter
            (
                json!({"secret": "a-2", "expires_in_secs": 3600}),
                3595,
                3600,
            ),
            (
                json!({"secret": "a-3", "expires_in_secs": 604_800}),
                604_795,
                604_800,
            ), // equal
            (
                json!({"secret": "a-4", "expires_in_secs": 700_000}),
                604_795,
                604_800,
            ), // longer
            (json!({"secret": "a-5"}), 86_395, 86_400), // absent: the request, at most 24h
            (
                json!({"secret": "a-6", "expires_in_secs": 0}),
                86_395,
                86_400,
            ), // invalid: the request, at most 24h
        ];
        for (body, lo, hi) in cases {
            let port = runtime("201 Created", body.to_string());
            let (status, v) = call(addr, "POST", &admin_body(port, 604_800));
            assert_eq!(status, 202, "{body}: {v}");
            let left = v["expires_in_secs"].as_u64().unwrap();
            assert!((lo..=hi).contains(&left), "{body}: {left}");
        }
        // At 24h or less the same rule applies.
        let port = runtime(
            "201 Created",
            json!({"secret": "attach-2", "expires_in_secs": 3599}).to_string(),
        );
        let (status, v) = call(addr, "POST", &admin_body(port, 86_400));
        assert_eq!(status, 202, "{v}");
        assert!(v["expires_in_secs"].as_u64().unwrap() <= 3599);
    }
}

#[cfg(test)]
mod direct_tests {
    use super::*;
    use rustls::pki_types::{CertificateDer, ServerName};
    use rustls::{ClientConnection, RootCertStore};
    use std::net::TcpStream;

    const WHOIS: &str = r#"{"Node":{"Name":"node.example.ts.net.","StableID":"n1","Tags":[]},"UserProfile":{"LoginName":"user@example.com"}}"#;

    fn whois_cli() -> Arc<CliFn> {
        Arc::new(|args: &[&str], _: Duration| {
            if args.first() == Some(&"whois") {
                Ok(WHOIS.to_string())
            } else {
                Err("unexpected command".to_string())
            }
        })
    }

    fn direct_ctx(mode: WhoIsMode, peer: SocketAddr) -> Arc<DirectCtx> {
        Arc::new(DirectCtx {
            peer,
            cfg: direct_bind::Config {
                port: direct_bind::DEFAULT_PORT,
                mode,
                require_users: vec!["user@example.com".to_string()],
                require_tags: vec![],
            },
            whois: Arc::new(WhoIs::new(whois_cli())),
            audit_path: None,
        })
    }

    fn serve_one(
        stream: impl Read + Write + Send + 'static,
        ctx: Arc<DirectCtx>,
    ) -> thread::JoinHandle<()> {
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let policy = Arc::new(AuthPolicy::new(Some("token".to_string()), vec![], false).unwrap());
        let sessions = Arc::new(McpSessions::default());
        thread::spawn(move || {
            let _ = handle_conn(
                stream,
                registry,
                policy,
                &sessions,
                false,
                Some(ctx),
                crate::lease_cap::Config::DEFAULT,
            );
        })
    }

    fn request(stream: &mut impl Write, auth: bool) {
        let auth = if auth {
            "Authorization: Bearer token\r\n"
        } else {
            ""
        };
        write!(
            stream,
            "GET /attach HTTP/1.1\r\nHost: x\r\n{auth}Content-Length: 0\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
    }

    #[test]
    fn direct_unknown_path_audit_record_is_not_found_and_deny() {
        let path = std::env::temp_dir().join(format!(
            "oab-audit-{}-{}.jsonl",
            std::process::id(),
            now_epoch_secs()
        ));
        let _ = std::fs::remove_file(&path);
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let mut ctx = direct_ctx(WhoIsMode::Audit, addr);
        Arc::get_mut(&mut ctx).unwrap().audit_path = Some(path.clone());
        let server = thread::spawn(move || {
            let (s, _) = listener.accept().unwrap();
            serve_one(s, ctx).join().unwrap();
        });
        let mut client = TcpStream::connect(addr).unwrap();
        write!(
            client,
            "GET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        let mut raw = String::new();
        client.read_to_string(&mut raw).unwrap();
        server.join().unwrap();
        assert_eq!(raw.split_whitespace().nth(1).unwrap(), "404");
        let log = std::fs::read_to_string(&path).unwrap();
        let _ = std::fs::remove_file(&path);
        let rec: serde_json::Value = serde_json::from_str(log.lines().next().unwrap()).unwrap();
        assert_eq!(rec["decision"], "deny");
        assert_eq!(rec["auth"], "not-found");
        assert_eq!(rec["served"], "deny");
    }

    #[test]
    fn direct_unknown_path_is_404_before_auth_and_audited_as_deny() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (s, _) = listener.accept().unwrap();
            serve_one(s, direct_ctx(WhoIsMode::Audit, addr))
                .join()
                .unwrap();
        });
        let mut client = TcpStream::connect(addr).unwrap();
        // No Authorization header: the 404 must come before any auth check.
        write!(
            client,
            "GET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        let mut raw = String::new();
        client.read_to_string(&mut raw).unwrap();
        server.join().unwrap();
        assert_eq!(raw.split_whitespace().nth(1).unwrap(), "404");
    }

    fn plain_roundtrip(mode: WhoIsMode) -> u16 {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (s, _) = listener.accept().unwrap();
            serve_one(s, direct_ctx(mode, addr)).join().unwrap();
        });
        let mut client = TcpStream::connect(addr).unwrap();
        request(&mut client, true);
        let mut raw = String::new();
        client.read_to_string(&mut raw).unwrap();
        server.join().unwrap();
        raw.split_whitespace().nth(1).unwrap().parse().unwrap()
    }

    fn mismatched_roundtrip(mode: WhoIsMode) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (s, _) = listener.accept().unwrap();
            let mut ctx = direct_ctx(mode, addr);
            Arc::get_mut(&mut ctx).unwrap().cfg.require_users = vec!["other@example.com".into()];
            serve_one(s, ctx).join().unwrap();
        });
        let mut client = TcpStream::connect(addr).unwrap();
        request(&mut client, true);
        let mut raw = String::new();
        client.read_to_string(&mut raw).unwrap();
        server.join().unwrap();
        raw
    }

    #[test]
    fn first_hand_whois_enforces_403_but_audit_only_logs() {
        assert_eq!(plain_roundtrip(WhoIsMode::Enforce), 200);
        let raw = mismatched_roundtrip(WhoIsMode::Enforce);
        assert!(raw.starts_with("HTTP/1.1 403 Forbidden"), "{raw}");
        assert!(raw.ends_with("{\"error\":\"forbidden\"}"), "{raw}");

        let raw = mismatched_roundtrip(WhoIsMode::Audit);
        assert!(raw.starts_with("HTTP/1.1 200 OK"), "{raw}");
    }

    #[test]
    fn invalid_bearer_returns_401_even_when_whois_enforced_mismatches() {
        for header in ["", "Authorization: Bearer wrong-token\r\n"] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let addr = listener.local_addr().unwrap();
            let server = thread::spawn(move || {
                let (s, _) = listener.accept().unwrap();
                let mut ctx = direct_ctx(WhoIsMode::Enforce, addr);
                Arc::get_mut(&mut ctx).unwrap().cfg.require_users =
                    vec!["other@example.com".into()];
                serve_one(s, ctx).join().unwrap();
            });
            let mut client = TcpStream::connect(addr).unwrap();
            write!(
                client,
                "POST /mcp HTTP/1.1\r\nHost: x\r\n{header}Content-Length: 2\r\nConnection: close\r\n\r\n{{}}"
            )
            .unwrap();
            let mut raw = String::new();
            client.read_to_string(&mut raw).unwrap();
            server.join().unwrap();
            assert!(raw.starts_with("HTTP/1.1 401 Unauthorized"), "{raw}");
        }
    }

    #[test]
    fn direct_listener_ignores_forwarded_identity_headers() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (s, _) = listener.accept().unwrap();
            let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
            let policy = Arc::new(
                AuthPolicy::new(None, vec!["user@example.com".to_string()], false).unwrap(),
            );
            let sessions = Arc::new(McpSessions::default());
            let ctx = direct_ctx(WhoIsMode::Enforce, addr);
            thread::spawn(move || {
                let _ = handle_conn(
                    s,
                    registry,
                    policy,
                    &sessions,
                    false,
                    Some(ctx),
                    crate::lease_cap::Config::DEFAULT,
                );
            })
            .join()
            .unwrap();
        });
        let mut client = TcpStream::connect(addr).unwrap();
        write!(
            client,
            "GET /attach HTTP/1.1\r\nHost: x\r\nTailscale-User-Login: user@example.com\r\nX-Forwarded-For: 100.64.0.2\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        )
        .unwrap();
        let mut raw = String::new();
        client.read_to_string(&mut raw).unwrap();
        server.join().unwrap();
        assert!(raw.starts_with("HTTP/1.1 401 Unauthorized"), "{raw}");
    }

    #[test]
    fn tls_stream_reaches_the_shared_http_handler() {
        let name = "node.example.ts.net";
        let (crt, key) = direct_bind::self_signed_pem(name);
        let certs = rustls_pemfile::certs(&mut &crt[..])
            .collect::<Result<Vec<CertificateDer<'static>>, _>>()
            .unwrap();
        let key = rustls_pemfile::private_key(&mut &key[..]).unwrap().unwrap();
        let server_cfg = Arc::new(
            rustls::ServerConfig::builder()
                .with_no_client_auth()
                .with_single_cert(certs.clone(), key)
                .unwrap(),
        );

        let mut roots = RootCertStore::empty();
        roots.add(certs[0].clone()).unwrap();
        let client_cfg = Arc::new(
            rustls::ClientConfig::builder()
                .with_root_certificates(roots)
                .with_no_client_auth(),
        );

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (tcp, _) = listener.accept().unwrap();
            let conn = ServerConnection::new(server_cfg).unwrap();
            serve_one(
                StreamOwned::new(conn, tcp),
                direct_ctx(WhoIsMode::Enforce, addr),
            )
            .join()
            .unwrap();
        });
        let server_name = ServerName::try_from(name).unwrap();
        let client_conn = ClientConnection::new(client_cfg, server_name).unwrap();
        let tcp = TcpStream::connect(addr).unwrap();
        let mut tls = StreamOwned::new(client_conn, tcp);
        request(&mut tls, true);
        let mut raw = String::new();
        let mut buf = [0u8; 4096];
        loop {
            match tls.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => raw.push_str(&String::from_utf8_lossy(&buf[..n])),
                Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
                Err(e) => panic!("TLS read: {e}"),
            }
        }
        server.join().unwrap();
        assert!(raw.starts_with("HTTP/1.1 200 OK"), "{raw}");
    }
}
