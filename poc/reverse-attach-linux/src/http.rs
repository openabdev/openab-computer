//! HTTP/1.1 on std sockets: the loopback control server with its routes. (The upstream MCP client
//! is `external.rs`.)

use std::collections::{HashMap, HashSet, VecDeque};
use std::io::{Read, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpListener};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex, RwLock};
use std::thread;
use std::time::Duration;

use rustls::{ServerConnection, StreamOwned};
use serde_json::{json, Value};

use crate::attach::client::{dial_loop, mint, DialGrant, DialTuning};
use crate::attach::store;
use crate::attach::{
    grant_json, new_grant_id, now_epoch_secs, valid_session, GrantInfo, Registry, GRANT_COUNTER,
};
use crate::auth::AuthPolicy;
use crate::direct_bind::{self, bind_action, BindAction, CliFn, Holder, SlotQueue, WhoIs};
use crate::mcp::{answer_request, error_response, parse_request_bytes, UPSTREAMS};

/// How often the direct listener retries its bind while no certificate or tailnet address is ready.
const DIRECT_BIND_RETRY: Duration = direct_bind::ADDRESS_RETRY_EVERY;

// ---------------------------------------------------------------------------
// HTTP control server
// ---------------------------------------------------------------------------

pub fn serve() {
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
    let _direct_renewal = direct.map(|cfg| start_direct(cfg, &registry, &policy, &sessions));

    for stream in listener.incoming() {
        match stream {
            Ok(s) => {
                let reg = registry.clone();
                let pol = policy.clone();
                let ses = sessions.clone();
                let peer_is_loopback = s.peer_addr().map(|a| a.ip().is_loopback()).unwrap_or(false);
                let _ = s.set_read_timeout(Some(Duration::from_secs(30)));
                thread::spawn(move || {
                    if let Err(e) = handle_conn(s, reg, pol, &ses, peer_is_loopback, None) {
                        eprintln!("connection error: {e}");
                    }
                });
            }
            Err(e) => eprintln!("accept error: {e}"),
        }
    }
}

/// Starts the direct listener (openab-computer#257 steps 1 and 2): certificate renewal, and a bind
/// loop that serves the tailnet address the address thread last reported. Returns at once; dropping
/// the returned guard stops both renewal threads and lets the bind loop exit.
fn start_direct(
    cfg: direct_bind::Config,
    registry: &Registry,
    policy: &Arc<AuthPolicy>,
    sessions: &Arc<McpSessions>,
) -> direct_bind::RenewalGuard {
    if !policy.allow_logins().is_empty() {
        eprintln!(
            "direct-bind: MCP_ALLOW_LOGIN is set, so requests on the direct listener that rely on a login are refused; \
             the listener drops the Tailscale identity headers. Use a bearer token for direct clients until step 3."
        );
    }
    let dir = match direct_bind::cert_dir() {
        Ok(d) => d,
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(2);
        }
    };
    let cli: Arc<CliFn> = Arc::new(direct_bind::tailscale_cli);
    let holder: Holder = Arc::new(RwLock::new(None));
    let (addr_tx, addr_rx) = mpsc::channel::<Ipv4Addr>();
    let renewal = direct_bind::spawn_renewal(holder.clone(), cli.clone(), dir, addr_tx);
    let whois = Arc::new(WhoIs::new(cli));
    let audit_path = crate::audit::init_from_env();
    let port = cfg.port;
    // Shared by every listener this server starts, so a rebind does not reset the connection count.
    let conns = SlotQueue::new(DIRECT_CONN_CAP);
    let server = DirectServer {
        holder: holder.clone(),
        registry: registry.clone(),
        policy: policy.clone(),
        sessions: sessions.clone(),
        whois,
        audit_path,
        conns,
    };
    thread::spawn(move || {
        // The address the listener serves, and the stop flag of its accept thread.
        let mut bound: Option<(Ipv4Addr, Arc<AtomicBool>)> = None;
        let mut latest: Option<Ipv4Addr> = None;
        loop {
            match addr_rx.recv_timeout(DIRECT_BIND_RETRY) {
                Ok(ip) => latest = Some(ip),
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => return,
            }
            let Some(ip) = latest else { continue };
            if !server.holder.read().map(|h| h.is_some()).unwrap_or(false) {
                continue;
            }
            let current = bound.as_ref().map(|(b, _)| *b);
            if bind_action(current, ip) == BindAction::Keep {
                continue;
            }
            if let Some((old, stop)) = bound.take() {
                // The old listener stops within one poll (50 ms). Until then both listeners can accept,
                // and a connection the old one accepted finishes on it. The shared cap bounds both.
                stop.store(true, Ordering::SeqCst);
                eprintln!("direct-bind: tailnet address changed {old} -> {ip}; rebinding");
            }
            match TcpListener::bind((ip, port)) {
                Ok(listener) => {
                    eprintln!("direct-bind: listening on the tailnet address, port {port}");
                    let stop = Arc::new(AtomicBool::new(false));
                    let (srv, flag) = (server.clone(), stop.clone());
                    thread::spawn(move || accept_direct(listener, srv, flag));
                    bound = Some((ip, stop));
                }
                Err(e) => eprintln!("direct-bind: not listening yet: bind port {port}: {e}"),
            }
        }
    });
    renewal
}

/// The cap on concurrent direct connections. Each accepted connection gets a thread, which can wait
/// for the TLS handshake and a request for up to 30 seconds, so the count is bounded before the
/// spawn. A connection past the cap is closed at once.
pub(crate) const DIRECT_CONN_CAP: usize = 64;

/// Accepts TLS connections on one tailnet listener until `stop` is set. A connection that arrives
/// before a certificate is installed is dropped.
pub(crate) fn accept_direct(listener: TcpListener, server: DirectServer, stop: Arc<AtomicBool>) {
    if let Err(e) = listener.set_nonblocking(true) {
        eprintln!("direct-bind: accept setup: {e}");
        return;
    }
    while !stop.load(Ordering::SeqCst) {
        let tcp = match listener.accept() {
            Ok((s, _)) => s,
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(50));
                continue;
            }
            Err(e) => {
                eprintln!("direct-bind: accept error: {e}");
                thread::sleep(Duration::from_millis(50));
                continue;
            }
        };
        let _ = tcp.set_nonblocking(false);
        let Ok(peer) = tcp.peer_addr() else {
            continue;
        };
        let Some(config) = server
            .holder
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .clone()
        else {
            continue;
        };
        let slot = match server.conns.try_acquire() {
            Ok(slot) => slot,
            Err(n) => {
                // `n` is the refusal total from the same update that counted this refusal.
                if direct_bind::logs_drop_at(n) {
                    eprintln!("direct-bind: connection limit reached, {n} refused so far");
                }
                continue; // `tcp` is dropped here, which closes the socket.
            }
        };
        let ctx = DirectCtx {
            peer,
            whois: server.whois.clone(),
            audit_path: server.audit_path.clone(),
        };
        let (reg, pol, ses) = (
            server.registry.clone(),
            server.policy.clone(),
            server.sessions.clone(),
        );
        thread::spawn(move || {
            let _slot = slot;
            let _ = tcp.set_read_timeout(Some(Duration::from_secs(30)));
            let _ = tcp.set_write_timeout(Some(Duration::from_secs(30)));
            let Ok(conn) = ServerConnection::new(config) else {
                return;
            };
            let tls = StreamOwned::new(conn, tcp);
            if let Err(e) = handle_conn(tls, reg, pol, &ses, false, Some(&ctx)) {
                eprintln!("connection error: {e}");
            }
        });
    }
}

/// Everything an accept loop needs. Cloned for each tailnet listener, so a rebind keeps the same
/// state and the same connection cap.
#[derive(Clone)]
pub(crate) struct DirectServer {
    pub(crate) holder: Holder,
    pub(crate) registry: Registry,
    pub(crate) policy: Arc<AuthPolicy>,
    pub(crate) sessions: Arc<McpSessions>,
    pub(crate) whois: Arc<WhoIs>,
    pub(crate) audit_path: Option<PathBuf>,
    pub(crate) conns: Arc<SlotQueue>,
}

/// What a direct connection needs for its WhoIs audit line.
#[derive(Clone)]
pub(crate) struct DirectCtx {
    pub(crate) peer: SocketAddr,
    pub(crate) whois: Arc<WhoIs>,
    pub(crate) audit_path: Option<PathBuf>,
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
    /// The request named an `Mcp-Session-Id` this daemon does not hold (404). The direct audit reads it.
    pub(crate) unknown_session: bool,
}

impl McpReply {
    fn text(status: u16, body: &str) -> McpReply {
        McpReply {
            status,
            content_type: "text/plain",
            body: body.to_string(),
            session_id: None,
            unknown_session: false,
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
                unknown_session: false,
            }
        }
    };
    let mut issued = None;
    if req.method == "initialize" {
        issued = Some(sessions.open());
    } else if let Some(sid) = session_id {
        if !sessions.contains(sid) {
            return McpReply {
                unknown_session: true,
                ..McpReply::text(404, "unknown session\n")
            };
        }
    }
    match answer_request(&req, "owner", None) {
        Some(reply) => McpReply {
            status: 200,
            content_type: "application/json",
            body: reply,
            session_id: issued,
            unknown_session: false,
        },
        None => McpReply {
            session_id: issued,
            ..McpReply::text(202, "")
        },
    }
}

/// Writes the `/mcp` reply. Returns true when the request named an unknown session.
fn handle_mcp(stream: &mut impl Write, req: &HttpRequest, sessions: &McpSessions) -> bool {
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
    let unknown_session = reply.unknown_session;
    write_raw(
        stream,
        reply.status,
        reason,
        reply.content_type,
        reply.body.as_bytes(),
        &extra,
    );
    unknown_session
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

fn handle_conn<S: Read + Write>(
    mut stream: S,
    registry: Registry,
    policy: Arc<AuthPolicy>,
    sessions: &McpSessions,
    peer_is_loopback: bool,
    direct: Option<&DirectCtx>,
) -> Result<(), String> {
    let mut req = read_http_request(&mut stream, peer_is_loopback)?;
    if direct.is_some() {
        // A direct caller is not behind `tailscale serve`, so an identity header it sends is only its own
        // claim. Drop it before the policy and the audit see the request.
        req.ts_login = None;
        req.forwarded_for = None;
    }

    // Strip query string from path for routing.
    let route = req.path.split('?').next().unwrap_or("").to_string();

    if req.method == "GET" && route == "/healthz" {
        write_raw(&mut stream, 200, "OK", "text/plain", b"ok", &[]);
        return Ok(());
    }

    // One decision per request: the response below uses it, and the audit records its result.
    let decision = policy.check(&req);
    let principal = match decision {
        Ok(principal) => principal,
        Err(reason) => {
            audit_auth(direct, &policy, "deny");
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

    // A request that passed auth is audited as `allow`, except an unknown MCP session, which is `not-found`.
    // The audit is written after the route answers, off the response path.
    let mut auth = "allow";
    let result = match (req.method.as_str(), route.as_str()) {
        (_, "/mcp") => {
            if handle_mcp(&mut stream, &req, sessions) {
                auth = "not-found";
            }
            Ok(())
        }
        ("POST", "/attach") => handle_attach(&mut stream, &req.body, registry, &principal),
        ("GET", "/attach") => handle_attachments(&mut stream, registry),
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
    };
    audit_auth(direct, &policy, auth);
    result
}

/// Audits the auth result of a direct request. Loopback requests are not audited. The audit runs
/// off the response path: a slow `tailscale whois` must not delay the caller. When every audit slot
/// is taken, the record is dropped and counted, and the response is unchanged.
fn audit_auth(direct: Option<&DirectCtx>, policy: &AuthPolicy, auth: &'static str) {
    let Some(d) = direct else { return };
    match d.whois.audit.try_acquire() {
        Ok(slot) => {
            let d = d.clone();
            let allow = policy.allow_logins().to_vec();
            thread::spawn(move || {
                let _slot = slot;
                audit_direct(&d, &allow, auth)
            });
        }
        Err(n) => {
            // `n` is the refusal total from the same update that counted this refusal. It is logged at
            // 1, 2, 4, ... and the same count goes to the audit log, so a restart can tell "no traffic"
            // from "queue full".
            if direct_bind::logs_drop_at(n) {
                eprintln!("direct-bind: audit queue full, {n} audit record(s) dropped so far");
                if let Some(path) = &d.audit_path {
                    let record = direct_bind::drop_record(n, now_epoch_secs());
                    if let Err(e) = crate::audit::append(path, &record) {
                        eprintln!("audit: could not append to {}: {e}", path.display());
                    }
                }
            }
        }
    }
}

/// Logs and audits the WhoIs identity of a direct request. It never changes the response. `auth` is the
/// policy label for the request, and `enforced` is always false.
fn audit_direct(d: &DirectCtx, allow: &[String], auth: &str) {
    let id = d.whois.lookup(d.peer.ip());
    let (line, record) = direct_bind::audit_record(
        d.peer,
        id.as_ref(),
        allow,
        auth,
        crate::attach::now_epoch_secs(),
    );
    eprintln!("{line}");
    if let Some(path) = &d.audit_path {
        if let Err(e) = crate::audit::append(path, &record) {
            eprintln!("audit: could not append to {}: {e}", path.display());
        }
    }
}

fn bad_request(stream: &mut impl Write, message: &str) -> Result<(), String> {
    let body = json!({ "error": message }).to_string();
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
    if !(1..=86400).contains(&ttl_secs) {
        return bad_request(stream, "ttl_secs must be in 1..=86400");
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
        match mint(runtime, session, admin_credential, ttl_secs) {
            Ok((s, expires_in)) => (s, ttl_secs.min(expires_in)),
            Err(e) => return bad_request(stream, &format!("mint failed: {e}")),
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

fn handle_attachments(stream: &mut impl Write, registry: Registry) -> Result<(), String> {
    let grants: Vec<Value> = {
        let map = registry
            .lock()
            .map_err(|_| "registry poisoned".to_string())?;
        map.values().map(grant_json).collect()
    };
    let body = json!({ "grants": grants }).to_string();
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
                let _ = handle_conn(s, registry.clone(), policy.clone(), &sessions, true, None);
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
