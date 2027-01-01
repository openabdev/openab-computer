//! HTTP/1.1 on std sockets: the loopback control server with its routes. (The upstream MCP client
//! is `external.rs`.)

use std::collections::{HashMap, HashSet, VecDeque};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock, RwLock};
use std::thread;
use std::time::Duration;

use rustls::{ServerConnection, StreamOwned};
use serde_json::{json, Value};

use crate::attach::client::{dial_loop, mint_slot, DialGrant, DialTuning, OwnerDial};
use crate::attach::owner_auth;
use crate::attach::owner_table::OwnerTable;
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
    let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
    match store::init_from_env() {
        Some(path) => eprintln!("grants: persisted at {}", path.display()),
        None => eprintln!("grants: persistence off (MCP_GRANTS_FILE=off)"),
    }
    match crate::audit::init_from_env() {
        Some(path) => eprintln!("audit: profile mappings recorded at {}", path.display()),
        None => eprintln!("audit: off (MCP_AUDIT_FILE=off)"),
    }
    let mut hosts: Vec<String> = LOOPBACK_HOSTS.iter().map(|h| h.to_string()).collect();
    match tailnet_host() {
        Some(name) => {
            hosts.push(normalize_host(&name));
            eprintln!("mcp: Host allow-list: loopback names and this machine's tailnet name");
        }
        None => eprintln!("mcp: Host allow-list: loopback names only (no tailnet name)"),
    }
    let _ = MCP_HOSTS.set(hosts);
    let policy: Arc<AuthPolicy> = match AuthPolicy::from_env() {
        Ok(p) => Arc::new(p),
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(64);
        }
    };
    eprintln!("auth: {}", policy.describe());
    let direct = match direct_bind::Config::from_env() {
        Ok(d) => d,
        Err(e) => {
            eprintln!("{e}");
            std::process::exit(64);
        }
    };
    // The router picks the browser backend (managed child or external listener) and may exit 64.
    let ups = crate::backend::build_for_daemon(&crate::backend::EnvIn::from_env());
    if let Ok(mut g) = UPSTREAMS.lock() {
        *g = ups;
    }

    eprintln!("reverse-attach control server: direct-bind only (no loopback listener)");
    // The owner route: a local Unix socket for the node CLI (`oab-computer owner create`). It is not on
    // the TCP listener, so `/attach` cannot reach it. A failure here leaves observe grants working.
    // The same table is used by the socket (insert), the dial loop (bind) and `DELETE /attach/{id}` (revoke).
    match crate::owner_socket::socket_path() {
        Some(path) => match crate::owner_socket::serve_at_dialing(
            &path,
            owner_table(),
            pairing_codes(),
            Some(registry.clone()),
            policy.session_store.clone(),
        ) {
            Ok(()) => eprintln!("owner: socket at {}", path.display()),
            Err(e) => eprintln!("owner: socket not served at {}: {e}", path.display()),
        },
        None => eprintln!("owner: socket off (no HOME or XDG_STATE_HOME)"),
    }
    spawn_owner_sweeper(owner_table(), OWNER_SWEEP_INTERVAL);
    resume_grants(&registry);
    let sessions = Arc::new(McpSessions::default());
    let table = owner_table();
    run_direct(direct, registry, policy, sessions, lease, table);
}

/// Per-connection context for the standalone tailnet listener.
struct DirectCtx {
    peer: SocketAddr,
    cfg: direct_bind::Config,
    whois: Arc<WhoIs>,
    audit_path: Option<PathBuf>,
    audit_limiter: Arc<direct_bind::PreAuthAuditLimiter>,
    audit_max_bytes: u64,
    allowed_hosts: Option<Vec<String>>,
}

const TLS_POLL_INTERVAL: Duration = Duration::from_millis(250);

/// Returns true only for transient bind failures (interface/address not assigned yet);
/// permanent failures such as `AddrInUse` or `PermissionDenied` return false so the daemon
/// fails closed instead of silently hanging with zero listeners.
fn is_transient_bind_error(err: &std::io::Error) -> bool {
    err.kind() == std::io::ErrorKind::AddrNotAvailable
}

#[allow(clippy::too_many_arguments)]
fn run_direct(
    cfg: direct_bind::Config,
    registry: Registry,
    policy: Arc<AuthPolicy>,
    sessions: Arc<McpSessions>,
    lease: crate::lease_cap::Config,
    table: Arc<OwnerTable>,
) -> ! {
    let holder: TlsHolder = Arc::new(RwLock::new(None));
    let cli: Arc<CliFn> = Arc::new(direct_bind::tailscale_cli);
    let cert_dir = match direct_bind::cert_dir() {
        Ok(dir) => dir,
        Err(e) => {
            eprintln!("direct-bind: fatal: {e}");
            std::process::exit(64);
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
    accept_direct(
        cfg, holder, whois, audit_path, registry, policy, sessions, lease, table,
    );
    std::process::exit(1);
}

fn direct_allowed_hosts(ip: std::net::IpAddr) -> Vec<String> {
    let mut hosts = vec![ip.to_string()];
    if let Some(name) = tailnet_host()
        .map(|s| normalize_host(&s))
        .filter(|s| !s.is_empty())
    {
        if !hosts.contains(&name) {
            hosts.push(name);
        }
    }
    hosts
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

fn append_audit(path: Option<&std::path::Path>, record: &Value, max_bytes: u64) {
    let Some(path) = path else { return };
    if let Err(e) = crate::audit::append_bounded(path, record, max_bytes) {
        eprintln!(
            "direct-bind: could not append whois audit {}: {e}",
            path.display()
        );
    }
}

#[derive(Clone, Copy)]
enum DirectIdentityMode {
    CachedOnly,
    FreshLookup,
}

#[derive(Clone, Copy)]
enum DirectAuditRateLimit {
    PreAuth,
    Unbounded,
}

#[derive(Clone, Copy)]
enum DirectAuditEvent {
    NotFound,
    Deny,
    Allow,
}

impl DirectAuditEvent {
    const fn as_str(self) -> &'static str {
        match self {
            Self::NotFound => "not-found",
            Self::Deny => "deny",
            Self::Allow => "allow",
        }
    }
}

fn direct_principal(id: Option<&direct_bind::Identity>) -> Option<String> {
    let id = id?;
    if let Some(user) = id.user.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        return Some(user.to_lowercase());
    }
    if !id.node.trim().is_empty() {
        return Some(format!("tailnet-node:{}", id.node.trim().to_lowercase()));
    }
    None
}

fn emit_direct_audit(
    ctx: &DirectCtx,
    id: Option<&direct_bind::Identity>,
    served: bool,
    event: DirectAuditEvent,
) {
    let (line, record) = direct_bind::audit_record(
        &ctx.peer.to_string(),
        id,
        &ctx.cfg,
        served,
        event.as_str(),
        now_epoch_secs(),
    );
    eprintln!("{line}");
    append_audit(ctx.audit_path.as_deref(), &record, ctx.audit_max_bytes);
}

fn audit_direct_with_identity(
    ctx: &DirectCtx,
    identity_mode: DirectIdentityMode,
    rate_limit: DirectAuditRateLimit,
    event: DirectAuditEvent,
) -> (bool, Option<direct_bind::Identity>) {
    if matches!(rate_limit, DirectAuditRateLimit::PreAuth)
        && !ctx.audit_limiter.allow(ctx.peer.ip())
    {
        return (false, None);
    }
    let id = match identity_mode {
        DirectIdentityMode::CachedOnly => ctx.whois.lookup_cached(ctx.peer.ip()),
        DirectIdentityMode::FreshLookup => ctx.whois.lookup(ctx.peer.ip()),
    };
    let served = match event {
        DirectAuditEvent::Allow => {
            let (whois_allowed, _reason) = direct_bind::binding_decision(id.as_ref(), &ctx.cfg);
            ctx.cfg.mode != WhoIsMode::Enforce || whois_allowed
        }
        DirectAuditEvent::NotFound | DirectAuditEvent::Deny => false,
    };
    emit_direct_audit(ctx, id.as_ref(), served, event);
    (served, id)
}

/// Resolves peer identity, emits the stderr line, appends the JSONL audit record, and returns
/// whether the request should be served (`false` for pre-auth `NotFound`/`Deny`; for `Allow`,
/// `true` unless `WhoIsMode::Enforce` denies the resolved identity).
fn audit_direct(
    ctx: &DirectCtx,
    identity_mode: DirectIdentityMode,
    rate_limit: DirectAuditRateLimit,
    event: DirectAuditEvent,
) -> bool {
    audit_direct_with_identity(ctx, identity_mode, rate_limit, event).0
}

/// Accept loop for the standalone listener. Binding and certificate startup are retried inside
/// the process: Tailscale may not be up when the user service starts, but later readiness must not
/// require a daemon restart.
// 64 concurrent conns * ~5 MiB max buffered request (~1 MiB headers + 4 MiB body) ≈ 320 MiB worst-case memory;
// 30 s inbound deadline enforces >= ~1.12 Mbps for a max-size body without bounding synchronous handler time,
// and 30 s response write deadline bounds slow-reading clients independently once the response starts.
const DIRECT_MAX_CONCURRENT_CONNS: usize = 64;
const DIRECT_READ_DEADLINE: Duration = Duration::from_secs(30);
const DIRECT_WRITE_DEADLINE: Duration = Duration::from_secs(30);

struct DirectConnGate {
    active: std::sync::atomic::AtomicUsize,
    limit: usize,
}

impl DirectConnGate {
    fn new(limit: usize) -> Arc<Self> {
        Arc::new(Self {
            active: std::sync::atomic::AtomicUsize::new(0),
            limit,
        })
    }

    fn try_acquire(self: &Arc<Self>) -> Option<DirectConnPermit> {
        use std::sync::atomic::Ordering;
        let mut cur = self.active.load(Ordering::Acquire);
        loop {
            if cur >= self.limit {
                return None;
            }
            match self.active.compare_exchange_weak(
                cur,
                cur + 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => {
                    return Some(DirectConnPermit {
                        gate: Arc::clone(self),
                    })
                }
                Err(actual) => cur = actual,
            }
        }
    }

    #[cfg(test)]
    fn active_count(&self) -> usize {
        self.active.load(std::sync::atomic::Ordering::Acquire)
    }
}

struct DirectConnPermit {
    gate: Arc<DirectConnGate>,
}

impl Drop for DirectConnPermit {
    fn drop(&mut self) {
        self.gate
            .active
            .fetch_sub(1, std::sync::atomic::Ordering::Release);
    }
}

trait ResponseDeadline {
    fn begin_response(&mut self) {}
}

impl ResponseDeadline for std::net::TcpStream {}

impl<T: ResponseDeadline + ?Sized> ResponseDeadline for &mut T {
    fn begin_response(&mut self) {
        (**self).begin_response();
    }
}

impl<S: ResponseDeadline + Read + Write> ResponseDeadline for StreamOwned<ServerConnection, S> {
    fn begin_response(&mut self) {
        self.get_mut().begin_response();
    }
}

struct DeadlineStream {
    inner: std::net::TcpStream,
    read_deadline: std::time::Instant,
    write_budget: Duration,
    write_deadline: Option<std::time::Instant>,
}

impl DeadlineStream {
    fn new(inner: std::net::TcpStream, read_budget: Duration, write_budget: Duration) -> Self {
        Self {
            inner,
            read_deadline: std::time::Instant::now() + read_budget,
            write_budget,
            write_deadline: None,
        }
    }

    fn remaining_for(deadline: std::time::Instant) -> std::io::Result<Duration> {
        let remaining = deadline.saturating_duration_since(std::time::Instant::now());
        if remaining.is_zero() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::TimedOut,
                "direct connection deadline exceeded",
            ));
        }
        Ok(remaining)
    }

    fn write_deadline(&self) -> std::time::Instant {
        // Before begin_response() is called (e.g., TLS handshake writes during inbound read),
        // writes belong to the inbound phase and share read_deadline.
        self.write_deadline.unwrap_or(self.read_deadline)
    }

    fn normalize_timeout<T>(res: std::io::Result<T>) -> std::io::Result<T> {
        match res {
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                Err(std::io::Error::new(
                    std::io::ErrorKind::TimedOut,
                    "direct connection deadline exceeded",
                ))
            }
            other => other,
        }
    }
}

impl ResponseDeadline for DeadlineStream {
    fn begin_response(&mut self) {
        self.write_deadline = Some(std::time::Instant::now() + self.write_budget);
    }
}

impl Read for DeadlineStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let remaining = Self::remaining_for(self.read_deadline)?;
        self.inner.set_read_timeout(Some(remaining))?;
        Self::normalize_timeout(self.inner.read(buf))
    }
}

impl Write for DeadlineStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        let remaining = Self::remaining_for(self.write_deadline())?;
        self.inner.set_write_timeout(Some(remaining))?;
        Self::normalize_timeout(self.inner.write(buf))
    }

    fn flush(&mut self) -> std::io::Result<()> {
        let remaining = Self::remaining_for(self.write_deadline())?;
        self.inner.set_write_timeout(Some(remaining))?;
        Self::normalize_timeout(self.inner.flush())
    }
}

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
    table: Arc<OwnerTable>,
) {
    let cli: Arc<CliFn> = Arc::new(direct_bind::tailscale_cli);
    let audit_limiter = Arc::new(direct_bind::PreAuthAuditLimiter::new());
    let conn_gate = DirectConnGate::new(DIRECT_MAX_CONCURRENT_CONNS);
    loop {
        let tls_ready = holder.read().unwrap_or_else(|p| p.into_inner()).is_some();
        if !tls_ready {
            thread::sleep(TLS_POLL_INTERVAL);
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
        let allowed_hosts = Some(direct_allowed_hosts(std::net::IpAddr::V4(ip)));
        let listener = match TcpListener::bind((ip, cfg.port)) {
            Ok(l) => l,
            Err(e) if is_transient_bind_error(&e) => {
                eprintln!("direct-bind: {ip}:{} not available yet: {e}", cfg.port);
                thread::sleep(DIRECT_BIND_RETRY);
                continue;
            }
            Err(e) => {
                // Rationale (R2-F10): PermissionDenied (e.g. privileged port <1024) cannot be fixed
                // by restarting, so exit 64 (RestartPreventExitStatus=64 78). AddrInUse exits 1 so
                // systemd can self-heal across a transient restart overlap, bounded by
                // StartLimitIntervalSec/StartLimitBurst in the unit file.
                let code = if e.kind() == std::io::ErrorKind::PermissionDenied {
                    64
                } else {
                    1
                };
                eprintln!(
                    "direct-bind: fatal bind error on {ip}:{}: {e}; exiting",
                    cfg.port
                );
                std::process::exit(code);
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
                    // Note (R2-F3): same-host processes connecting to the node's own tailnet IP
                    // carry a CGNAT peer address and are treated as inside the host trust boundary;
                    // the remote security boundary is bearer auth + first-hand WhoIs ownership.
                    let tailnet_peer = match peer.ip() {
                        std::net::IpAddr::V4(v4) => direct_bind::is_tailnet_ipv4(v4),
                        std::net::IpAddr::V6(_) => false,
                    };
                    if !tailnet_peer {
                        eprintln!("direct-bind: refused non-tailnet peer {peer}");
                        continue;
                    }
                    // Read the holder before acquiring a connection permit so unready TLS does not
                    // log or count against the cap.
                    let tls_now = holder.read().unwrap_or_else(|p| p.into_inner()).clone();
                    let Some(tls_now) = tls_now else {
                        eprintln!("direct-bind: connection arrived before a certificate was ready");
                        continue;
                    };
                    let Some(_permit) = conn_gate.try_acquire() else {
                        eprintln!(
                            "direct-bind: connection cap reached ({DIRECT_MAX_CONCURRENT_CONNS}); refusing peer {peer}"
                        );
                        continue;
                    };
                    let conn = match ServerConnection::new(tls_now) {
                        Ok(c) => c,
                        Err(e) => {
                            eprintln!("direct-bind: TLS setup failed: {e}");
                            continue;
                        }
                    };
                    let stream = StreamOwned::new(
                        conn,
                        DeadlineStream::new(tcp, DIRECT_READ_DEADLINE, DIRECT_WRITE_DEADLINE),
                    );
                    let ctx = Arc::new(DirectCtx {
                        peer,
                        cfg: cfg.clone(),
                        whois: whois.clone(),
                        audit_path: audit_path.clone(),
                        audit_limiter: audit_limiter.clone(),
                        audit_max_bytes: direct_bind::DIRECT_AUDIT_MAX_BYTES,
                        allowed_hosts: allowed_hosts.clone(),
                    });
                    let reg = registry.clone();
                    let pol = policy.clone();
                    let ses = sessions.clone();
                    let tbl = table.clone();
                    thread::spawn(move || {
                        let _permit = _permit;
                        if let Err(e) =
                            handle_conn(stream, reg, pol, &ses, false, Some(ctx), lease, &tbl)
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

/// How often the daemon drops expired owner rows. `lookup` and `bind` already refuse an expired row, so this
/// only bounds how long a dead row and its secret stay in memory.
const OWNER_SWEEP_INTERVAL: Duration = Duration::from_secs(30);

/// Runs `OwnerTable::sweep` every `interval` on a detached thread, for the life of the process.
pub(crate) fn spawn_owner_sweeper(table: Arc<OwnerTable>, interval: Duration) {
    thread::spawn(move || loop {
        thread::sleep(interval);
        table.sweep(crate::attach::now_epoch_secs());
    });
}

/// The one in-memory owner table of this daemon.
static OWNER_TABLE: OnceLock<Arc<OwnerTable>> = OnceLock::new();

pub(crate) fn owner_table() -> Arc<OwnerTable> {
    OWNER_TABLE
        .get_or_init(|| Arc::new(OwnerTable::default()))
        .clone()
}

/// The one in-memory pairing code table of this daemon (#429).
static PAIRING_CODES: OnceLock<Arc<owner_auth::PairingCodeTable>> = OnceLock::new();

pub(crate) fn pairing_codes() -> Arc<owner_auth::PairingCodeTable> {
    PAIRING_CODES
        .get_or_init(|| Arc::new(owner_auth::PairingCodeTable::default()))
        .clone()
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
    /// The `Host` header, as sent.
    pub(crate) host: Option<String>,
    /// The `Origin` header, as sent. Its presence alone is refused on `/mcp`.
    pub(crate) origin: Option<String>,
}

/// Loopback names `/mcp` always accepts as `Host`.
const LOOPBACK_HOSTS: [&str; 2] = ["127.0.0.1", "localhost"];

/// The port the tailnet name is accepted on as `Host`: the port `tailscale serve` maps for this app.
const TAILNET_PORT: &str = "8444";

/// The `Host` names `/mcp` accepts: the loopback names plus this machine's tailnet name.
/// Set once at startup. Unset (unit tests), it is the loopback names only.
static MCP_HOSTS: OnceLock<Vec<String>> = OnceLock::new();

fn mcp_hosts() -> Vec<String> {
    match MCP_HOSTS.get() {
        Some(hosts) => hosts.clone(),
        None => LOOPBACK_HOSTS.iter().map(|h| h.to_string()).collect(),
    }
}

/// How long startup waits for `tailscale status` before it binds the listener without a tailnet name.
const TAILSCALE_STATUS_TIMEOUT: Duration = Duration::from_secs(3);

/// Runs `program` and returns its stdout if it exits successfully within `limit`. A spawn failure, a non-zero
/// exit or a timeout (the child is killed) all give `None`, so a hung command cannot hold up startup.
fn run_bounded(program: &str, args: &[&str], limit: Duration) -> Option<Vec<u8>> {
    let mut child = std::process::Command::new(program)
        .args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::null())
        .spawn()
        .ok()?;
    let mut pipe = child.stdout.take()?;
    let reader = thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = pipe.read_to_end(&mut buf);
        buf
    });
    let deadline = std::time::Instant::now() + limit;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if std::time::Instant::now() < deadline => {
                thread::sleep(Duration::from_millis(20));
            }
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    };
    let out = reader.join().ok()?;
    status.success().then_some(out)
}

/// This machine's tailnet DNS name: `MCP_TAILNET_HOST` if set, else `Self.DNSName` from
/// `tailscale status --self --json`. `None` when neither is available.
fn tailnet_host() -> Option<String> {
    if let Ok(name) = std::env::var("MCP_TAILNET_HOST") {
        let name = name.trim().to_string();
        return (!name.is_empty()).then_some(name);
    }
    let stdout = run_bounded(
        "tailscale",
        &["status", "--self", "--json"],
        TAILSCALE_STATUS_TIMEOUT,
    )?;
    let doc: Value = serde_json::from_slice(&stdout).ok()?;
    doc["Self"]["DNSName"]
        .as_str()
        .map(str::to_string)
        .filter(|s| !normalize_host(s).is_empty())
}

/// A `Host` value reduced to a name for comparison: port removed, lowercased, trailing dot removed.
pub(crate) fn normalize_host(raw: &str) -> String {
    let name = match raw.strip_prefix('[') {
        Some(rest) => rest.split(']').next().unwrap_or(""),
        None => raw.split(':').next().unwrap_or(""),
    };
    name.trim_end_matches('.').to_ascii_lowercase()
}

/// The transport check, applied to every route after `GET /healthz`: `Origin` is refused
/// whatever its value, and `Host` must name an allowed name. Returns the 403 body, or `None` to pass.
pub(crate) fn mcp_request_rejection(req: &HttpRequest, allowed: &[String]) -> Option<&'static str> {
    if req.origin.is_some() {
        return Some("origin not allowed\n");
    }
    let Some(host) = req.host.as_deref() else {
        return Some("missing Host\n");
    };
    // Loopback names pass on any port. The tailnet name passes with no port or on TAILNET_PORT only.
    let name = normalize_host(host);
    let tailnet_port_ok = matches!(host_port(host), None | Some(TAILNET_PORT));
    if LOOPBACK_HOSTS.contains(&name.as_str()) || (tailnet_port_ok && allowed.contains(&name)) {
        None
    } else {
        Some("host not allowed\n")
    }
}

/// Transport check for the direct-bind listener: refuses any `Origin`, and when allowed hosts are
/// configured refuses missing, foreign, or loopback `Host` values and mismatched ports.
pub(crate) fn direct_request_rejection(
    req: &HttpRequest,
    allowed: Option<&[String]>,
    port: u16,
) -> Option<&'static str> {
    if req.origin.is_some() {
        return Some("origin not allowed\n");
    }
    let hosts = allowed?;
    let Some(host) = req.host.as_deref() else {
        return Some("missing Host\n");
    };
    let name = normalize_host(host);
    let port_str = port.to_string();
    let port_ok = match host_port(host) {
        None => true,
        Some(p) => p == port_str,
    };
    if port_ok && hosts.contains(&name) {
        None
    } else {
        Some("host not allowed\n")
    }
}

/// The port text of a `Host` value, if it has one: `127.0.0.1:9` gives `9`, `[::1]:9` gives `9`, `localhost` gives None.
fn host_port(raw: &str) -> Option<&str> {
    match raw.strip_prefix('[') {
        Some(rest) => rest.split_once(']')?.1.strip_prefix(':'),
        None => raw.split_once(':').map(|(_, port)| port),
    }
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
    let mut host = None;
    let mut origin = None;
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
            } else if name.eq_ignore_ascii_case("host") {
                // Two Host headers could name different hosts to the guard and to the router. Refuse the request.
                if host.is_some() {
                    return Err("duplicate Host header".to_string());
                }
                host = Some(value.to_string());
            } else if name.eq_ignore_ascii_case("origin") {
                origin = Some(value.to_string());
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
        host,
        origin,
    })
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn write_raw(
    stream: &mut (impl Write + ResponseDeadline),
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
    stream.begin_response();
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
#[cfg(test)]
pub(crate) fn mcp_route(
    method: &str,
    content_type: Option<&str>,
    session_id: Option<&str>,
    body: &[u8],
    sessions: &McpSessions,
) -> McpReply {
    mcp_route_with_profile(method, content_type, session_id, body, sessions, "owner")
}

pub(crate) fn mcp_route_with_profile(
    method: &str,
    content_type: Option<&str>,
    session_id: Option<&str>,
    body: &[u8],
    sessions: &McpSessions,
    profile: &str,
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
    match answer_request(&req, profile, None) {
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

fn handle_mcp(
    stream: &mut (impl Write + ResponseDeadline),
    req: &HttpRequest,
    sessions: &McpSessions,
    profile: &str,
) {
    let reply = mcp_route_with_profile(
        &req.method,
        req.content_type.as_deref(),
        req.mcp_session_id.as_deref(),
        &req.body_bytes,
        sessions,
        profile,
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

fn write_response(
    stream: &mut (impl Write + ResponseDeadline),
    status: u16,
    reason: &str,
    body: &str,
) {
    stream.begin_response();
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
    computer_id: Option<String>,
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
            computer_id,
            secret,
            profile,
            deadline_epoch_secs,
            registry,
            grant_id,
            cancelled,
            tuning: DialTuning::default(),
            owner: None,
        });
    });
}

/// Register a freshly created owner row (`created` is the 201 body from the owner socket) in the registry
/// and dial it through the owner table, the same bind path as any owner dial. An incumbent grant for the same
/// (runtime, session) is cancelled and removed, as for `/attach`. The secret stays in the table only.
pub(crate) fn start_owner_dial(
    registry: &Registry,
    table: &Arc<OwnerTable>,
    session_store: &Arc<crate::auth::SessionTokenStore>,
    created: &Value,
    now: u64,
) -> Result<(), String> {
    start_owner_dial_with_principal(
        registry,
        table,
        created,
        now,
        "local owner socket",
        session_store,
    )
    .map(|_| ())
}

fn start_owner_dial_with_principal(
    registry: &Registry,
    table: &Arc<OwnerTable>,
    created: &Value,
    now: u64,
    principal: &str,
    session_store: &Arc<crate::auth::SessionTokenStore>,
) -> Result<Value, String> {
    let text = |k: &str| created.get(k).and_then(Value::as_str).unwrap_or("");
    let (id, runtime, session) = (text("id"), text("runtime"), text("session"));
    let cid = created
        .get("computer_id")
        .and_then(Value::as_str)
        .filter(|s| crate::attach::computer_id::is_valid(s))
        .map(String::from)
        .unwrap_or_else(crate::attach::computer_id::current);
    let Some(row) = table.lookup(id, now) else {
        return Err("owner row is gone".to_string());
    };
    let cancelled = Arc::new(AtomicBool::new(false));
    {
        // Fail closed: a grant the registry cannot list or revoke is never dialled,
        // and its row leaves the table.
        let Ok(mut map) = registry.lock() else {
            table.remove(id);
            return Err("registry poisoned".to_string());
        };
        let replaced: Vec<String> = map
            .iter()
            .filter(|(_, g)| g.runtime == runtime && g.session == session)
            .map(|(old, _)| old.clone())
            .collect();
        for old in replaced {
            session_store.revoke_grant(&old);
            if let Some(g) = map.remove(&old) {
                if g.profile == "owner" {
                    crate::attach::owner_table::revoke_owner(table, &old, &g.cancelled);
                } else {
                    g.cancelled.store(true, Ordering::Release);
                }
            }
        }
        map.insert(
            id.to_string(),
            GrantInfo {
                id: id.to_string(),
                runtime: runtime.to_string(),
                session: session.to_string(),
                computer_id: Some(cid.clone()),
                profile: "owner".to_string(),
                requested_profile: "owner".to_string(),
                warning: None,
                principal: principal.to_string(),
                state: "idle".to_string(),
                ended: None,
                expires_at_epoch_secs: row.expires_at_epoch_secs,
                cancelled: cancelled.clone(),
                reconnect_attempts: 0,
                last_connected_at: None,
                redial_in_secs: None,
                secret: String::new(),
                capability_store: Some(session_store.clone()),
            },
        );
    }
    let grant = DialGrant {
        runtime: runtime.to_string(),
        session: session.to_string(),
        computer_id: Some(cid),
        secret: row.secret,
        profile: "owner".to_string(),
        deadline_epoch_secs: row.expires_at_epoch_secs,
        registry: registry.clone(),
        grant_id: id.to_string(),
        cancelled,
        tuning: DialTuning::default(),
        owner: Some(OwnerDial {
            table: table.clone(),
            id: id.to_string(),
            pinned_ips: match row.target {
                crate::attach::owner_auth::OwnerRuntimeTarget::Literal => None,
                crate::attach::owner_auth::OwnerRuntimeTarget::VerifiedTailnetPeer {
                    pinned_ips,
                } => Some(pinned_ips),
            },
            #[cfg(test)]
            after_bind: None,
        }),
    };
    let response = {
        let map = registry
            .lock()
            .map_err(|_| "registry poisoned".to_string())?;
        grant_json(map.get(id).ok_or_else(|| "grant disappeared".to_string())?)
    };
    thread::spawn(move || dial_loop(grant));
    Ok(response)
}

/// Re-dial every persisted grant still inside its deadline, under its original
/// id (#12). A runtime that has since forgotten the grant (pod replaced) answers
/// the handshake with 401 and the grant ends through the normal disposition.
fn resume_grants(registry: &Registry) {
    resume_grants_from(registry, store::load());
}

/// Owner grants are not resumed: each one is created again after a restart. Observe grants resume as before.
fn resume_grants_from(registry: &Registry, grants: Vec<store::Persisted>) {
    if grants.is_empty() {
        return;
    }
    let grants: Vec<store::Persisted> = grants
        .into_iter()
        .filter(|g| {
            if g.profile == "owner" {
                eprintln!(
                    "grants: owner grant {} is not resumed after a restart",
                    g.id
                );
                return false;
            }
            true
        })
        .collect();
    if let Ok(mut map) = registry.lock() {
        for g in &grants {
            // Pre-#384 persisted grants lack `computer_id`, meaning their secret is bound to the
            // legacy `(session, default)` slot: keep `None` so resume dials `/tools/attach/{session}`.
            let cid = g
                .computer_id
                .clone()
                .filter(|c| crate::attach::computer_id::is_valid(c));
            map.insert(
                g.id.clone(),
                GrantInfo {
                    id: g.id.clone(),
                    runtime: g.runtime.clone(),
                    session: g.session.clone(),
                    computer_id: cid,
                    profile: g.profile.clone(),
                    requested_profile: g.requested_profile.clone(),
                    warning: crate::mcp::profile_warning(&g.requested_profile).map(String::from),
                    principal: g.principal.clone(),
                    state: "idle".to_string(),
                    ended: None,
                    expires_at_epoch_secs: g.expires_at_epoch_secs,
                    cancelled: Arc::new(AtomicBool::new(false)),
                    reconnect_attempts: 0,
                    last_connected_at: None,
                    redial_in_secs: None,
                    secret: g.secret.clone(),
                    capability_store: None,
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
        let cid = g
            .computer_id
            .clone()
            .filter(|c| crate::attach::computer_id::is_valid(c));
        spawn_dial(
            registry,
            g.id,
            g.runtime,
            g.session,
            cid,
            g.profile,
            g.secret,
            g.expires_at_epoch_secs,
            cancelled,
        );
    }
    // Rewrite without whatever expired or was refused while we were down.
    store::save(registry);
}

#[allow(clippy::too_many_arguments)]
fn handle_conn(
    stream: impl Read + Write + ResponseDeadline,
    registry: Registry,
    policy: Arc<AuthPolicy>,
    sessions: &McpSessions,
    peer_is_loopback: bool,
    direct: Option<Arc<DirectCtx>>,
    lease: crate::lease_cap::Config,
    table: &Arc<OwnerTable>,
) -> Result<(), String> {
    handle_conn_with_pairing(
        stream,
        registry,
        policy,
        sessions,
        peer_is_loopback,
        direct,
        lease,
        table,
        &pairing_codes(),
        owner_auth::default_tailscale_status,
    )
}

#[allow(clippy::too_many_arguments)]
fn handle_conn_with_pairing<F>(
    mut stream: impl Read + Write + ResponseDeadline,
    registry: Registry,
    policy: Arc<AuthPolicy>,
    sessions: &McpSessions,
    peer_is_loopback: bool,
    direct: Option<Arc<DirectCtx>>,
    lease: crate::lease_cap::Config,
    table: &Arc<OwnerTable>,
    pairing_codes: &Arc<owner_auth::PairingCodeTable>,
    status_json: F,
) -> Result<(), String>
where
    F: Fn() -> Option<String>,
{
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
        write_raw(
            &mut stream,
            200,
            "OK",
            "text/plain",
            b"ok",
            &[("X-OAB-Computer", "1")],
        );
        return Ok(());
    }

    // The transport check runs on every route after GET /healthz, before auth, so a DNS-rebound or
    // cross-site request is refused whatever token it carries.
    let guard_rejection = if let Some(ctx) = direct.as_deref() {
        direct_request_rejection(&req, ctx.allowed_hosts.as_deref(), ctx.cfg.port)
    } else {
        mcp_request_rejection(&req, &mcp_hosts())
    };
    if let Some(reason) = guard_rejection {
        write_raw(
            &mut stream,
            403,
            "Forbidden",
            "text/plain",
            reason.as_bytes(),
            &[],
        );
        return Ok(());
    }

    // Direct listener: an unknown path is a 404 before the auth check (owner decision, path-first).
    // Never spawn `tailscale whois` or append unbounded audit lines on unauthenticated paths.
    if let Some(ctx) = direct.as_deref() {
        let known = route == "/mcp"
            || route == "/auth/token"
            || route == "/attach"
            || route.starts_with("/attach/");
        if !known {
            audit_direct(
                ctx,
                DirectIdentityMode::CachedOnly,
                DirectAuditRateLimit::PreAuth,
                DirectAuditEvent::NotFound,
            );
            write_response(&mut stream, 404, "Not Found", "{\"error\":\"not found\"}");
            return Ok(());
        }
    }

    if req.method == "POST" && route == "/attach" {
        if let Some(code) = extract_pairing_code(&req) {
            // Pairing-code redemption is strictly direct-bind + WhoIs-verified peer only (#429).
            let verified_principal = if let Some(ctx) = direct.as_deref() {
                let id = ctx.whois.lookup(ctx.peer.ip());
                let allowed = id.as_ref().is_some_and(|identity| {
                    let (whois_allowed, _) =
                        direct_bind::binding_decision(Some(identity), &ctx.cfg);
                    ctx.cfg.mode != WhoIsMode::Enforce || whois_allowed
                });
                if allowed {
                    id.map(|identity| {
                        identity.user.unwrap_or_else(|| {
                            format!(
                                "tailnet-node:{}",
                                identity.node_id.as_deref().unwrap_or(&identity.node)
                            )
                        })
                    })
                } else {
                    None
                }
            } else {
                None
            };
            let Some(principal) = verified_principal else {
                if let Some(ctx) = direct.as_deref() {
                    audit_direct(
                        ctx,
                        DirectIdentityMode::CachedOnly,
                        DirectAuditRateLimit::Unbounded,
                        DirectAuditEvent::Deny,
                    );
                }
                write_response(
                    &mut stream,
                    403,
                    "Forbidden",
                    &json!({ "error": owner_auth::PAIRING_DIRECT_REQUIRED_MESSAGE }).to_string(),
                );
                return Ok(());
            };
            let _ = policy.refresh_and_get_token();
            let expected_generation = Some(policy.session_store.current_generation());
            let status = handle_pairing_attach(
                &mut stream,
                &req.body,
                &code,
                registry,
                &principal,
                table,
                pairing_codes,
                now_epoch_secs(),
                &status_json,
                &policy.session_store,
                expected_generation,
            )?;
            if let Some(ctx) = direct.as_deref() {
                let event = if status == 202 {
                    DirectAuditEvent::Allow
                } else {
                    DirectAuditEvent::Deny
                };
                audit_direct(
                    ctx,
                    DirectIdentityMode::CachedOnly,
                    DirectAuditRateLimit::Unbounded,
                    event,
                );
            }
            return Ok(());
        }
    }

    if route == "/auth/token" {
        if req.method == "DELETE" {
            let revoked =
                crate::auth::AuthPolicy::extract_bearer_token(req.authorization.as_deref())
                    .is_some_and(|tok| policy.session_store.revoke(tok));
            if !revoked {
                if let Some(ctx) = direct.as_deref() {
                    audit_direct(
                        ctx,
                        DirectIdentityMode::CachedOnly,
                        DirectAuditRateLimit::PreAuth,
                        DirectAuditEvent::Deny,
                    );
                }
                write_response(
                    &mut stream,
                    401,
                    "Unauthorized",
                    "{\"error\":\"unauthorized\"}",
                );
                return Ok(());
            }
            if let Some(ctx) = direct.as_deref() {
                audit_direct(
                    ctx,
                    DirectIdentityMode::FreshLookup,
                    DirectAuditRateLimit::Unbounded,
                    DirectAuditEvent::Allow,
                );
            }
            write_raw(&mut stream, 204, "No Content", "text/plain", b"", &[]);
            return Ok(());
        }

        let (mut principal, auth_gen) = match policy.check_with_generation(&req) {
            Ok(pair) => pair,
            Err(reason) => {
                if let Some(ctx) = direct.as_deref() {
                    audit_direct(
                        ctx,
                        DirectIdentityMode::CachedOnly,
                        DirectAuditRateLimit::PreAuth,
                        DirectAuditEvent::Deny,
                    );
                }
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
        if let Some(ctx) = direct.as_deref() {
            let id = ctx.whois.lookup(ctx.peer.ip());
            let (whois_allowed, _reason) = direct_bind::binding_decision(id.as_ref(), &ctx.cfg);
            let binding_ok = ctx.cfg.mode != WhoIsMode::Enforce || whois_allowed;
            if !binding_ok {
                emit_direct_audit(ctx, id.as_ref(), false, DirectAuditEvent::Allow);
                write_response(&mut stream, 403, "Forbidden", "{\"error\":\"forbidden\"}");
                return Ok(());
            }
            let Some(bound) = direct_principal(id.as_ref()) else {
                emit_direct_audit(ctx, id.as_ref(), false, DirectAuditEvent::Deny);
                eprintln!(
                    "deny {} {} : whois identity unavailable for direct mint",
                    req.method, route
                );
                write_response(&mut stream, 403, "Forbidden", "{\"error\":\"forbidden\"}");
                return Ok(());
            };
            emit_direct_audit(ctx, id.as_ref(), true, DirectAuditEvent::Allow);
            principal = bound;
        }
        if req.method != "POST" {
            write_response(
                &mut stream,
                405,
                "Method Not Allowed",
                "{\"error\":\"method not allowed\"}",
            );
            return Ok(());
        }
        let mut requested_ttl: Option<u64> = None;
        if !req.body.trim().is_empty() {
            let parsed: Value = match serde_json::from_str::<Value>(&req.body) {
                Ok(v) if v.is_object() => v,
                _ => return bad_request(&mut stream, "body must be a JSON object"),
            };
            if let Some(ttl_val) = parsed.get("ttl_secs") {
                match parse_ttl_secs(ttl_val, policy.session_store.max_session_ttl_secs) {
                    Some(t) => requested_ttl = Some(t),
                    None => {
                        return bad_request(
                            &mut stream,
                            &format!(
                                "ttl_secs must be in 1..={}",
                                policy.session_store.max_session_ttl_secs
                            ),
                        )
                    }
                }
            }
        }
        // Re-check token file before minting so a file rotation during WhoIs bumps generation
        // and prevents the in-flight request from minting under the pre-rotation generation (F8).
        let _ = policy.refresh_and_get_token();
        let minted = match policy.session_store.mint_session_for_generation(
            &principal,
            requested_ttl,
            Some(auth_gen),
        ) {
            Ok(m) => m,
            Err(crate::auth::MintError::GenerationMismatch) => {
                eprintln!(
                    "deny {} {} : bootstrap token rotated during mint",
                    req.method, route
                );
                write_response(
                    &mut stream,
                    401,
                    "Unauthorized",
                    "{\"error\":\"unauthorized\"}",
                );
                return Ok(());
            }
            Err(crate::auth::MintError::InvalidTtl(msg)) => return bad_request(&mut stream, &msg),
            Err(crate::auth::MintError::ExpiredCapability) => {
                return bad_request(
                    &mut stream,
                    "capability token expires_at must be in the future",
                )
            }
        };
        let payload = json!({
            "token": minted.token,
            "token_type": "Bearer",
            "expires_in_secs": minted.expires_in_secs,
            "expires_at": crate::attach::format_iso8601_utc(minted.expires_at_epoch_secs),
            "principal": minted.principal,
            "generation": minted.generation,
        });
        write_response(&mut stream, 200, "OK", &payload.to_string());
        return Ok(());
    }

    let (bootstrap_opt, _) = policy.refresh_and_get_token();
    let mut verified_scope: Option<crate::auth::TokenScope> = None;
    let mut auth_gen: Option<u64> = None;
    let principal = if let Some(bootstrap) = bootstrap_opt {
        let presented = crate::auth::AuthPolicy::extract_bearer_token(req.authorization.as_deref());
        let verified = presented.and_then(|tok| policy.session_store.verify(tok));
        let Some(verified) = verified else {
            if let Some(ctx) = direct.as_deref() {
                audit_direct(
                    ctx,
                    DirectIdentityMode::CachedOnly,
                    DirectAuditRateLimit::PreAuth,
                    DirectAuditEvent::Deny,
                );
            }
            let reason = if presented
                .is_some_and(|p| crate::auth::constant_time_eq(p.as_bytes(), bootstrap.as_bytes()))
            {
                "bootstrap credential rejected on data plane; mint a session token via POST /auth/token"
            } else {
                "missing, expired, or invalid session token"
            };
            eprintln!("deny {} {} : {reason}", req.method, route);
            write_response(
                &mut stream,
                401,
                "Unauthorized",
                "{\"error\":\"unauthorized\"}",
            );
            return Ok(());
        };
        verified_scope = Some(verified.scope);
        auth_gen = Some(verified.generation);
        if let Some(ctx) = direct.as_deref() {
            let id = ctx.whois.lookup(ctx.peer.ip());
            let (whois_allowed, _) = direct_bind::binding_decision(id.as_ref(), &ctx.cfg);
            if ctx.cfg.mode == WhoIsMode::Enforce && !whois_allowed {
                emit_direct_audit(ctx, id.as_ref(), false, DirectAuditEvent::Allow);
                write_response(&mut stream, 403, "Forbidden", "{\"error\":\"forbidden\"}");
                return Ok(());
            }
            match policy.decide_identity_only_direct(
                id.as_ref().and_then(|i| i.user.as_deref()),
                id.as_ref().map(|i| i.node.as_str()),
                &verified.principal,
            ) {
                Ok(p) => {
                    emit_direct_audit(ctx, id.as_ref(), true, DirectAuditEvent::Allow);
                    p
                }
                Err(reason) => {
                    emit_direct_audit(ctx, id.as_ref(), false, DirectAuditEvent::Deny);
                    eprintln!("deny {} {} : {reason}", req.method, route);
                    write_response(&mut stream, 403, "Forbidden", "{\"error\":\"forbidden\"}");
                    return Ok(());
                }
            }
        } else {
            match policy.decide_identity_only(
                req.ts_login.as_deref(),
                req.forwarded_for.is_some(),
                req.peer_is_loopback,
                &verified.principal,
            ) {
                Ok(p) => p,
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
            }
        }
    } else {
        let principal = match policy.check(&req) {
            Ok(principal) => principal,
            Err(reason) => {
                if let Some(ctx) = direct.as_deref() {
                    audit_direct(
                        ctx,
                        DirectIdentityMode::CachedOnly,
                        DirectAuditRateLimit::PreAuth,
                        DirectAuditEvent::Deny,
                    );
                }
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
        if let Some(ctx) = direct.as_deref() {
            if !audit_direct(
                ctx,
                DirectIdentityMode::FreshLookup,
                DirectAuditRateLimit::Unbounded,
                DirectAuditEvent::Allow,
            ) {
                write_response(&mut stream, 403, "Forbidden", "{\"error\":\"forbidden\"}");
                return Ok(());
            }
        }
        principal
    };

    let mcp_profile: &str = match &verified_scope {
        Some(crate::auth::TokenScope::AttachCapability(scope)) => {
            if !scope.allows_route(&req.method, &route) {
                eprintln!(
                    "deny {} {} : capability token scope denied for grant {}",
                    req.method, route, scope.grant_id
                );
                write_response(
                    &mut stream,
                    403,
                    "Forbidden",
                    "{\"error\":\"capability token scope denied\"}",
                );
                return Ok(());
            }
            &scope.profile
        }
        _ => "owner",
    };

    match (req.method.as_str(), route.as_str()) {
        (_, "/mcp") => {
            handle_mcp(&mut stream, &req, sessions, mcp_profile);
            Ok(())
        }
        ("POST", "/attach") => handle_attach(
            &mut stream,
            &req.body,
            registry,
            &principal,
            lease,
            table,
            &policy.session_store,
            auth_gen,
        ),
        ("GET", "/attach") => handle_attachments(&mut stream, registry, lease),
        _ if route.starts_with("/attach/") => {
            let grant_id = route.trim_start_matches("/attach/");
            // Only `/attach/{id}` exists. `/attach/{id}/authorize` was removed with the passphrase.
            if grant_id.contains('/') {
                let body = json!({ "error": "not found" }).to_string();
                write_response(&mut stream, 404, "Not Found", &body);
                return Ok(());
            }
            match req.method.as_str() {
                "GET" => handle_attachment(&mut stream, registry, grant_id),
                "DELETE" => handle_delete_attachment(
                    &mut stream,
                    registry,
                    table,
                    &policy.session_store,
                    grant_id,
                ),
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

fn bad_request(stream: &mut (impl Write + ResponseDeadline), message: &str) -> Result<(), String> {
    let body = json!({ "error": message }).to_string();
    write_response(stream, 400, "Bad Request", &body);
    Ok(())
}

fn bad_gateway(stream: &mut (impl Write + ResponseDeadline), message: &str) -> Result<(), String> {
    let body = json!({ "error": message }).to_string();
    write_response(stream, 502, "Bad Gateway", &body);
    Ok(())
}

/// A lease rejection: the message, `max_ttl_secs` and `max_ttl_profile`. The limit names the profile
/// whose ceiling it is, or `runtime` for the runtime's own cap, so a client can show it correctly.
fn bad_request_with(
    stream: &mut (impl Write + ResponseDeadline),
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

fn extract_pairing_code(req: &HttpRequest) -> Option<String> {
    let parsed: Value = serde_json::from_str(&req.body).ok()?;
    let code = parsed.get("pairing_code")?.as_str()?;
    if code.is_empty() {
        None
    } else {
        Some(code.to_string())
    }
}

struct CapabilityRollback<'a> {
    store: &'a crate::auth::SessionTokenStore,
    grant_id: String,
    committed: bool,
}

impl Drop for CapabilityRollback<'_> {
    fn drop(&mut self) {
        if !self.committed {
            self.store.revoke_grant(&self.grant_id);
        }
    }
}

fn attach_capability_fields(response: &mut Value, minted: &crate::auth::MintedToken) {
    if let Some(obj) = response.as_object_mut() {
        obj.insert(
            "capability_token".to_string(),
            Value::String(minted.token.clone()),
        );
        obj.insert(
            "capability_expires_in_secs".to_string(),
            Value::Number(minted.expires_in_secs.into()),
        );
        obj.insert(
            "capability_expires_at".to_string(),
            Value::String(crate::attach::format_iso8601_utc(
                minted.expires_at_epoch_secs,
            )),
        );
        if let crate::auth::TokenScope::AttachCapability(scope) = &minted.scope {
            obj.insert("capability_scope".to_string(), scope.to_json());
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn handle_pairing_attach<F>(
    stream: &mut (impl Write + ResponseDeadline),
    body: &str,
    code: &str,
    registry: Registry,
    principal: &str,
    table: &Arc<OwnerTable>,
    pairing_codes: &Arc<owner_auth::PairingCodeTable>,
    now: u64,
    status_json: F,
    session_store: &Arc<crate::auth::SessionTokenStore>,
    expected_generation: Option<u64>,
) -> Result<u16, String>
where
    F: FnOnce() -> Option<String>,
{
    let parsed: Value = match serde_json::from_str(body) {
        Ok(v) => v,
        Err(e) => {
            bad_request(stream, &format!("invalid JSON: {e}"))?;
            return Ok(400);
        }
    };
    let Some(runtime) = parsed.get("runtime").and_then(Value::as_str) else {
        bad_request(stream, "runtime (ws:// or wss:// URL) is required")?;
        return Ok(400);
    };
    let Some(session) = parsed.get("session").and_then(Value::as_str) else {
        bad_request(stream, "session is required")?;
        return Ok(400);
    };
    let guard = match pairing_codes.begin_redeem(code, session, now) {
        Ok(g) => g,
        Err(owner_auth::RedeemError::Invalid) => {
            write_response(
                stream,
                403,
                "Forbidden",
                &json!({ "error": owner_auth::PAIRING_CODE_INVALID_MESSAGE }).to_string(),
            );
            return Ok(403);
        }
        Err(owner_auth::RedeemError::SessionMismatch) => {
            bad_request(stream, owner_auth::PAIRING_SESSION_MISMATCH_MESSAGE)?;
            return Ok(400);
        }
    };

    if !(runtime.starts_with("ws://") || runtime.starts_with("wss://")) {
        bad_request(stream, "runtime must start with ws:// or wss://")?;
        return Ok(400);
    }
    if !valid_session(session) {
        bad_request(stream, "session must match ^[a-z0-9-]{1,32}$")?;
        return Ok(400);
    }
    let ttl_secs = parsed
        .get("ttl_secs")
        .and_then(Value::as_u64)
        .unwrap_or(owner_auth::OWNER_GRANT_MAX_SECONDS);
    let effective_ttl_req = ttl_secs.min(guard.entry_ttl_secs());
    if !owner_auth::owner_ttl_allowed(effective_ttl_req) {
        bad_request_with(
            stream,
            &format!(
                "ttl_secs must be in 1..={}",
                owner_auth::OWNER_GRANT_MAX_SECONDS
            ),
            owner_auth::OWNER_GRANT_MAX_SECONDS,
            "owner",
        )?;
        return Ok(400);
    }
    let secret = parsed.get("secret").and_then(Value::as_str).unwrap_or("");
    let admin_credential = parsed
        .get("admin_credential")
        .and_then(Value::as_str)
        .unwrap_or("");
    let has_secret = !secret.is_empty();
    let has_admin = !admin_credential.is_empty();
    if has_secret == has_admin {
        bad_request(
            stream,
            "exactly one of secret / admin_credential must be provided",
        )?;
        return Ok(400);
    }
    let req_computer_id = match parsed.get("computer_id") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.clone()),
        Some(_) => {
            bad_request(stream, "computer_id must be a string")?;
            return Ok(400);
        }
    };
    let legacy_slot = match parsed.get("legacy_slot") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(b)) => *b,
        Some(_) => {
            bad_request(stream, "legacy_slot must be a boolean")?;
            return Ok(400);
        }
    };
    if req_computer_id.is_some() && legacy_slot {
        bad_request(stream, "provide at most one of computer_id or legacy_slot")?;
        return Ok(400);
    }
    if let Some(ref cid) = req_computer_id {
        if !crate::attach::computer_id::is_valid(cid) {
            bad_request(
                stream,
                "computer_id must match [a-zA-Z0-9_-]{1,64} without __",
            )?;
            return Ok(400);
        }
    }
    let Some(target) = owner_auth::verify_owner_runtime_with(runtime, status_json) else {
        bad_request(stream, owner_auth::RUNTIME_REFUSED)?;
        return Ok(400);
    };
    let (effective_secret, expires_in_secs, computer_id): (String, u64, Option<String>) =
        if has_admin {
            let req_cid: Option<String> = if legacy_slot {
                None
            } else {
                Some(req_computer_id.unwrap_or_else(crate::attach::computer_id::current))
            };
            match mint_slot(
                runtime,
                session,
                admin_credential,
                effective_ttl_req,
                req_cid.as_deref(),
                legacy_slot,
            ) {
                Ok(out) => (
                    out.secret,
                    effective_ttl_req.min(out.expires_in),
                    out.computer_id,
                ),
                Err(f) => match f.max_ttl_secs {
                    Some(n) => {
                        bad_request_with(
                            stream,
                            &format!("the runtime allows a lease of at most {n} seconds"),
                            n,
                            "runtime",
                        )?;
                        return Ok(400);
                    }
                    None => {
                        bad_gateway(stream, &format!("mint failed: {}", f.message))?;
                        return Ok(502);
                    }
                },
            }
        } else {
            let slot = if let Some(cid) = req_computer_id {
                Some(cid)
            } else if legacy_slot {
                None
            } else {
                bad_request(
                    stream,
                    "secret-only /attach requires computer_id or legacy_slot: true",
                )?;
                return Ok(400);
            };
            (secret.to_string(), effective_ttl_req, slot)
        };

    let grant_id = new_grant_id();
    let deadline = now.saturating_add(expires_in_secs);
    let cap_scope = crate::auth::AttachCapabilityScope {
        session: session.to_string(),
        grant_id: grant_id.clone(),
        profile: "owner".to_string(),
        runtime: runtime.to_string(),
    };
    let minted_cap = match session_store.mint_attach_capability_for_generation(
        cap_scope,
        principal,
        deadline,
        expected_generation,
    ) {
        Ok(m) => m,
        Err(crate::auth::MintError::GenerationMismatch) => {
            write_response(stream, 401, "Unauthorized", "{\"error\":\"unauthorized\"}");
            return Ok(401);
        }
        Err(crate::auth::MintError::ExpiredCapability) => {
            bad_request(stream, "capability token expires_at must be in the future")?;
            return Ok(400);
        }
        Err(crate::auth::MintError::InvalidTtl(msg)) => {
            bad_request(stream, &msg)?;
            return Ok(400);
        }
    };
    let mut rollback = CapabilityRollback {
        store: session_store,
        grant_id: grant_id.clone(),
        committed: false,
    };
    let row = crate::attach::owner_table::OwnerRow {
        id: grant_id.clone(),
        session: session.to_string(),
        secret: effective_secret,
        expires_at_epoch_secs: deadline,
        target,
    };
    if !table.insert(row) {
        write_response(
            stream,
            500,
            "Internal Server Error",
            &json!({ "error": "grant id already in use" }).to_string(),
        );
        return Ok(500);
    }
    let created = json!({
        "id": grant_id,
        "profile": "owner",
        "session": session,
        "runtime": runtime,
        "computer_id": computer_id.unwrap_or_else(crate::attach::computer_id::current),
        "expires_in_secs": expires_in_secs,
    });
    match start_owner_dial_with_principal(&registry, table, &created, now, principal, session_store)
    {
        Ok(mut response) => {
            rollback.committed = true;
            guard.consume();
            owner_auth::notify("created", &grant_id, session, runtime, principal);
            attach_capability_fields(&mut response, &minted_cap);
            write_response(stream, 202, "Accepted", &response.to_string());
            Ok(202)
        }
        Err(e) => {
            table.remove(&grant_id);
            write_response(
                stream,
                500,
                "Internal Server Error",
                &json!({ "error": format!("owner grant not started: {e}") }).to_string(),
            );
            Ok(500)
        }
    }
}

fn parse_ttl_secs(val: &Value, max_ttl_secs: u64) -> Option<u64> {
    if let Some(u) = val.as_u64() {
        return (1..=max_ttl_secs).contains(&u).then_some(u);
    }
    if let Some(f) = val.as_f64() {
        if f.is_finite() && f.fract() == 0.0 && f >= 1.0 && f <= max_ttl_secs as f64 {
            return Some(f as u64);
        }
    }
    None
}

#[allow(clippy::too_many_arguments)]
fn handle_attach(
    stream: &mut (impl Write + ResponseDeadline),
    body: &str,
    registry: Registry,
    principal: &str,
    lease: crate::lease_cap::Config,
    table: &Arc<OwnerTable>,
    session_store: &Arc<crate::auth::SessionTokenStore>,
    expected_generation: Option<u64>,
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
    // Owner grants are created only on the machine they control (the local Unix owner socket),
    // never over /attach. Refused before TTL validation, minting, registration, or dialling.
    if profile == "owner" {
        write_response(
            stream,
            403,
            "Forbidden",
            &json!({ "error": owner_auth::OWNER_LOCAL_ONLY_MESSAGE }).to_string(),
        );
        return Ok(());
    }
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
    let req_computer_id = match parsed.get("computer_id") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.clone()),
        Some(_) => return bad_request(stream, "computer_id must be a string"),
    };
    let legacy_slot = match parsed.get("legacy_slot") {
        None | Some(Value::Null) => false,
        Some(Value::Bool(b)) => *b,
        Some(_) => return bad_request(stream, "legacy_slot must be a boolean"),
    };
    if req_computer_id.is_some() && legacy_slot {
        return bad_request(stream, "provide at most one of computer_id or legacy_slot");
    }
    if let Some(ref cid) = req_computer_id {
        if !crate::attach::computer_id::is_valid(cid) {
            return bad_request(
                stream,
                "computer_id must match [a-zA-Z0-9_-]{1,64} without __",
            );
        }
    }
    // Resolve secret + deadline + slot.
    let (effective_secret, expires_in_secs, computer_id): (String, u64, Option<String>) =
        if has_admin {
            let req_cid: Option<String> = if legacy_slot {
                None
            } else {
                Some(req_computer_id.unwrap_or_else(crate::attach::computer_id::current))
            };
            match mint_slot(
                runtime,
                session,
                admin_credential,
                ttl_secs,
                req_cid.as_deref(),
                legacy_slot,
            ) {
                Ok(out) => {
                    // The runtime refuses a lease above its ceiling itself (400 with max_ttl_secs), so nothing is
                    // refused after a 201: the stored deadline is the shorter of the request and what it reported.
                    (out.secret, ttl_secs.min(out.expires_in), out.computer_id)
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
                    None => return bad_gateway(stream, &format!("mint failed: {}", f.message)),
                },
            }
        } else {
            let slot = if let Some(cid) = req_computer_id {
                Some(cid)
            } else if legacy_slot {
                None
            } else {
                return bad_request(
                    stream,
                    "secret-only /attach requires computer_id or legacy_slot: true",
                );
            };
            (secret.to_string(), ttl_secs, slot)
        };

    let deadline = now_epoch_secs().saturating_add(expires_in_secs);
    let grant_id = new_grant_id();
    let cancelled = Arc::new(AtomicBool::new(false));

    // Atomically pre-mint the scoped capability token BEFORE replacing any incumbent grant,
    // inserting into the registry, saving to disk, or spawning the dial loop (PR #418 R2 F9).
    let cap_scope = crate::auth::AttachCapabilityScope {
        session: session.to_string(),
        grant_id: grant_id.clone(),
        profile: profile.clone(),
        runtime: runtime.to_string(),
    };
    let minted_cap = match session_store.mint_attach_capability_for_generation(
        cap_scope,
        principal,
        deadline,
        expected_generation,
    ) {
        Ok(m) => m,
        Err(crate::auth::MintError::GenerationMismatch) => {
            write_response(stream, 401, "Unauthorized", "{\"error\":\"unauthorized\"}");
            return Ok(());
        }
        Err(crate::auth::MintError::ExpiredCapability) => {
            return bad_request(stream, "capability token expires_at must be in the future");
        }
        Err(crate::auth::MintError::InvalidTtl(msg)) => return bad_request(stream, &msg),
    };
    let mut rollback = CapabilityRollback {
        store: session_store,
        grant_id: grant_id.clone(),
        committed: false,
    };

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
            session_store.revoke_grant(&id);
            if let Some(old) = map.remove(&id) {
                if old.profile == "owner" {
                    // Row out of the owner table first, then the cancel flag.
                    crate::attach::owner_table::revoke_owner(table, &id, &old.cancelled);
                } else {
                    old.cancelled.store(true, Ordering::Release);
                }
            }
        }
        map.insert(
            grant_id.clone(),
            GrantInfo {
                id: grant_id.clone(),
                runtime: runtime.to_string(),
                session: session.to_string(),
                computer_id: computer_id.clone(),
                profile: profile.clone(),
                requested_profile: resolved.requested.clone(),
                warning: resolved.warning.map(String::from),
                principal: principal.to_string(),
                state: "idle".to_string(),
                ended: None,
                expires_at_epoch_secs: deadline,
                cancelled: cancelled.clone(),
                reconnect_attempts: 0,
                last_connected_at: None,
                redial_in_secs: None,
                secret: effective_secret.clone(),
                capability_store: Some(session_store.clone()),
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
        computer_id,
        profile.clone(),
        effective_secret,
        deadline,
        cancelled,
    );

    let mut response = {
        let map = registry
            .lock()
            .map_err(|_| "registry poisoned".to_string())?;
        grant_json(
            map.get(&grant_id)
                .ok_or_else(|| "grant disappeared".to_string())?,
        )
    };
    rollback.committed = true;
    attach_capability_fields(&mut response, &minted_cap);
    write_response(stream, 202, "Accepted", &response.to_string());
    Ok(())
}

fn handle_attachments(
    stream: &mut (impl Write + ResponseDeadline),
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
        "computer_id": crate::attach::computer_id::current(),
        "grants": grants,
        "max_lease_secs": lease.max_lease_secs,
        "owner_max_lease_secs": crate::lease_cap::ceiling("owner", lease.max_lease_secs),
    })
    .to_string();
    write_response(stream, 200, "OK", &body);
    Ok(())
}

fn handle_attachment(
    stream: &mut (impl Write + ResponseDeadline),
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
    stream: &mut (impl Write + ResponseDeadline),
    registry: Registry,
    table: &Arc<OwnerTable>,
    session_store: &crate::auth::SessionTokenStore,
    grant_id: &str,
) -> Result<(), String> {
    let removed = registry
        .lock()
        .map_err(|_| "registry poisoned".to_string())?
        .remove(grant_id);
    session_store.revoke_grant(grant_id);
    match removed {
        Some(grant) => {
            if grant.profile == "owner" {
                // Row out under the table lock first, then the cancel flag.
                crate::attach::owner_table::revoke_owner(table, grant_id, &grant.cancelled);
            } else {
                grant.cancelled.store(true, Ordering::Release);
            }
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
                    &owner_table(),
                );
            }
        });
        let post = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json";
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

        let text = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain";
        assert_eq!(exchange(addr, text, ping).0, 415);
        let none = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1";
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

        assert_eq!(
            exchange(addr, "GET /mcp HTTP/1.1\r\nHost: 127.0.0.1", "").0,
            405
        );

        let delete = format!("DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nMcp-Session-Id: {sid}");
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
mod run_bounded_tests {
    //! The bound on the startup `tailscale status` call.
    use super::*;
    use std::time::Instant;

    #[test]
    fn run_bounded_gives_up_on_a_command_that_outlives_the_limit() {
        let started = Instant::now();
        let out = run_bounded("sleep", &["30"], Duration::from_millis(300));
        assert!(out.is_none());
        assert!(started.elapsed() < Duration::from_secs(10));
    }

    #[test]
    fn run_bounded_returns_stdout_of_a_command_that_finishes() {
        let out = run_bounded("echo", &["hello"], Duration::from_secs(10)).unwrap();
        assert_eq!(out, b"hello\n");
    }

    #[test]
    fn run_bounded_treats_failure_and_a_missing_program_as_none() {
        assert!(run_bounded("false", &[], Duration::from_secs(10)).is_none());
        assert!(run_bounded("oab-no-such-program", &[], Duration::from_secs(10)).is_none());
    }
}

#[cfg(test)]
mod mcp_guard_tests {
    //! The `/mcp` Host and Origin rule, as a table.
    use super::*;

    fn req(host: Option<&str>, origin: Option<&str>) -> HttpRequest {
        HttpRequest {
            method: "POST".into(),
            path: "/mcp".into(),
            body: String::new(),
            body_bytes: vec![],
            authorization: None,
            ts_login: None,
            forwarded_for: None,
            peer_is_loopback: true,
            content_type: None,
            mcp_session_id: None,
            host: host.map(str::to_string),
            origin: origin.map(str::to_string),
        }
    }

    #[test]
    fn host_and_origin_table() {
        let allowed: Vec<String> = ["127.0.0.1", "localhost", "box.example.ts.net"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let accept = [
            "127.0.0.1",
            "127.0.0.1:9095",
            "localhost",
            "LOCALHOST:9090",
            "localhost.",
            "box.example.ts.net",
            "BOX.example.ts.net.:8444",
            "box.example.ts.net:8444",
        ];
        for h in accept {
            assert_eq!(
                mcp_request_rejection(&req(Some(h), None), &allowed),
                None,
                "{h}"
            );
        }
        let refuse = [
            "evil.test",
            "127.0.0.1.evil.test",
            "localhost.evil.test",
            "box.example.ts.net.evil.test",
            "box.example.ts.net:9444",
            "box.example.ts.net:80",
            "box.example.ts.net:",
            "[::1]:9090",
            "",
        ];
        for h in refuse {
            assert_eq!(
                mcp_request_rejection(&req(Some(h), None), &allowed),
                Some("host not allowed\n"),
                "{h}"
            );
        }
        assert_eq!(
            mcp_request_rejection(&req(None, None), &allowed),
            Some("missing Host\n")
        );
        // Any Origin is refused, even with an allowed Host.
        for o in ["null", "https://example.test", ""] {
            assert_eq!(
                mcp_request_rejection(&req(Some("127.0.0.1"), Some(o)), &allowed),
                Some("origin not allowed\n"),
                "{o:?}"
            );
        }
    }
}

#[cfg(test)]
mod owner_grant_socket_tests {
    //! Owner grants and `/mcp` over a real socket through `handle_conn`: the runtime allow-list,
    //! resume, and the Host and Origin rule. Each test uses 127.0.0.1:0.
    use super::*;
    use std::net::{SocketAddr, TcpStream};
    use std::time::Instant;

    const ATTACH: &str =
        "POST /attach HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json";
    const CONTENT_TYPE: &str = "Content-Type: application/json";

    fn registry() -> Registry {
        Arc::new(Mutex::new(HashMap::new()))
    }

    fn serve(registry: Registry) -> SocketAddr {
        serve_with_table(registry, owner_table())
    }

    fn serve_with_table(registry: Registry, table: Arc<OwnerTable>) -> SocketAddr {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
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
                    &table,
                );
            }
        });
        addr
    }

    /// One request on a fresh connection. `head` is the request line and headers, without the
    /// Content-Length and Connection lines, which are added here.
    fn send(addr: SocketAddr, head: &str, body: &str) -> (u16, String) {
        let mut s = TcpStream::connect(addr).unwrap();
        let req = format!(
            "{head}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        s.write_all(req.as_bytes()).unwrap();
        let mut raw = String::new();
        s.read_to_string(&mut raw).unwrap();
        let status = raw.split_whitespace().nth(1).unwrap().parse().unwrap();
        let body = raw
            .split_once("\r\n\r\n")
            .map(|(_, b)| b.to_string())
            .unwrap_or_default();
        (status, body)
    }

    fn owner_body() -> Value {
        json!({
            "runtime": "wss://127.0.0.1:9", "session": "s1", "secret": "attach-secret",
            "profile": "owner",
        })
    }

    /// An owner grant already in the registry. No client is started for it.
    fn owner_grant(id: &str) -> GrantInfo {
        GrantInfo {
            id: id.into(),
            runtime: "wss://127.0.0.1:9".into(),
            session: "s1".into(),
            computer_id: Some("test-comp".into()),
            profile: "owner".into(),
            requested_profile: "owner".into(),
            warning: None,
            principal: "a@b".into(),
            state: "idle".into(),
            ended: None,
            expires_at_epoch_secs: now_epoch_secs() + 600,
            cancelled: Arc::new(AtomicBool::new(false)),
            reconnect_attempts: 0,
            last_connected_at: None,
            redial_in_secs: None,
            secret: "attach-secret".into(),
            capability_store: None,
        }
    }

    /// A listener that never blocks, so a test can ask whether anything dialed it.
    fn dial_probe() -> (TcpListener, u16) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let port = listener.local_addr().unwrap().port();
        (listener, port)
    }

    #[test]
    fn created_owner_row_is_dialled_listed_and_revocable_through_the_shared_table() {
        let (probe, port) = dial_probe();
        let registry = registry();
        let addr = serve(registry.clone());
        let table = owner_table();

        let body = json!({
            "runtime": format!("wss://127.0.0.1:{port}"), "session": "s-own",
            "secret": "fake-owner-passphrase", "ttl_secs": 600,
        });
        let now = now_epoch_secs();
        let (status, _, created) =
            crate::owner_socket::create_grant(&table, body.to_string().as_bytes(), now);
        assert_eq!(status, 201, "{created}");
        let id = created["id"].as_str().unwrap().to_string();
        start_owner_dial(
            &registry,
            &table,
            &Arc::new(crate::auth::SessionTokenStore::default()),
            &created,
            now,
        )
        .unwrap();

        // Dialled: the dial loop bound the row and connected to the runtime address.
        let deadline = Instant::now() + Duration::from_secs(10);
        while probe.accept().is_err() {
            assert!(Instant::now() < deadline, "the owner row was never dialled");
            thread::sleep(Duration::from_millis(20));
        }

        // Listed through GET /attach.
        let (status, text) = send(addr, "GET /attach HTTP/1.1\r\nHost: 127.0.0.1", "");
        assert_eq!(status, 200, "{text}");
        assert!(text.contains(&id) && text.contains("\"owner\""), "{text}");
        assert!(!text.contains("fake-owner-passphrase"), "{text}");

        // Revocable through DELETE /attach/{id}: the row leaves the table and the dial is cancelled.
        let cancelled = registry.lock().unwrap()[&id].cancelled.clone();
        let (status, text) = send(
            addr,
            &format!("DELETE /attach/{id} HTTP/1.1\r\nHost: 127.0.0.1"),
            "",
        );
        assert_eq!(status, 204, "{text}");
        assert!(table.lookup(&id, now_epoch_secs()).is_none());
        assert!(table
            .bind(&id, "fake-owner-passphrase", now_epoch_secs())
            .is_none());
        assert!(cancelled.load(Ordering::Acquire));
        assert!(!registry.lock().unwrap().contains_key(&id));
    }

    #[test]
    fn owner_attach_is_refused_before_any_mint_or_grant() {
        let (probe, port) = dial_probe();
        let registry = registry();
        let addr = serve(registry.clone());

        let mut body = owner_body();
        body["runtime"] = json!(format!("wss://127.0.0.1:{port}"));
        body["admin_credential"] = json!("fake-admin");
        body.as_object_mut().unwrap().remove("secret");
        let (status, text) = send(addr, ATTACH, &body.to_string());
        assert_eq!(status, 403, "{text}");
        let v: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(
            v["error"].as_str(),
            Some(owner_auth::OWNER_LOCAL_ONLY_MESSAGE)
        );
        thread::sleep(Duration::from_millis(300));
        assert!(
            probe.accept().is_err(),
            "a refused owner POST reached the runtime"
        );
        assert!(registry.lock().unwrap().is_empty());

        // The secret form is refused the same way.
        assert_eq!(send(addr, ATTACH, &owner_body().to_string()).0, 403);
        assert!(registry.lock().unwrap().is_empty());
    }

    #[test]
    fn owner_attach_cap_is_365_days_over_the_socket() {
        let registry = registry();
        let addr = serve(registry.clone());
        let table = Arc::new(OwnerTable::default());

        // Over /attach, owner requests are always refused with 403 regardless of ttl_secs.
        let mut body = owner_body();
        body["ttl_secs"] = json!(366u64 * 24 * 3600);
        assert_eq!(send(addr, ATTACH, &body.to_string()).0, 403);
        body["ttl_secs"] = json!(365u64 * 24 * 3600);
        assert_eq!(send(addr, ATTACH, &body.to_string()).0, 403);
        assert!(registry.lock().unwrap().is_empty());

        // Local memory-only owner creation via the Unix socket enforces the 365-day cap.
        let now = now_epoch_secs();
        let too_long = json!({
            "runtime": "wss://127.0.0.1:9", "session": "s-cap",
            "secret": "fake-owner-passphrase", "ttl_secs": 366u64 * 24 * 3600,
        });
        let (status, _, err_body) =
            crate::owner_socket::create_grant(&table, too_long.to_string().as_bytes(), now);
        assert_eq!(status, 400, "{err_body}");
        assert!(err_body.to_string().contains("31536000"), "{err_body}");

        let ok_long = json!({
            "runtime": "wss://127.0.0.1:9", "session": "s-cap",
            "secret": "fake-owner-passphrase", "ttl_secs": 365u64 * 24 * 3600,
        });
        let (status, _, ok_body) =
            crate::owner_socket::create_grant(&table, ok_long.to_string().as_bytes(), now);
        assert_eq!(status, 201, "{ok_body}");
    }

    #[test]
    fn owner_attach_on_a_ws_runtime_is_refused_too() {
        let registry = registry();
        let addr = serve(registry.clone());

        let mut body = owner_body();
        body["runtime"] = json!("ws://127.0.0.1:9");
        let (status, text) = send(addr, ATTACH, &body.to_string());
        assert_eq!(status, 403, "{text}");
        assert!(registry.lock().unwrap().is_empty());
    }

    #[test]
    fn owner_sweeper_removes_an_expired_row_and_keeps_a_live_one() {
        use crate::attach::owner_table::OwnerRow;
        let table = Arc::new(OwnerTable::default());
        let now = crate::attach::now_epoch_secs();
        for (id, expires) in [
            ("sweep-dead", now.saturating_sub(1)),
            ("sweep-live", now + 3600),
        ] {
            assert!(table.insert(OwnerRow {
                id: id.to_string(),
                session: "s1".to_string(),
                secret: "fake-sweep-secret-01".to_string(),
                expires_at_epoch_secs: expires,
                target: crate::attach::owner_auth::OwnerRuntimeTarget::Literal,
            }));
        }
        let dead_expiry = now.saturating_sub(1);
        // `lookup` at an instant before the expiry shows whether the row is still in the table.
        let present = |id: &str, at: u64| table.lookup(id, at).is_some();
        assert!(present("sweep-dead", dead_expiry.saturating_sub(1)));
        spawn_owner_sweeper(table.clone(), Duration::from_millis(20));
        let until = std::time::Instant::now() + Duration::from_secs(10);
        while present("sweep-dead", dead_expiry.saturating_sub(1))
            && std::time::Instant::now() < until
        {
            thread::sleep(Duration::from_millis(20));
        }
        assert!(
            !present("sweep-dead", dead_expiry.saturating_sub(1)),
            "the sweeper left the expired row"
        );
        assert!(present("sweep-live", now), "the sweeper removed a live row");
    }

    #[test]
    fn delete_revokes_through_the_table_handle_the_create_path_used() {
        // A table that is not the process-global one: DELETE must act on the handle it was given.
        let table = Arc::new(OwnerTable::default());
        let registry = registry();
        let addr = serve_with_table(registry.clone(), table.clone());
        let now = now_epoch_secs();
        let body = json!({
            "runtime": "wss://127.0.0.1:9", "session": "s-handle",
            "secret": "fake-owner-passphrase", "ttl_secs": 600,
        });
        let (status, _, created) =
            crate::owner_socket::create_grant(&table, body.to_string().as_bytes(), now);
        assert_eq!(status, 201, "{created}");
        let id = created["id"].as_str().unwrap().to_string();
        start_owner_dial(
            &registry,
            &table,
            &Arc::new(crate::auth::SessionTokenStore::default()),
            &created,
            now,
        )
        .unwrap();
        let cancelled = registry.lock().unwrap()[&id].cancelled.clone();
        assert!(
            owner_table().lookup(&id, now).is_none(),
            "global table was used by create"
        );

        let (status, text) = send(
            addr,
            &format!("DELETE /attach/{id} HTTP/1.1\r\nHost: 127.0.0.1"),
            "",
        );
        assert_eq!(status, 204, "{text}");
        assert!(
            table.lookup(&id, now_epoch_secs()).is_none(),
            "row survived DELETE"
        );
        assert!(table
            .bind(&id, "fake-owner-passphrase", now_epoch_secs())
            .is_none());
        assert!(cancelled.load(Ordering::Acquire));
    }

    #[test]
    fn start_owner_dial_fails_closed_on_a_poisoned_registry() {
        let table = Arc::new(OwnerTable::default());
        let registry = registry();
        let poisoner = registry.clone();
        let _ = thread::spawn(move || {
            let _guard = poisoner.lock().unwrap();
            panic!("poison the registry on purpose");
        })
        .join();
        assert!(registry.lock().is_err(), "registry was not poisoned");

        let now = now_epoch_secs();
        let body = json!({
            "runtime": "wss://127.0.0.1:9", "session": "s-poison",
            "secret": "fake-owner-passphrase", "ttl_secs": 600,
        });
        let (status, _, created) =
            crate::owner_socket::create_grant(&table, body.to_string().as_bytes(), now);
        assert_eq!(status, 201, "{created}");
        let id = created["id"].as_str().unwrap().to_string();

        let result = start_owner_dial(
            &registry,
            &table,
            &Arc::new(crate::auth::SessionTokenStore::default()),
            &created,
            now,
        );
        assert!(result.is_err(), "a poisoned registry must refuse the dial");
        assert!(table.lookup(&id, now).is_none(), "the row survived");
        assert!(table.bind(&id, "fake-owner-passphrase", now).is_none());
    }

    #[test]
    fn observe_attach_replacing_an_owner_grant_revokes_the_owner_row() {
        let registry = registry();
        let addr = serve(registry.clone());
        let table = owner_table();
        let now = now_epoch_secs();
        let body = json!({
            "runtime": "wss://127.0.0.1:9", "session": "s-repl",
            "secret": "fake-owner-passphrase", "ttl_secs": 600,
        });
        let (status, _, created) =
            crate::owner_socket::create_grant(&table, body.to_string().as_bytes(), now);
        assert_eq!(status, 201, "{created}");
        let id = created["id"].as_str().unwrap().to_string();
        start_owner_dial(
            &registry,
            &table,
            &Arc::new(crate::auth::SessionTokenStore::default()),
            &created,
            now,
        )
        .unwrap();
        let cancelled = registry.lock().unwrap()[&id].cancelled.clone();

        let observe = json!({"runtime": "wss://127.0.0.1:9", "session": "s-repl", "secret": "k", "profile": "observe", "legacy_slot": true});
        assert_eq!(send(addr, ATTACH, &observe.to_string()).0, 202);

        assert!(
            table.lookup(&id, now_epoch_secs()).is_none(),
            "owner row stranded"
        );
        assert!(table
            .bind(&id, "fake-owner-passphrase", now_epoch_secs())
            .is_none());
        assert!(cancelled.load(Ordering::Acquire));
        assert!(!registry.lock().unwrap().contains_key(&id));
    }

    #[test]
    fn observe_attach_is_not_checked_by_the_owner_rules() {
        let registry = registry();
        let addr = serve(registry.clone());

        let body = json!({"runtime": "ws://127.0.0.1:9", "session": "s1", "secret": "k", "profile": "observe", "legacy_slot": true});
        assert_eq!(send(addr, ATTACH, &body.to_string()).0, 202);
        let map = registry.lock().unwrap();
        assert_eq!(map.len(), 1);
        assert!(map.values().all(|g| g.profile == "observe"));
    }

    #[test]
    fn external_secret_attach_requires_computer_id_or_legacy_slot() {
        let registry = registry();
        let addr = serve(registry.clone());

        let ambiguous = json!({"runtime": "ws://127.0.0.1:9", "session": "s1", "secret": "k"});
        assert_eq!(send(addr, ATTACH, &ambiguous.to_string()).0, 400);

        let bad_cid = json!({"runtime": "ws://127.0.0.1:9", "session": "s1", "secret": "k", "computer_id": "bad__id"});
        assert_eq!(send(addr, ATTACH, &bad_cid.to_string()).0, 400);

        let both = json!({"runtime": "ws://127.0.0.1:9", "session": "s1", "secret": "k", "computer_id": "rpi-1", "legacy_slot": true});
        assert_eq!(send(addr, ATTACH, &both.to_string()).0, 400);

        let slotted = json!({"runtime": "ws://127.0.0.1:9", "session": "s1", "secret": "k", "computer_id": "rpi-1"});
        let (code, resp) = send(addr, ATTACH, &slotted.to_string());
        assert_eq!(code, 202, "{resp}");
        let v: Value = serde_json::from_str(&resp).unwrap();
        assert_eq!(v["computer_id"], "rpi-1");

        let legacy = json!({"runtime": "ws://127.0.0.1:9", "session": "s2", "secret": "k", "legacy_slot": true});
        let (code, resp) = send(addr, ATTACH, &legacy.to_string());
        assert_eq!(code, 202, "{resp}");
        let v: Value = serde_json::from_str(&resp).unwrap();
        assert!(v.get("computer_id").is_none(), "{v}");
    }

    #[test]
    fn resume_drops_owner_grants_and_keeps_observe_running() {
        let (probe, port) = dial_probe();
        let registry = registry();
        let deadline = now_epoch_secs() + 600;
        let persisted = |id: &str, profile: &str, runtime: String| store::Persisted {
            id: id.into(),
            runtime,
            session: "s1".into(),
            computer_id: None,
            profile: profile.into(),
            requested_profile: profile.into(),
            principal: "a@b".into(),
            expires_at_epoch_secs: deadline,
            secret: "k".into(),
        };
        resume_grants_from(
            &registry,
            vec![
                persisted("owner-1", "owner", format!("wss://127.0.0.1:{port}")),
                persisted("observe-1", "observe", "ws://127.0.0.1:9".into()),
            ],
        );
        {
            let map = registry.lock().unwrap();
            assert!(!map.contains_key("owner-1"), "an owner grant was resumed");
            assert_eq!(map["observe-1"].state, "idle");
        }
        thread::sleep(Duration::from_millis(400));
        assert!(probe.accept().is_err(), "an owner grant dialed");
    }

    #[test]
    fn mcp_refuses_a_foreign_host_and_any_origin_over_the_socket() {
        let addr = serve(registry());
        let init = r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#;

        let (status, body) = send(
            addr,
            &format!("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1:9095\r\n{CONTENT_TYPE}"),
            init,
        );
        assert_eq!(status, 200, "{body}");
        assert!(body.contains("protocolVersion"), "{body}");
        assert_eq!(
            send(
                addr,
                &format!("POST /mcp HTTP/1.1\r\nHost: localhost:9090\r\n{CONTENT_TYPE}"),
                init
            )
            .0,
            200
        );
        let refused = [
            format!("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1.evil.test\r\n{CONTENT_TYPE}"),
            format!("POST /mcp HTTP/1.1\r\n{CONTENT_TYPE}"),
            format!("POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: null\r\n{CONTENT_TYPE}"),
            format!("POST /mcp HTTP/1.1\r\nHost: localhost\r\nOrigin: https://example.test\r\n{CONTENT_TYPE}"),
        ];
        for head in refused {
            assert_eq!(send(addr, &head, init).0, 403, "{head}");
        }
    }

    /// The transport rule covers `/attach` too: a foreign Host or any Origin is refused before auth and before the
    /// handler. A good Host with no Origin still reaches the handler's own checks.
    #[test]
    fn attach_refuses_a_foreign_host_and_any_origin_before_the_handler() {
        let registry = registry();
        let addr = serve(registry.clone());
        let body = json!({"runtime": "ws://127.0.0.1:9", "session": "s1", "secret": "k", "profile": "observe", "legacy_slot": true}).to_string();
        let bad_host = format!("POST /attach HTTP/1.1\r\nHost: evil.test\r\n{CONTENT_TYPE}");
        let (status, text) = send(addr, &bad_host, &body);
        assert_eq!((status, text.as_str()), (403, "host not allowed\n"));
        let with_origin = format!(
            "POST /attach HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://example.test\r\n{CONTENT_TYPE}"
        );
        let (status, text) = send(addr, &with_origin, &body);
        assert_eq!((status, text.as_str()), (403, "origin not allowed\n"));
        assert!(
            registry.lock().unwrap().is_empty(),
            "a refused POST created a grant"
        );

        // Good Host, no Origin: the request reaches the handler and is accepted.
        assert_eq!(send(addr, ATTACH, &body).0, 202);
        assert_eq!(registry.lock().unwrap().len(), 1);
    }

    /// `GET /attach`, `GET` and `DELETE /attach/{id}`, and `POST /attach/{id}/authorize` are refused on a foreign
    /// Host or an Origin, and the grant is left as it was. The same requests with a good Host reach the handler.
    #[test]
    fn attach_get_and_delete_are_refused_on_a_foreign_host_or_origin() {
        let registry = registry();
        registry
            .lock()
            .unwrap()
            .insert("grant-guard".into(), owner_grant("grant-guard"));
        let addr = serve(registry.clone());
        let evil = "Host: evil.test";
        let origin = "Host: 127.0.0.1\r\nOrigin: null";

        for head in [
            format!("GET /attach HTTP/1.1\r\n{evil}"),
            format!("GET /attach/grant-guard HTTP/1.1\r\n{origin}"),
            format!("DELETE /attach/grant-guard HTTP/1.1\r\n{evil}"),
            format!("DELETE /attach/grant-guard HTTP/1.1\r\n{origin}"),
            format!("POST /attach/grant-guard/authorize HTTP/1.1\r\n{evil}\r\n{CONTENT_TYPE}"),
        ] {
            assert_eq!(send(addr, &head, "").0, 403, "{head}");
        }
        assert_eq!(registry.lock().unwrap()["grant-guard"].state, "idle");

        let (status, text) = send(addr, "GET /attach HTTP/1.1\r\nHost: 127.0.0.1", "");
        assert_eq!(status, 200, "{text}");
        assert!(text.contains("grant-guard"), "{text}");
        assert_eq!(
            send(
                addr,
                "GET /attach/grant-guard HTTP/1.1\r\nHost: 127.0.0.1",
                ""
            )
            .0,
            200
        );
        assert_eq!(
            send(
                addr,
                "DELETE /attach/grant-guard HTTP/1.1\r\nHost: 127.0.0.1",
                ""
            )
            .0,
            204
        );
        assert!(registry.lock().unwrap().is_empty());
        // The removed `/attach/{id}/authorize` route answers 404 to a good Host.
        assert_eq!(
            send(
                addr,
                "POST /attach/grant-guard/authorize HTTP/1.1\r\nHost: 127.0.0.1",
                "{}"
            )
            .0,
            404
        );
        // /healthz stays open to any Host, as before, with or without a query string.
        assert_eq!(
            send(addr, "GET /healthz HTTP/1.1\r\nHost: evil.test", "").0,
            200
        );
        assert_eq!(
            send(addr, "GET /healthz?x=1 HTTP/1.1\r\nHost: evil.test", "").0,
            200
        );
    }

    /// Two `Host` headers, the first foreign and the second good, are refused before auth and the handler. The
    /// request is dropped without a reply, so no grant is created.
    #[test]
    fn a_request_with_two_host_headers_creates_no_grant() {
        let registry = registry();
        let addr = serve(registry.clone());
        let body = owner_body().to_string();
        let head = format!(
            "POST /attach HTTP/1.1\r\nHost: evil.test\r\nHost: 127.0.0.1\r\n{CONTENT_TYPE}"
        );
        let req = format!(
            "{head}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        let mut s = TcpStream::connect(addr).unwrap();
        s.write_all(req.as_bytes()).unwrap();
        let mut raw = String::new();
        let _ = s.read_to_string(&mut raw);
        assert!(!raw.starts_with("HTTP/1.1 2"), "{raw}");
        assert!(
            registry.lock().unwrap().is_empty(),
            "a duplicate-Host POST created a grant"
        );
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
        let table = owner_table();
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
                    &table,
                );
            }
        });
        addr
    }

    fn call(addr: std::net::SocketAddr, method: &str, body: &str) -> (u16, Value) {
        let mut s = TcpStream::connect(addr).unwrap();
        let req = format!(
            "{method} /attach HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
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
        json!({"runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x", "ttl_secs": ttl, "legacy_slot": true})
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
        assert_eq!(
            crate::lease_cap::ceiling("owner", crate::lease_cap::MAX_SECS),
            crate::lease_cap::OWNER_MAX_SECS
        );
        // Remote /attach refuses owner grants before lease evaluation.
        let (status, v) = call(addr, "POST", &owner(2_592_000));
        assert_eq!(status, 403, "{v}");
        assert_eq!(v["error"], owner_auth::OWNER_LOCAL_ONLY_MESSAGE);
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
        assert_eq!(status, 403, "{v}");
        let (status, v) = call(addr, "POST", &secret_body(crate::lease_cap::MAX_SECS + 1));
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["max_ttl_secs"], crate::lease_cap::MAX_SECS, "{v}");
        assert_eq!(v["max_ttl_profile"], "observe", "{v}");
    }

    fn observe_admin_body(port: u16, ttl: u64) -> String {
        json!({"runtime": format!("ws://127.0.0.1:{port}"), "session": "s",
               "admin_credential": "adm-cred-1", "ttl_secs": ttl, "profile": "observe", "legacy_slot": true})
        .to_string()
    }

    #[test]
    fn owner_admin_mint_stores_the_runtime_lease_or_twenty_four_hours() {
        let addr = daemon(crate::lease_cap::MAX_SECS);
        // Owner requests with admin_credential over POST /attach are refused with 403 before mint.
        let owner_req = json!({
            "runtime": "wss://127.0.0.1:9", "session": "s",
            "admin_credential": "adm-cred-1", "ttl_secs": 86_400, "profile": "owner"
        })
        .to_string();
        assert_eq!(call(addr, "POST", &owner_req).0, 403);

        // Runtime-returned expires_in_secs clamping applies to observe grants over POST /attach.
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
                2_699_995,
                2_700_000,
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
            let (status, v) = call(addr, "POST", &observe_admin_body(port, 2_700_000));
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
        // Non-local owner ceiling follows the daemon ceiling up to 30d, and remote POST /attach refuses owner.
        assert_eq!(crate::lease_cap::ceiling("owner", 604_800), 604_800);
        assert_eq!(crate::lease_cap::ceiling("owner", 86_400), 86_400);
        let addr = daemon(604_800);
        assert_eq!(call(addr, "POST", &owner_body(604_800)).0, 403);
        let (status, v) = call(addr, "POST", &secret_body(604_801));
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["max_ttl_secs"], 604_800);
        assert_eq!(call(addr, "POST", &secret_body(604_800)).0, 202);
        let addr = daemon(86_400);
        assert_eq!(call(addr, "POST", &owner_body(86_400)).0, 403);
        let (status, v) = call(addr, "POST", &secret_body(86_401));
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["max_ttl_secs"], 86_400);
        assert_eq!(v["max_ttl_profile"], "observe");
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
            assert_eq!(
                crate::lease_cap::ceiling(profile, daemon_secs),
                effective,
                "{label}"
            );
            let body = json!({"runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x",
                              "ttl_secs": requested, "profile": profile, "legacy_slot": true})
            .to_string();
            let (got, v) = call(daemon(daemon_secs), "POST", &body);
            if profile == "owner" {
                assert_eq!(got, 403, "{label}: {v}");
            } else {
                assert_eq!(got, status, "{label}: {v}");
                if status == 400 {
                    assert_eq!(v["max_ttl_secs"], effective, "{label}");
                    assert_eq!(v["max_ttl_profile"], profile, "{label}");
                }
            }
        }
    }

    /// A grant over the 24 h default writes one `lease_over_default` record from `handle_attach`, carrying the
    /// profile, its ceiling and the stored deadline. A 24 h grant writes none.
    #[test]
    fn a_grant_over_the_default_is_audited_from_the_attach_handler() {
        let addr = daemon(crate::lease_cap::MAX_SECS);
        let grant = |session: &str, ttl: u64| {
            json!({"runtime": "ws://127.0.0.1:9", "session": session, "secret": "x", "ttl_secs": ttl, "profile": "observe", "legacy_slot": true})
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
        assert_eq!(long[0]["profile"], "observe");
        assert_eq!(long[0]["cap_secs"], crate::lease_cap::MAX_SECS);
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
               "admin_credential": "adm-cred-1", "ttl_secs": ttl, "legacy_slot": true})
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
    fn an_old_runtime_400_without_the_field_returns_502_mint_failed() {
        let addr = daemon(604_800);
        let port = runtime("400 Bad Request", r#"{"error":"nope"}"#.to_string());
        let (status, v) = call(addr, "POST", &admin_body(port, 604_800));
        assert_eq!(status, 502);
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

    #[test]
    fn upstream_mint_failures_return_502_across_statuses_and_malformed_201() {
        let addr = daemon(604_800);
        for (rt_status, rt_body, expected_substr) in [
            ("401 Unauthorized", r#"{"error":"bad"}"#, "mint HTTP 401:"),
            (
                "429 Too Many Requests",
                r#"{"error":"slow"}"#,
                "mint HTTP 429:",
            ),
            ("201 Created", "{}", "mint failed:"),
            ("201 Created", "not-json", "mint failed:"),
            (
                "200 OK",
                r#"{"secret":"s1","expires_in_secs":60}"#,
                "expected 201",
            ),
        ] {
            let port = runtime(rt_status, rt_body.to_string());
            let (status, v) = call(addr, "POST", &admin_body(port, 60));
            assert_eq!(status, 502, "{rt_status} {rt_body}: {v}");
            let err = v["error"].as_str().unwrap_or("");
            assert!(
                err.starts_with("mint failed:") && err.contains(expected_substr),
                "{rt_status} {rt_body}: {v}"
            );
        }

        // Unreachable runtime (transport failure) also returns 502.
        let closed = TcpListener::bind("127.0.0.1:0").unwrap();
        let closed_port = closed.local_addr().unwrap().port();
        drop(closed);
        let (status, v) = call(addr, "POST", &admin_body(closed_port, 60));
        assert_eq!(status, 502, "unreachable: {v}");
        assert!(
            v["error"]
                .as_str()
                .unwrap_or("")
                .starts_with("mint failed:"),
            "unreachable: {v}"
        );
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
            audit_limiter: Arc::new(direct_bind::PreAuthAuditLimiter::new()),
            audit_max_bytes: direct_bind::DIRECT_AUDIT_MAX_BYTES,
            allowed_hosts: None,
        })
    }

    fn serve_one(
        stream: impl Read + Write + super::ResponseDeadline + Send + 'static,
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
                &owner_table(),
            );
        })
    }

    #[test]
    fn direct_bind_guard_rejects_origin_and_loopback_host_and_allows_tailnet_port() {
        let make = |host: Option<&str>, origin: Option<&str>| HttpRequest {
            method: "GET".into(),
            path: "/attach".into(),
            body: String::new(),
            body_bytes: Vec::new(),
            authorization: None,
            ts_login: None,
            forwarded_for: None,
            peer_is_loopback: false,
            content_type: None,
            mcp_session_id: None,
            host: host.map(str::to_string),
            origin: origin.map(str::to_string),
        };
        let allowed = vec!["node.tail.ts.net".to_string(), "100.64.0.1".to_string()];
        let default_port = crate::direct_bind::DEFAULT_PORT;
        assert_eq!(default_port, 8444);
        assert_eq!(
            direct_request_rejection(
                &make(Some("node.tail.ts.net:8444"), None),
                Some(&allowed),
                default_port
            ),
            None
        );
        assert_eq!(
            direct_request_rejection(
                &make(Some("node.tail.ts.net"), None),
                Some(&allowed),
                default_port
            ),
            None
        );
        assert_eq!(
            direct_request_rejection(
                &make(Some("100.64.0.1:8444"), None),
                Some(&allowed),
                default_port
            ),
            None
        );
        assert_eq!(
            direct_request_rejection(
                &make(Some("127.0.0.1:8444"), None),
                Some(&allowed),
                default_port
            ),
            Some("host not allowed\n")
        );
        assert_eq!(
            direct_request_rejection(
                &make(Some("node.tail.ts.net:8443"), None),
                Some(&allowed),
                default_port
            ),
            Some("host not allowed\n")
        );
        // Explicit custom-port fixture (non-default :8443) accepts :8443 and rejects :8444.
        assert_eq!(
            direct_request_rejection(
                &make(Some("node.tail.ts.net:8443"), None),
                Some(&allowed),
                8443
            ),
            None
        );
        assert_eq!(
            direct_request_rejection(
                &make(Some("node.tail.ts.net:8444"), None),
                Some(&allowed),
                8443
            ),
            Some("host not allowed\n")
        );
        assert_eq!(
            direct_request_rejection(&make(None, None), Some(&allowed), default_port),
            Some("missing Host\n")
        );
        assert_eq!(
            direct_request_rejection(
                &make(Some("node.tail.ts.net:8444"), Some("https://evil.test")),
                Some(&allowed),
                default_port,
            ),
            Some("origin not allowed\n")
        );
    }

    fn request(stream: &mut impl Write, auth: bool) {
        let auth = if auth {
            "Authorization: Bearer token\r\n"
        } else {
            ""
        };
        write!(
            stream,
            "POST /auth/token HTTP/1.1\r\nHost: x\r\n{auth}Content-Length: 0\r\nConnection: close\r\n\r\n"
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
                    &owner_table(),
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

    #[test]
    fn unauthenticated_direct_flood_spawns_no_whois_and_bounds_audit() {
        use std::fs;
        use std::sync::atomic::{AtomicUsize, Ordering};

        let dir = std::env::temp_dir().join(format!("direct-flood-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let audit_path = dir.join("direct-whois.jsonl");
        let calls = Arc::new(AtomicUsize::new(0));
        let cli: Arc<CliFn> = {
            let calls = Arc::clone(&calls);
            Arc::new(move |_: &[&str], _: Duration| {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(WHOIS.to_string())
            })
        };
        let whois = Arc::new(WhoIs::new(cli));
        let limiter = Arc::new(direct_bind::PreAuthAuditLimiter::with_limits(
            5,
            Duration::from_secs(60),
        ));
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let cfg = direct_bind::Config {
            port: direct_bind::DEFAULT_PORT,
            mode: WhoIsMode::Enforce,
            require_users: vec!["user@example.com".to_string()],
            require_tags: vec![],
        };

        let server = {
            let audit_path = audit_path.clone();
            let whois = Arc::clone(&whois);
            let limiter = Arc::clone(&limiter);
            thread::spawn(move || {
                for _ in 0..50 {
                    let (s, _) = listener.accept().unwrap();
                    let ctx = Arc::new(DirectCtx {
                        peer: addr,
                        cfg: cfg.clone(),
                        whois: Arc::clone(&whois),
                        audit_path: Some(audit_path.clone()),
                        audit_limiter: Arc::clone(&limiter),
                        audit_max_bytes: direct_bind::DIRECT_AUDIT_MAX_BYTES,
                        allowed_hosts: None,
                    });
                    serve_one(s, ctx).join().unwrap();
                }
            })
        };

        for i in 0..50 {
            let mut client = TcpStream::connect(addr).unwrap();
            let req_text = if i % 2 == 0 {
                "POST /mcp HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer wrong-token\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
            } else {
                "GET /probe HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
            };
            client.write_all(req_text.as_bytes()).unwrap();
            let mut raw = String::new();
            client.read_to_string(&mut raw).unwrap();
            if i % 2 == 0 {
                assert!(raw.starts_with("HTTP/1.1 401 Unauthorized"), "{raw}");
            } else {
                assert!(raw.starts_with("HTTP/1.1 404 Not Found"), "{raw}");
            }
        }
        server.join().unwrap();

        assert_eq!(calls.load(Ordering::SeqCst), 0);
        let text = fs::read_to_string(&audit_path).unwrap();
        let lines: Vec<serde_json::Value> = text
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();
        assert_eq!(lines.len(), 5);
        for rec in &lines {
            assert_eq!(rec["event"], "direct_bind_whois");
            assert_eq!(rec["served"], "deny");
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn authenticated_direct_requests_bound_audit_file_growth() {
        use std::fs;
        use std::sync::atomic::{AtomicUsize, Ordering};

        let dir = std::env::temp_dir().join(format!("direct-auth-rot-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let audit_path = dir.join("direct-whois.jsonl");
        let calls = Arc::new(AtomicUsize::new(0));
        let cli: Arc<CliFn> = {
            let calls = Arc::clone(&calls);
            Arc::new(move |_: &[&str], _: Duration| {
                calls.fetch_add(1, Ordering::SeqCst);
                Ok(WHOIS.to_string())
            })
        };
        let whois = Arc::new(WhoIs::new(cli));
        let limiter = Arc::new(direct_bind::PreAuthAuditLimiter::new());
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let cfg = direct_bind::Config {
            port: direct_bind::DEFAULT_PORT,
            mode: WhoIsMode::Enforce,
            require_users: vec!["user@example.com".to_string()],
            require_tags: vec![],
        };
        let max_bytes = 512u64;

        let server = {
            let audit_path = audit_path.clone();
            let whois = Arc::clone(&whois);
            let limiter = Arc::clone(&limiter);
            thread::spawn(move || {
                for _ in 0..20 {
                    let (s, _) = listener.accept().unwrap();
                    let ctx = Arc::new(DirectCtx {
                        peer: addr,
                        cfg: cfg.clone(),
                        whois: Arc::clone(&whois),
                        audit_path: Some(audit_path.clone()),
                        audit_limiter: Arc::clone(&limiter),
                        audit_max_bytes: max_bytes,
                        allowed_hosts: None,
                    });
                    serve_one(s, ctx).join().unwrap();
                }
            })
        };

        for _ in 0..20 {
            let mut client = TcpStream::connect(addr).unwrap();
            request(&mut client, true);
            let mut raw = String::new();
            client.read_to_string(&mut raw).unwrap();
            assert!(raw.starts_with("HTTP/1.1 200 OK"), "{raw}");
        }
        server.join().unwrap();

        assert_eq!(calls.load(Ordering::SeqCst), 1);
        let bak_path = PathBuf::from(format!("{}.1", audit_path.display()));
        assert!(fs::metadata(&audit_path).unwrap().len() <= max_bytes + 512);
        assert!(fs::metadata(&bak_path).unwrap().len() <= max_bytes + 512);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn direct_audit_records_across_all_three_paths_match_expected_fields() {
        use std::fs;
        let dir = std::env::temp_dir().join(format!(
            "oab-audit-3paths-{}-{}",
            std::process::id(),
            now_epoch_secs()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let audit_path = dir.join("direct-whois.jsonl");

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let base_ctx = direct_ctx(WhoIsMode::Audit, addr);
        // Tight PreAuth budget (2) so steps 2 & 3 saturate the pre-auth limiter while
        // steps 4 & 5 (Unbounded) still write their audit records (#325).
        let tight_limiter = Arc::new(direct_bind::PreAuthAuditLimiter::with_limits(
            2,
            Duration::from_secs(60),
        ));

        // 0) Unknown path (404, PreAuth, CachedOnly): recorded (budget 1/2), node=null
        // 1) Auth deny (401, PreAuth, CachedOnly): recorded (budget 2/2), node=null
        // 2) Unknown path (404, PreAuth): dropped (budget exhausted)
        // 3) Auth deny (401, PreAuth): dropped (budget exhausted)
        // 4) Known path allow (200 in Audit mode, Unbounded, FreshLookup): recorded with identity
        // 5) Known path enforce-deny (403 in Enforce mode with mismatched user, Unbounded, FreshLookup): recorded with identity
        let server = {
            let audit_path = audit_path.clone();
            thread::spawn(move || {
                for step in 0..6 {
                    let (s, _) = listener.accept().unwrap();
                    let mut cfg = base_ctx.cfg.clone();
                    if step == 5 {
                        cfg.mode = WhoIsMode::Enforce;
                        cfg.require_users = vec!["other@example.com".into()];
                    }
                    let ctx = Arc::new(DirectCtx {
                        peer: base_ctx.peer,
                        cfg,
                        whois: Arc::clone(&base_ctx.whois),
                        audit_path: Some(audit_path.clone()),
                        audit_limiter: Arc::clone(&tight_limiter),
                        audit_max_bytes: base_ctx.audit_max_bytes,
                        allowed_hosts: base_ctx.allowed_hosts.clone(),
                    });
                    serve_one(s, ctx).join().unwrap();
                }
            })
        };

        // Step 0 & Step 2: unknown path 404
        for _ in 0..2 {
            // Interleave 404 and 401 so both paths are tested before and after budget exhaustion.
            let mut c = TcpStream::connect(addr).unwrap();
            write!(
                c,
                "GET /nope HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
            )
            .unwrap();
            let mut raw = String::new();
            c.read_to_string(&mut raw).unwrap();
            assert!(raw.starts_with("HTTP/1.1 404"), "{raw}");

            let mut c = TcpStream::connect(addr).unwrap();
            request(&mut c, false);
            let mut raw = String::new();
            c.read_to_string(&mut raw).unwrap();
            assert!(raw.starts_with("HTTP/1.1 401"), "{raw}");
        }
        // Step 4: valid auth 200 (Audit, Unbounded) — succeeds & writes despite saturated PreAuth limiter
        {
            let mut c = TcpStream::connect(addr).unwrap();
            request(&mut c, true);
            let mut raw = String::new();
            c.read_to_string(&mut raw).unwrap();
            assert!(raw.starts_with("HTTP/1.1 200"), "{raw}");
        }
        // Step 5: valid bearer auth, Enforce WhoIs mismatch -> 403 (Unbounded)
        {
            let mut c = TcpStream::connect(addr).unwrap();
            request(&mut c, true);
            let mut raw = String::new();
            c.read_to_string(&mut raw).unwrap();
            assert!(raw.starts_with("HTTP/1.1 403"), "{raw}");
        }
        server.join().unwrap();

        let text = fs::read_to_string(&audit_path).unwrap();
        let recs: Vec<Value> = text
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();
        // Pre-auth hits 2 & 3 were dropped by the budget of 2; both Unbounded hits were kept.
        assert_eq!(recs.len(), 4, "{text}");
        // CachedOnly on cold cache leaves node/node_id/user explicitly null and tags empty.
        assert_eq!(
            (
                recs[0]["auth"].as_str(),
                recs[0]["decision"].as_str(),
                recs[0]["served"].as_str(),
                recs[0].get("node") == Some(&Value::Null),
                recs[0].get("node_id") == Some(&Value::Null),
                recs[0].get("user") == Some(&Value::Null),
                recs[0]["tags"].as_array().map(|a| a.is_empty()),
                recs[0]["would"].as_str(),
                recs[0]["reason"].as_str(),
            ),
            (
                Some("not-found"),
                Some("deny"),
                Some("deny"),
                true,
                true,
                true,
                Some(true),
                Some("deny"),
                Some("no-whois"),
            )
        );
        assert_eq!(
            (
                recs[1]["auth"].as_str(),
                recs[1]["decision"].as_str(),
                recs[1]["served"].as_str(),
                recs[1].get("node") == Some(&Value::Null),
                recs[1].get("node_id") == Some(&Value::Null),
                recs[1].get("user") == Some(&Value::Null),
                recs[1]["tags"].as_array().map(|a| a.is_empty()),
                recs[1]["would"].as_str(),
                recs[1]["reason"].as_str(),
            ),
            (
                Some("deny"),
                Some("deny"),
                Some("deny"),
                true,
                true,
                true,
                Some(true),
                Some("deny"),
                Some("no-whois"),
            )
        );
        // FreshLookup on the allow path resolves real identity fields.
        assert_eq!(
            (
                recs[2]["auth"].as_str(),
                recs[2]["decision"].as_str(),
                recs[2]["served"].as_str(),
                recs[2]["node"].as_str(),
                recs[2]["node_id"].as_str(),
                recs[2]["user"].as_str(),
                recs[2]["tags"].as_array().map(|a| a.is_empty()),
                recs[2]["would"].as_str(),
                recs[2]["reason"].as_str(),
            ),
            (
                Some("allow"),
                Some("allow"),
                Some("allow"),
                Some("node"),
                Some("n1"),
                Some("user@example.com"),
                Some(true),
                Some("allow"),
                Some("user-matched"),
            )
        );
        assert_eq!(
            (
                recs[3]["auth"].as_str(),
                recs[3]["decision"].as_str(),
                recs[3]["served"].as_str(),
                recs[3]["node"].as_str(),
                recs[3]["node_id"].as_str(),
                recs[3]["user"].as_str(),
                recs[3]["would"].as_str(),
                recs[3]["reason"].as_str(),
            ),
            (
                Some("allow"),
                Some("deny"),
                Some("deny"),
                Some("node"),
                Some("n1"),
                Some("user@example.com"),
                Some("deny"),
                Some("login-not-in-allow-list"),
            )
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn direct_tag_allow_list_http_returns_200_and_403() {
        let make_ctx = |addr: std::net::SocketAddr,
                        whois_json: &'static str,
                        require_tags: Vec<direct_bind::TagRule>| {
            let cli: Arc<direct_bind::CliFn> = Arc::new(move |args: &[&str], _: Duration| {
                assert_eq!(args[0], "whois");
                Ok(whois_json.to_string())
            });
            Arc::new(DirectCtx {
                peer: addr,
                cfg: direct_bind::Config {
                    port: direct_bind::DEFAULT_PORT,
                    mode: WhoIsMode::Enforce,
                    require_users: vec!["alice@example.com".to_string()],
                    require_tags,
                },
                whois: Arc::new(WhoIs::new(cli)),
                audit_path: None,
                audit_limiter: Arc::new(direct_bind::PreAuthAuditLimiter::new()),
                audit_max_bytes: direct_bind::DIRECT_AUDIT_MAX_BYTES,
                allowed_hosts: None,
            })
        };

        let send_mint = |whois_json: &'static str, require_tags: Vec<direct_bind::TagRule>| {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let peer_addr = listener.local_addr().unwrap();
            let ctx = make_ctx(peer_addr, whois_json, require_tags);
            let handle = thread::spawn(move || {
                let (s, _) = listener.accept().unwrap();
                serve_one(s, ctx).join().unwrap();
            });
            let mut client = TcpStream::connect(peer_addr).unwrap();
            client
                .write_all(
                    b"POST /auth/token HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer token\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}",
                )
                .unwrap();
            let mut raw = String::new();
            client.read_to_string(&mut raw).unwrap();
            handle.join().unwrap();
            raw
        };

        let bound_rule = vec![direct_bind::TagRule::parse("tag:computer@nExampleNode123").unwrap()];
        let allowed_raw = send_mint(
            r#"{"Node":{"Name":"workstation.example.ts.net.","StableID":"nExampleNode123","Tags":["tag:computer"]},"UserProfile":{"LoginName":"tagged-devices"}}"#,
            bound_rule.clone(),
        );
        assert!(allowed_raw.starts_with("HTTP/1.1 200 OK"), "{allowed_raw}");

        let denied_raw = send_mint(
            r#"{"Node":{"Name":"other-box.example.ts.net.","StableID":"nOtherNode456","Tags":["tag:computer"]},"UserProfile":{"LoginName":"tagged-devices"}}"#,
            bound_rule,
        );
        assert!(
            denied_raw.starts_with("HTTP/1.1 403 Forbidden"),
            "{denied_raw}"
        );
    }

    #[test]
    fn direct_conn_gate_caps_concurrent_connections_and_releases_on_drop() {
        let gate = DirectConnGate::new(DIRECT_MAX_CONCURRENT_CONNS);
        assert_eq!(gate.active_count(), 0);
        let mut permits = Vec::with_capacity(DIRECT_MAX_CONCURRENT_CONNS);
        for i in 0..DIRECT_MAX_CONCURRENT_CONNS {
            permits.push(gate.try_acquire().unwrap_or_else(|| panic!("slot {i}")));
        }
        assert_eq!(gate.active_count(), DIRECT_MAX_CONCURRENT_CONNS);
        assert!(
            gate.try_acquire().is_none(),
            "65th connection must be capped"
        );
        let first = permits.pop().unwrap();
        drop(first);
        assert_eq!(gate.active_count(), DIRECT_MAX_CONCURRENT_CONNS - 1);
        let replacement = gate.try_acquire().expect("slot freed after drop");
        assert_eq!(gate.active_count(), DIRECT_MAX_CONCURRENT_CONNS);
        drop(replacement);
        drop(permits);
        assert_eq!(gate.active_count(), 0);

        let small = DirectConnGate::new(2);
        let second = small.try_acquire().expect("slot 1");
        let third = small.try_acquire().expect("slot 2");
        assert!(small.try_acquire().is_none());
        drop(second);
        drop(third);
        assert_eq!(small.active_count(), 0);
    }

    #[test]
    fn direct_conn_gate_refuses_excess_concurrent_connections() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let gate = DirectConnGate::new(2);
        let gate_srv = Arc::clone(&gate);
        let handled = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let handled_srv = Arc::clone(&handled);
        let (tx_two, rx_two) = std::sync::mpsc::channel();
        let (tx_zero, rx_zero) = std::sync::mpsc::channel();

        let srv = thread::spawn(move || {
            let mut workers = Vec::new();
            for idx in 0..4 {
                let (tcp, _) = listener.accept().unwrap();
                let Some(permit) = gate_srv.try_acquire() else {
                    drop(tcp);
                    continue;
                };
                if idx == 1 {
                    let _ = tx_two.send(());
                }
                let handled = Arc::clone(&handled_srv);
                let tx_zero = tx_zero.clone();
                workers.push(thread::spawn(move || {
                    struct NotifyOnDrop(std::sync::mpsc::Sender<()>);
                    impl Drop for NotifyOnDrop {
                        fn drop(&mut self) {
                            let _ = self.0.send(());
                        }
                    }
                    let _notify = NotifyOnDrop(tx_zero);
                    let _permit = permit;
                    handled.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    let mut stream =
                        DeadlineStream::new(tcp, Duration::from_secs(5), Duration::from_secs(5));
                    let mut buf = [0u8; 16];
                    let _ = stream.read(&mut buf);
                    let _ = stream.write_all(b"ok");
                }));
            }
            for w in workers {
                w.join().unwrap();
            }
        });

        // Hold 2 connections open without closing them; wait deterministically for permit 2.
        let c1 = TcpStream::connect(addr).unwrap();
        let c2 = TcpStream::connect(addr).unwrap();
        rx_two.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(gate.active_count(), 2);

        // 3rd connection must be refused/closed immediately (Ok(0) EOF) without spawning a handler.
        let mut c3 = TcpStream::connect(addr).unwrap();
        c3.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let c3_start = std::time::Instant::now();
        let mut buf = [0u8; 8];
        let n = c3.read(&mut buf).unwrap();
        assert_eq!(n, 0, "excess connection should be closed immediately");
        assert!(c3_start.elapsed() < Duration::from_millis(500));

        // Release c1 and c2; wait deterministically until active_count drops to 0 before c4.
        drop(c1);
        drop(c2);
        rx_zero.recv_timeout(Duration::from_secs(2)).unwrap();
        rx_zero.recv_timeout(Duration::from_secs(2)).unwrap();
        assert_eq!(gate.active_count(), 0);

        let mut c4 = TcpStream::connect(addr).unwrap();
        c4.write_all(b"hi").unwrap();
        let mut out = Vec::new();
        c4.read_to_end(&mut out).unwrap();
        assert_eq!(out, b"ok");

        srv.join().unwrap();
        assert_eq!(handled.load(std::sync::atomic::Ordering::SeqCst), 3);
        assert_eq!(gate.active_count(), 0);
    }

    #[test]
    fn direct_deadline_stream_enforces_total_deadline_across_slow_reads() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let sender = thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            for _ in 0..20 {
                if s.write_all(b"x").is_err() {
                    break;
                }
                thread::sleep(Duration::from_millis(40));
            }
        });

        let tcp = TcpStream::connect(addr).unwrap();
        let mut ds =
            DeadlineStream::new(tcp, Duration::from_millis(150), Duration::from_millis(150));
        let start = std::time::Instant::now();
        let mut out = Vec::new();
        let err = ds.read_to_end(&mut out).unwrap_err();
        assert_eq!(err.kind(), std::io::ErrorKind::TimedOut);
        assert!(start.elapsed() < Duration::from_secs(2));
        sender.join().unwrap();
    }

    #[test]
    fn direct_deadline_stream_enforces_total_deadline_across_slow_writes() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let reader = thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let mut drain = [0u8; 4096];
            while let Ok(n) = s.read(&mut drain) {
                if n == 0 {
                    break;
                }
            }
        });

        let tcp = TcpStream::connect(addr).unwrap();
        let mut ds = DeadlineStream::new(tcp, Duration::from_secs(5), Duration::from_millis(150));
        ds.begin_response();
        let start = std::time::Instant::now();
        let mut succeeded = 0usize;
        let mut got_err = None;
        for _ in 0..20 {
            match ds.write_all(b"chunk").and_then(|()| ds.flush()) {
                Ok(()) => succeeded += 1,
                Err(e) => {
                    got_err = Some(e);
                    break;
                }
            }
            thread::sleep(Duration::from_millis(40));
        }
        assert!(
            succeeded >= 2,
            "expected multiple small writes to succeed before cumulative deadline, got {succeeded}"
        );
        let err = got_err.expect("expected cumulative write deadline TimedOut");
        assert_eq!(err.kind(), std::io::ErrorKind::TimedOut);
        assert!(start.elapsed() < Duration::from_secs(2));
        drop(ds);
        reader.join().unwrap();
    }

    #[test]
    fn direct_deadline_stream_allows_response_after_processing_overruns_read_deadline() {
        // 1) Fast request + handler overrunning read_deadline -> fast-reading client receives response.
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let client = thread::spawn(move || {
            let mut s = TcpStream::connect(addr).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            s.write_all(b"ping").unwrap();
            let mut resp = String::new();
            s.read_to_string(&mut resp).unwrap();
            resp
        });

        let (server_tcp, _) = listener.accept().unwrap();
        let mut ds = DeadlineStream::new(
            server_tcp,
            Duration::from_millis(80),
            Duration::from_millis(300),
        );
        let mut req_buf = [0u8; 4];
        ds.read_exact(&mut req_buf).unwrap();
        assert_eq!(&req_buf, b"ping");

        // Simulate synchronous tool execution exceeding the inbound read_deadline.
        thread::sleep(Duration::from_millis(120));
        write_raw(&mut ds, 200, "OK", "text/plain", b"done", &[]);
        drop(ds);

        let resp = client.join().unwrap();
        assert!(resp.starts_with("HTTP/1.1 200 OK\r\n"));
        assert!(resp.ends_with("\r\n\r\ndone"));

        // 2) Same overrun, but non-reading client still times out inside the response write budget.
        let listener2 = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr2 = listener2.local_addr().unwrap();
        let (tx_done, rx_done) = std::sync::mpsc::channel();
        let slow_client = thread::spawn(move || {
            let mut s = TcpStream::connect(addr2).unwrap();
            s.write_all(b"ping").unwrap();
            let _ = rx_done.recv_timeout(Duration::from_secs(5));
        });

        let (server_tcp2, _) = listener2.accept().unwrap();
        let mut ds2 = DeadlineStream::new(
            server_tcp2,
            Duration::from_millis(80),
            Duration::from_millis(120),
        );
        let mut req_buf2 = [0u8; 4];
        ds2.read_exact(&mut req_buf2).unwrap();
        thread::sleep(Duration::from_millis(120));
        ds2.begin_response();

        let write_start = std::time::Instant::now();
        let chunk = vec![b'x'; 256 * 1024];
        let mut got_err = None;
        for _ in 0..1024 {
            if let Err(e) = ds2.write_all(&chunk) {
                got_err = Some(e);
                break;
            }
        }
        let err = got_err.expect("expected non-reading client write to hit write_budget TimedOut");
        assert_eq!(err.kind(), std::io::ErrorKind::TimedOut);
        assert!(write_start.elapsed() < Duration::from_secs(2));
        drop(ds2);
        let _ = tx_done.send(());
        slow_client.join().unwrap();
    }
}

#[cfg(test)]
mod direct_only_bind_tests {
    use super::is_transient_bind_error;
    use std::io::{Error, ErrorKind};

    #[test]
    fn addr_not_available_is_transient_while_addr_in_use_and_permission_denied_are_fatal() {
        assert!(is_transient_bind_error(&Error::from(
            ErrorKind::AddrNotAvailable
        )));
        assert!(!is_transient_bind_error(&Error::from(ErrorKind::AddrInUse)));
        assert!(!is_transient_bind_error(&Error::from(
            ErrorKind::PermissionDenied
        )));
    }
}

#[cfg(test)]
mod owner_pairing_http_tests {
    use super::*;
    use crate::attach::owner_auth::{
        OwnerRuntimeTarget, PairingCodeTable, OWNER_LOCAL_ONLY_MESSAGE,
        PAIRING_CODE_INVALID_MESSAGE, PAIRING_DIRECT_REQUIRED_MESSAGE,
        PAIRING_SESSION_MISMATCH_MESSAGE, RUNTIME_REFUSED,
    };
    use crate::attach::owner_table::OwnerTable;
    use crate::direct_bind::{self, CliFn, PreAuthAuditLimiter, WhoIs, WhoIsMode};
    use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpListener, TcpStream};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Barrier};

    fn fake_tailscale_status() -> Option<String> {
        Some(
            r#"{
                "Self": {"DNSName": "local.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.1"]},
                "Peer": {
                    "k1": {"DNSName": "peer.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.2"]}
                }
            }"#
            .to_string(),
        )
    }

    fn whois_verified_ctx() -> Arc<DirectCtx> {
        let cli: Arc<CliFn> = Arc::new(|args, _| {
            if args.first() == Some(&"whois") {
                Ok(r#"{
                        "Node": {"Name": "caller.tail1234.ts.net.", "StableID": "node-1"},
                        "UserProfile": {"LoginName": "alice@example.com"}
                    }"#
                .to_string())
            } else {
                Err("unused".into())
            }
        });
        Arc::new(DirectCtx {
            peer: SocketAddr::new(IpAddr::V4(Ipv4Addr::new(100, 64, 0, 50)), 41234),
            cfg: direct_bind::Config {
                port: direct_bind::DEFAULT_PORT,
                mode: WhoIsMode::Audit,
                require_users: Vec::new(),
                require_tags: Vec::new(),
            },
            whois: Arc::new(WhoIs::new(cli)),
            audit_path: None,
            audit_limiter: Arc::new(PreAuthAuditLimiter::new()),
            audit_max_bytes: direct_bind::DIRECT_AUDIT_MAX_BYTES,
            allowed_hosts: Some(vec!["100.64.0.1".to_string()]),
        })
    }

    fn whois_unverified_ctx() -> Arc<DirectCtx> {
        let cli: Arc<CliFn> = Arc::new(|_, _| Err("no whois".into()));
        Arc::new(DirectCtx {
            peer: SocketAddr::new(IpAddr::V4(Ipv4Addr::new(100, 64, 0, 99)), 41234),
            cfg: direct_bind::Config {
                port: direct_bind::DEFAULT_PORT,
                mode: WhoIsMode::Audit,
                require_users: Vec::new(),
                require_tags: Vec::new(),
            },
            whois: Arc::new(WhoIs::new(cli)),
            audit_path: None,
            audit_limiter: Arc::new(PreAuthAuditLimiter::new()),
            audit_max_bytes: direct_bind::DIRECT_AUDIT_MAX_BYTES,
            allowed_hosts: Some(vec!["100.64.0.1".to_string()]),
        })
    }

    fn send_attach<F>(
        body: Value,
        direct: Option<Arc<DirectCtx>>,
        registry: &Registry,
        table: &Arc<OwnerTable>,
        pairing: &Arc<PairingCodeTable>,
        bearer: Option<&str>,
        status_json: F,
    ) -> (u16, Value)
    where
        F: Fn() -> Option<String>,
    {
        let policy =
            Arc::new(AuthPolicy::new(Some("tok-1".to_string()), Vec::new(), false).unwrap());
        let effective_bearer = bearer.map(|t| {
            if t == "tok-1" {
                policy
                    .session_store
                    .mint_session("alice@example.com", None)
                    .unwrap()
                    .token
            } else {
                t.to_string()
            }
        });
        let raw_body = body.to_string();
        let auth_hdr = effective_bearer
            .as_deref()
            .map(|t| format!("Authorization: Bearer {t}\r\n"))
            .unwrap_or_default();
        let raw_req = format!(
            "POST /attach HTTP/1.1\r\nHost: {}\r\nContent-Type: application/json\r\n{auth_hdr}Content-Length: {}\r\n\r\n{raw_body}",
            if direct.is_some() { "100.64.0.1:8444" } else { "127.0.0.1" },
            raw_body.len()
        );
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let mut client = TcpStream::connect(addr).unwrap();
        let (server, _) = listener.accept().unwrap();
        client.write_all(raw_req.as_bytes()).unwrap();
        client.shutdown(std::net::Shutdown::Write).unwrap();

        let sessions = McpSessions::default();
        let lease = crate::lease_cap::Config::from_env_with(|_| None).unwrap();
        handle_conn_with_pairing(
            server,
            registry.clone(),
            policy,
            &sessions,
            direct.is_none(),
            direct,
            lease,
            table,
            pairing,
            status_json,
        )
        .unwrap();

        let mut resp = String::new();
        client.read_to_string(&mut resp).unwrap();
        let status: u16 = resp
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        let (_, json_part) = resp.split_once("\r\n\r\n").unwrap();
        (status, serde_json::from_str(json_part).unwrap())
    }

    #[test]
    fn owner_attach_without_pairing_code_is_still_refused_over_direct_whois_peer() {
        let registry: Registry = Default::default();
        let table = Arc::new(OwnerTable::default());
        let pairing = Arc::new(PairingCodeTable::default());
        let (status, v) = send_attach(
            json!({
                "runtime": "wss://peer.tail1234.ts.net",
                "session": "b5-agy",
                "profile": "owner",
                "secret": "sec-1",
                "legacy_slot": true
            }),
            Some(whois_verified_ctx()),
            &registry,
            &table,
            &pairing,
            Some("tok-1"),
            fake_tailscale_status,
        );
        assert_eq!(status, 403, "{v}");
        assert_eq!(v["error"], OWNER_LOCAL_ONLY_MESSAGE);
        assert!(registry.lock().unwrap().is_empty());
        assert!(table.sweep(u64::MAX).is_empty());
    }

    #[test]
    fn pairing_code_requires_direct_whois_verified_peer_and_does_not_consume_on_refusal() {
        let registry: Registry = Default::default();
        let table = Arc::new(OwnerTable::default());
        let pairing = Arc::new(PairingCodeTable::default());
        let now = now_epoch_secs();
        let created = pairing.create(3600, Some("b5-agy"), 600, now).unwrap();

        let req_body = json!({
            "pairing_code": created.code,
            "runtime": "wss://peer.tail1234.ts.net",
            "session": "b5-agy",
            "secret": "sec-1",
            "legacy_slot": true
        });

        // 1. Non-direct connection is refused without consuming the code.
        let (status, v) = send_attach(
            req_body.clone(),
            None,
            &registry,
            &table,
            &pairing,
            None,
            fake_tailscale_status,
        );
        assert_eq!(status, 403, "{v}");
        assert_eq!(v["error"], PAIRING_DIRECT_REQUIRED_MESSAGE);
        assert!(registry.lock().unwrap().is_empty());

        // 2. Direct connection without WhoIs verification is refused without consuming the code.
        let (status, v) = send_attach(
            req_body.clone(),
            Some(whois_unverified_ctx()),
            &registry,
            &table,
            &pairing,
            None,
            fake_tailscale_status,
        );
        assert_eq!(status, 403, "{v}");
        assert_eq!(v["error"], PAIRING_DIRECT_REQUIRED_MESSAGE);
        assert!(registry.lock().unwrap().is_empty());

        // 3. Verified direct tailnet peer redeems the code, creates owner grant, and pins IP.
        let (status, v) = send_attach(
            req_body.clone(),
            Some(whois_verified_ctx()),
            &registry,
            &table,
            &pairing,
            None,
            fake_tailscale_status,
        );
        assert_eq!(status, 202, "{v}");
        assert_eq!(v["profile"], "owner");
        assert_eq!(v["session"], "b5-agy");
        assert_eq!(v["principal"], "alice@example.com");
        let grant_id = v["id"].as_str().unwrap().to_string();
        let row = table.lookup(&grant_id, now + 1).unwrap();
        assert_eq!(
            row.target,
            OwnerRuntimeTarget::VerifiedTailnetPeer {
                pinned_ips: vec![IpAddr::V4(Ipv4Addr::new(100, 64, 0, 2))]
            }
        );

        // 4. Replay of the same pairing code is rejected.
        let (status, v) = send_attach(
            req_body,
            Some(whois_verified_ctx()),
            &registry,
            &table,
            &pairing,
            None,
            fake_tailscale_status,
        );
        assert_eq!(status, 403, "{v}");
        assert_eq!(v["error"], PAIRING_CODE_INVALID_MESSAGE);

        // Clean up background dialer.
        let removed = registry.lock().unwrap().remove(&grant_id);
        if let Some(g) = removed {
            crate::attach::owner_table::revoke_owner(&table, &grant_id, &g.cancelled);
        }
    }

    #[test]
    fn pairing_code_pre_grant_failures_and_session_mismatch_allow_retry() {
        let registry: Registry = Default::default();
        let table = Arc::new(OwnerTable::default());
        let pairing = Arc::new(PairingCodeTable::default());
        let now = now_epoch_secs();
        let created = pairing.create(3600, Some("b5-agy"), 600, now).unwrap();

        // Session mismatch -> 400, code stays valid.
        let (status, v) = send_attach(
            json!({
                "pairing_code": created.code,
                "runtime": "wss://peer.tail1234.ts.net",
                "session": "wrong-session",
                "secret": "sec-1",
                "legacy_slot": true
            }),
            Some(whois_verified_ctx()),
            &registry,
            &table,
            &pairing,
            None,
            fake_tailscale_status,
        );
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["error"], PAIRING_SESSION_MISMATCH_MESSAGE);
        assert!(registry.lock().unwrap().is_empty());

        // Unverified .ts.net runtime -> 400 RUNTIME_REFUSED, code stays valid.
        let (status, v) = send_attach(
            json!({
                "pairing_code": created.code,
                "runtime": "wss://evil.tail1234.ts.net",
                "session": "b5-agy",
                "secret": "sec-1",
                "legacy_slot": true
            }),
            Some(whois_verified_ctx()),
            &registry,
            &table,
            &pairing,
            None,
            fake_tailscale_status,
        );
        assert_eq!(status, 400, "{v}");
        assert_eq!(v["error"], RUNTIME_REFUSED);
        assert!(registry.lock().unwrap().is_empty());
        assert!(table.sweep(u64::MAX).is_empty());

        // Retry with matching session and verified runtime succeeds.
        let (status, v) = send_attach(
            json!({
                "pairing_code": created.code,
                "runtime": "wss://peer.tail1234.ts.net",
                "session": "b5-agy",
                "secret": "sec-1",
                "legacy_slot": true
            }),
            Some(whois_verified_ctx()),
            &registry,
            &table,
            &pairing,
            None,
            fake_tailscale_status,
        );
        assert_eq!(status, 202, "{v}");
        let grant_id = v["id"].as_str().unwrap().to_string();
        let removed = registry.lock().unwrap().remove(&grant_id);
        if let Some(g) = removed {
            crate::attach::owner_table::revoke_owner(&table, &grant_id, &g.cancelled);
        }
    }

    #[test]
    fn pairing_code_concurrent_redemption_allows_only_one_grant() {
        let registry: Registry = Default::default();
        let table = Arc::new(OwnerTable::default());
        let pairing = Arc::new(PairingCodeTable::default());
        let now = now_epoch_secs();
        let created = pairing.create(3600, Some("b5-agy"), 600, now).unwrap();

        let body = json!({
            "pairing_code": created.code,
            "runtime": "wss://peer.tail1234.ts.net",
            "session": "b5-agy",
            "secret": "sec-1",
            "legacy_slot": true
        });

        let entered = Arc::new(Barrier::new(2));
        let release = Arc::new(Barrier::new(2));
        let first_in_flight = Arc::new(AtomicBool::new(false));

        let reg1 = registry.clone();
        let tbl1 = table.clone();
        let pair1 = pairing.clone();
        let b1 = body.clone();
        let entered1 = entered.clone();
        let release1 = release.clone();
        let flag1 = first_in_flight.clone();

        let t1 = std::thread::spawn(move || {
            send_attach(
                b1,
                Some(whois_verified_ctx()),
                &reg1,
                &tbl1,
                &pair1,
                None,
                move || {
                    if !flag1.swap(true, Ordering::SeqCst) {
                        entered1.wait();
                        release1.wait();
                    }
                    fake_tailscale_status()
                },
            )
        });

        // Wait until thread 1 has acquired the in-flight RedeemGuard and is inside status_json.
        entered.wait();
        let (status2, v2) = send_attach(
            body,
            Some(whois_verified_ctx()),
            &registry,
            &table,
            &pairing,
            None,
            fake_tailscale_status,
        );
        release.wait();
        let (status1, v1) = t1.join().unwrap();

        assert_eq!(status1, 202, "{v1}");
        assert_eq!(status2, 403, "{v2}");
        assert_eq!(v2["error"], PAIRING_CODE_INVALID_MESSAGE);

        let grant_id = v1["id"].as_str().unwrap().to_string();
        let removed = registry.lock().unwrap().remove(&grant_id);
        if let Some(g) = removed {
            crate::attach::owner_table::revoke_owner(&table, &grant_id, &g.cancelled);
        }
    }
}

#[cfg(test)]
mod short_lived_credentials_tests {
    use super::*;
    use std::io::Cursor;
    use std::time::UNIX_EPOCH;

    struct VecStream {
        read: Cursor<Vec<u8>>,
        written: Vec<u8>,
    }

    impl super::ResponseDeadline for VecStream {}

    impl VecStream {
        fn new(raw: &str) -> Self {
            Self {
                read: Cursor::new(raw.as_bytes().to_vec()),
                written: Vec::new(),
            }
        }
        fn response_str(&self) -> String {
            String::from_utf8_lossy(&self.written).to_string()
        }
    }

    impl Read for VecStream {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            self.read.read(buf)
        }
    }

    impl Write for VecStream {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.written.extend_from_slice(buf);
            Ok(buf.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    fn parse_status_and_body(raw: &str) -> (u16, String) {
        let (head, body) = raw.split_once("\r\n\r\n").unwrap_or((raw, ""));
        let status_line = head.lines().next().unwrap_or("");
        let code = status_line
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(0);
        (code, body.to_string())
    }

    fn exchange(
        raw_req: &str,
        registry: Registry,
        policy: Arc<AuthPolicy>,
        sessions: &McpSessions,
        table: &Arc<OwnerTable>,
    ) -> (u16, String) {
        let mut s = VecStream::new(raw_req);
        handle_conn(
            &mut s,
            registry,
            policy,
            sessions,
            true,
            None,
            crate::lease_cap::Config::DEFAULT,
            table,
        )
        .unwrap();
        parse_status_and_body(&s.response_str())
    }

    #[test]
    fn bootstrap_rejected_on_data_plane_and_minted_session_accepted() {
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let policy =
            Arc::new(AuthPolicy::new(Some("boot-secret".to_string()), vec![], false).unwrap());
        let sessions = Arc::new(McpSessions::default());
        let table = owner_table();

        let ping_body = r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#;
        let mcp_boot = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer boot-secret\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            ping_body.len(),
            ping_body
        );
        let (code, _) = exchange(
            &mcp_boot,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 401, "raw bootstrap bearer must be rejected on /mcp");

        // Mint session token via POST /auth/token.
        let mint_req = "POST /auth/token HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer boot-secret\r\nContent-Length: 0\r\n\r\n";
        let (code, body) = exchange(
            mint_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 200);
        let v: Value = serde_json::from_str(&body).unwrap();
        let session_tok = v["token"].as_str().unwrap().to_string();
        assert_eq!(session_tok.len(), 64);

        // Session token cannot re-mint at /auth/token.
        let remint_req = format!(
            "POST /auth/token HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {session_tok}\r\nContent-Length: 0\r\n\r\n"
        );
        let (code, _) = exchange(
            &remint_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 401);

        // Session token works on /mcp.
        let mcp_sess = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {session_tok}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            ping_body.len(),
            ping_body
        );
        let (code, _) = exchange(
            &mcp_sess,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 200);

        // DELETE /auth/token revokes the session token.
        let del_req = format!(
            "DELETE /auth/token HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {session_tok}\r\n\r\n"
        );
        let (code, _) = exchange(
            &del_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 204);
        let (code, _) = exchange(&mcp_sess, registry, policy, &sessions, &table);
        assert_eq!(code, 401);
    }

    fn exchange_with_direct(
        raw_req: &str,
        registry: Registry,
        policy: Arc<AuthPolicy>,
        sessions: &McpSessions,
        table: &Arc<OwnerTable>,
        direct: Option<Arc<DirectCtx>>,
    ) -> (u16, String) {
        let mut s = VecStream::new(raw_req);
        handle_conn(
            &mut s,
            registry,
            policy,
            sessions,
            direct.is_none(),
            direct,
            crate::lease_cap::Config::DEFAULT,
            table,
        )
        .unwrap();
        parse_status_and_body(&s.response_str())
    }

    fn make_direct_ctx(peer_ip: &str, whois: Arc<WhoIs>, allowed_host: &str) -> Arc<DirectCtx> {
        Arc::new(DirectCtx {
            peer: format!("{peer_ip}:51234").parse().unwrap(),
            cfg: direct_bind::Config {
                port: 8443,
                mode: WhoIsMode::Audit,
                require_users: Vec::new(),
                require_tags: Vec::new(),
            },
            whois,
            audit_path: None,
            audit_limiter: Arc::new(direct_bind::PreAuthAuditLimiter::new()),
            audit_max_bytes: 1024 * 1024,
            allowed_hosts: Some(vec![allowed_host.to_string()]),
        })
    }

    #[test]
    fn direct_path_binds_session_token_to_whois_user_and_tagged_node() {
        let dir = std::env::temp_dir().join(format!(
            "oab-f2-direct-{}",
            std::time::SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let token_path = dir.join("token");
        std::fs::write(&token_path, "boot-direct-secret\n").unwrap();

        // Production-shape AuthPolicy via from_env_values (serve_identity=false, allow_logins=[]).
        let policy = Arc::new(
            AuthPolicy::from_env_values(None, Some(token_path.to_str().unwrap()), None).unwrap(),
        );
        let cli: Arc<CliFn> = Arc::new(|args: &[&str], _timeout| {
            if args.iter().any(|a| a.contains("192.0.2.10")) {
                Ok(r#"{"UserProfile":{"LoginName":"alice@example.com"},"Node":{"Name":"alice-laptop.","StableID":"n-alice","Tags":[]}}"#.to_string())
            } else if args.iter().any(|a| a.contains("192.0.2.11")) {
                Ok(r#"{"UserProfile":{"LoginName":"bob@example.com"},"Node":{"Name":"bob-laptop.","StableID":"n-bob","Tags":[]}}"#.to_string())
            } else if args.iter().any(|a| a.contains("192.0.2.12")) {
                Ok(r#"{"UserProfile":{"LoginName":"ignored@example.com"},"Node":{"Name":"tag-node-1.","StableID":"n-tag1","Tags":["tag:ci"]}}"#.to_string())
            } else {
                Ok(r#"{"UserProfile":{"LoginName":"ignored@example.com"},"Node":{"Name":"tag-node-2.","StableID":"n-tag2","Tags":["tag:ci"]}}"#.to_string())
            }
        });
        let whois = Arc::new(WhoIs::new(cli));
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let sessions = Arc::new(McpSessions::default());
        let table = owner_table();

        let alice_ctx = make_direct_ctx("192.0.2.10", whois.clone(), "100.64.0.1");
        let bob_ctx = make_direct_ctx("192.0.2.11", whois.clone(), "100.64.0.1");
        let tag1_ctx = make_direct_ctx("192.0.2.12", whois.clone(), "100.64.0.1");
        let tag2_ctx = make_direct_ctx("192.0.2.13", whois, "100.64.0.1");

        // Alice mints on the production direct path; principal must be alice@example.com (not "token").
        let mint_req = "POST /auth/token HTTP/1.1\r\nHost: 100.64.0.1:8443\r\nAuthorization: Bearer boot-direct-secret\r\nContent-Length: 0\r\n\r\n";
        let (code, body) = exchange_with_direct(
            mint_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
            Some(alice_ctx.clone()),
        );
        assert_eq!(code, 200);
        let minted: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(minted["principal"].as_str(), Some("alice@example.com"));
        let alice_tok = minted["token"].as_str().unwrap().to_string();

        let ping_body = r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#;
        let mcp_with_alice_tok = format!(
            "POST /mcp HTTP/1.1\r\nHost: 100.64.0.1:8443\r\nAuthorization: Bearer {alice_tok}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            ping_body.len(),
            ping_body
        );
        // Bob's WhoIs + Alice's token -> 403 Forbidden.
        let (code, _) = exchange_with_direct(
            &mcp_with_alice_tok,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
            Some(bob_ctx),
        );
        assert_eq!(code, 403, "Bob must not spend Alice's direct session token");

        // Alice's WhoIs + Alice's token -> 200 OK.
        let (code, _) = exchange_with_direct(
            &mcp_with_alice_tok,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
            Some(alice_ctx),
        );
        assert_eq!(code, 200);

        // Tagged node (no user login) mints under tailnet-node:<node> and rejects other nodes.
        let (code, body) = exchange_with_direct(
            mint_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
            Some(tag1_ctx.clone()),
        );
        assert_eq!(code, 200);
        let tag_minted: Value = serde_json::from_str(&body).unwrap();
        assert_eq!(
            tag_minted["principal"].as_str(),
            Some("tailnet-node:tag-node-1")
        );
        let tag_tok = tag_minted["token"].as_str().unwrap().to_string();
        let mcp_with_tag_tok = format!(
            "POST /mcp HTTP/1.1\r\nHost: 100.64.0.1:8443\r\nAuthorization: Bearer {tag_tok}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            ping_body.len(),
            ping_body
        );
        let (code, _) = exchange_with_direct(
            &mcp_with_tag_tok,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
            Some(tag2_ctx),
        );
        assert_eq!(code, 403, "tag-node-2 must not spend tag-node-1's token");
        let (code, _) = exchange_with_direct(
            &mcp_with_tag_tok,
            registry,
            policy,
            &sessions,
            &table,
            Some(tag1_ctx),
        );
        assert_eq!(code, 200);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn direct_path_fails_closed_when_whois_unavailable() {
        let dir = std::env::temp_dir().join(format!(
            "oab-f2r-no-whois-{}",
            std::time::SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let token_path = dir.join("token");
        std::fs::write(&token_path, "boot-direct-secret\n").unwrap();

        // Production-shape AuthPolicy via from_env_values (serve_identity=false, allow_logins=[]).
        let policy = Arc::new(
            AuthPolicy::from_env_values(None, Some(token_path.to_str().unwrap()), None).unwrap(),
        );
        // WhoIs fails / times out -> lookup returns None.
        let cli: Arc<CliFn> = Arc::new(|_args: &[&str], _timeout| Err("whois timeout".into()));
        let whois = Arc::new(WhoIs::new(cli));
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let sessions = Arc::new(McpSessions::default());
        let table = owner_table();
        let anon_ctx = make_direct_ctx("192.0.2.50", whois, "100.64.0.1");

        // 1. Mint on direct path without WhoIs identity must be rejected (403 Forbidden).
        let mint_req = "POST /auth/token HTTP/1.1\r\nHost: 100.64.0.1:8443\r\nAuthorization: Bearer boot-direct-secret\r\nContent-Length: 0\r\n\r\n";
        let (code, _) = exchange_with_direct(
            mint_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
            Some(anon_ctx.clone()),
        );
        assert_eq!(
            code, 403,
            "direct mint must fail closed when WhoIs is unavailable"
        );

        // 2. Even if a generic "token" or "local" principal session token exists (e.g. from loopback),
        // an anonymous direct peer must not be able to spend it on /mcp or /attach.
        let ping_body = r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#;
        let attach_body = r#"{"room_id":"r1"}"#;
        for generic_principal in ["token", "local"] {
            let tok = policy
                .session_store
                .mint_session(generic_principal, Some(60))
                .unwrap()
                .token;
            let mcp_req = format!(
                "POST /mcp HTTP/1.1\r\nHost: 100.64.0.1:8443\r\nAuthorization: Bearer {tok}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
                ping_body.len(),
                ping_body
            );
            let (code, _) = exchange_with_direct(
                &mcp_req,
                registry.clone(),
                policy.clone(),
                &sessions,
                &table,
                Some(anon_ctx.clone()),
            );
            assert_eq!(
                code, 403,
                "anonymous direct peer must not spend '{generic_principal}' token on /mcp"
            );

            let attach_req = format!(
                "POST /attach HTTP/1.1\r\nHost: 100.64.0.1:8443\r\nAuthorization: Bearer {tok}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
                attach_body.len(),
                attach_body
            );
            let (code, _) = exchange_with_direct(
                &attach_req,
                registry.clone(),
                policy.clone(),
                &sessions,
                &table,
                Some(anon_ctx.clone()),
            );
            assert_eq!(
                code, 403,
                "anonymous direct peer must not spend '{generic_principal}' token on /attach"
            );
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn in_flight_mint_across_bootstrap_rotation_is_rejected() {
        use std::sync::mpsc;

        let dir = std::env::temp_dir().join(format!(
            "oab-f8-race-{}",
            std::time::SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let token_path = dir.join("token");
        std::fs::write(&token_path, "old-bootstrap\n").unwrap();

        let policy = Arc::new(
            AuthPolicy::from_env_values(None, Some(token_path.to_str().unwrap()), None).unwrap(),
        );
        let (entered_tx, entered_rx) = mpsc::channel::<()>();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let entered_tx = Mutex::new(Some(entered_tx));
        let release_rx = Mutex::new(release_rx);

        let cli: Arc<CliFn> = Arc::new(move |_args: &[&str], _timeout| {
            if let Some(tx) = entered_tx.lock().unwrap().take() {
                let _ = tx.send(());
            }
            let _ = release_rx.lock().unwrap().recv();
            Ok(r#"{"UserProfile":{"LoginName":"alice@example.com"},"Node":{"Name":"alice-laptop.","StableID":"n-alice","Tags":[]}}"#.to_string())
        });
        let whois = Arc::new(WhoIs::new(cli));
        let ctx = make_direct_ctx("192.0.2.20", whois, "100.64.0.1");
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let sessions = Arc::new(McpSessions::default());
        let table = owner_table();

        let policy_t = policy.clone();
        let reg_t = registry.clone();
        let sess_t = sessions.clone();
        let table_t = table.clone();
        let ctx_t = ctx.clone();

        let handle = std::thread::spawn(move || {
            let mint_req = "POST /auth/token HTTP/1.1\r\nHost: 100.64.0.1:8443\r\nAuthorization: Bearer old-bootstrap\r\nContent-Length: 0\r\n\r\n";
            exchange_with_direct(mint_req, reg_t, policy_t, &sess_t, &table_t, Some(ctx_t))
        });

        // Wait until Thread 1 has passed policy.check_with_generation and is blocked in WhoIs.
        entered_rx.recv().unwrap();

        // Rotate the bootstrap token file with a different byte length so metadata
        // change detection is resilient even on 1-second mtime-granularity filesystems.
        std::fs::write(&token_path, "new-bootstrap-rotated\n").unwrap();
        let (tok_after, rotated) = policy.refresh_and_get_token();
        assert_eq!(tok_after.as_deref(), Some("new-bootstrap-rotated"));
        assert!(rotated);

        // Unblock Thread 1's WhoIs lookup.
        release_tx.send(()).unwrap();
        let (code, _) = handle.join().unwrap();
        assert_eq!(
            code, 401,
            "in-flight mint authenticated before rotation must not mint under post-rotation generation"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn direct_mint_whois_failure_audits_deny_not_allow() {
        let dir = std::env::temp_dir().join(format!(
            "oab-f19-audit-{}",
            std::time::SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let audit_path = dir.join("audit.jsonl");

        let cli: Arc<CliFn> = Arc::new(|_args: &[&str], _timeout| Err("whois failed".to_string()));
        let whois = Arc::new(WhoIs::new(cli));
        let ctx = Arc::new(DirectCtx {
            peer: "192.0.2.30:4321".parse().unwrap(),
            cfg: direct_bind::Config {
                port: 8443,
                mode: WhoIsMode::Audit,
                require_users: Vec::new(),
                require_tags: Vec::new(),
            },
            whois,
            audit_path: Some(audit_path.clone()),
            audit_limiter: Arc::new(direct_bind::PreAuthAuditLimiter::new()),
            audit_max_bytes: 1_048_576,
            allowed_hosts: Some(vec!["100.64.0.1".to_string()]),
        });

        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let policy =
            Arc::new(AuthPolicy::new(Some("boot-secret".to_string()), vec![], false).unwrap());
        let sessions = Arc::new(McpSessions::default());
        let table = owner_table();
        let mint_req = "POST /auth/token HTTP/1.1\r\nHost: 100.64.0.1:8443\r\nAuthorization: Bearer boot-secret\r\nContent-Length: 0\r\n\r\n";

        let (code, _) =
            exchange_with_direct(mint_req, registry, policy, &sessions, &table, Some(ctx));
        assert_eq!(code, 403);

        let audit_raw = std::fs::read_to_string(&audit_path).unwrap();
        assert!(
            audit_raw.contains("\"auth\":\"deny\"") && audit_raw.contains("\"served\":\"deny\""),
            "rejected direct mint must audit auth=deny and served=deny, got: {audit_raw}"
        );
        assert!(
            !audit_raw.contains("\"auth\":\"allow\"")
                && !audit_raw.contains("\"served\":\"allow\""),
            "rejected direct mint must never emit auth=allow or served=allow, got: {audit_raw}"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn session_token_http_conformance_vectors() {
        const VECTORS: &str = include_str!("../../../conformance/session_token_http_vectors.json");
        let root: Value = serde_json::from_str(VECTORS).unwrap();
        let cases = root["cases"].as_array().unwrap();
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let policy =
            Arc::new(AuthPolicy::new(Some("boot-secret".to_string()), vec![], false).unwrap());
        let sessions = Arc::new(McpSessions::default());
        let table = owner_table();

        for c in cases {
            let name = c["name"].as_str().unwrap();
            let body = c["body"].as_str().unwrap();
            let expected_status = c["expected_status"].as_u64().unwrap() as u16;
            let raw_req = format!(
                "POST /auth/token HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer boot-secret\r\nContent-Length: {}\r\n\r\n{}",
                body.len(),
                body
            );
            let (code, resp_body) = exchange(
                &raw_req,
                registry.clone(),
                policy.clone(),
                &sessions,
                &table,
            );
            assert_eq!(code, expected_status, "vector {name}: body={resp_body}");
            if expected_status == 200 {
                if let Some(expected_ttl) = c["expected_expires_in_secs"].as_u64() {
                    let v: Value = serde_json::from_str(&resp_body).unwrap();
                    assert_eq!(
                        v["expires_in_secs"].as_u64(),
                        Some(expected_ttl),
                        "vector {name}"
                    );
                    assert!(v["token"].as_str().is_some(), "vector {name}");
                }
            }
        }
    }

    #[test]
    fn session_token_is_bound_to_minting_principal() {
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let policy = Arc::new(
            AuthPolicy::new(
                Some("boot-secret".to_string()),
                vec![
                    "alice@example.com".to_string(),
                    "bob@example.com".to_string(),
                ],
                false,
            )
            .unwrap(),
        );
        let sessions = Arc::new(McpSessions::default());
        let table = owner_table();

        // Mint as alice@example.com.
        let mint_req = "POST /auth/token HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer boot-secret\r\nTailscale-User-Login: alice@example.com\r\nContent-Length: 0\r\n\r\n";
        let (code, body) = exchange(
            mint_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 200);
        let alice_tok = serde_json::from_str::<Value>(&body).unwrap()["token"]
            .as_str()
            .unwrap()
            .to_string();

        let ping_body = r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#;
        // Calling /mcp as bob@example.com with Alice's token must be rejected (401).
        let bob_req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {alice_tok}\r\nTailscale-User-Login: bob@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            ping_body.len(),
            ping_body
        );
        let (code, _) = exchange(
            &bob_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 401, "token minted by alice must not verify for bob");

        // Calling /mcp as alice@example.com succeeds (200).
        let alice_req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {alice_tok}\r\nTailscale-User-Login: alice@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            ping_body.len(),
            ping_body
        );
        let (code, _) = exchange(&alice_req, registry, policy, &sessions, &table);
        assert_eq!(code, 200);

        // No-allowlist header path must not rebind a token to another principal.
        let no_allowlist =
            Arc::new(AuthPolicy::new(Some("boot-secret".to_string()), vec![], false).unwrap());
        let reg2: Registry = Arc::new(Mutex::new(HashMap::new()));
        let sess2 = Arc::new(McpSessions::default());
        let (code, body) = exchange(mint_req, reg2.clone(), no_allowlist.clone(), &sess2, &table);
        assert_eq!(code, 200);
        let tok2 = serde_json::from_str::<Value>(&body).unwrap()["token"]
            .as_str()
            .unwrap()
            .to_string();
        let rebind_req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {tok2}\r\nTailscale-User-Login: bob@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            ping_body.len(),
            ping_body
        );
        let (code, _) = exchange(&rebind_req, reg2, no_allowlist, &sess2, &table);
        assert_eq!(
            code, 401,
            "no-allowlist header path must not rebind token to another principal"
        );
    }

    #[test]
    fn attach_capability_mint_scope_mcp_and_immediate_revocation() {
        let policy = Arc::new(
            AuthPolicy::new(
                Some("bootstrap-secret".to_string()),
                vec!["alice@example.com".to_string()],
                false,
            )
            .unwrap(),
        );
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let sessions = Arc::new(McpSessions::default());
        let table = Arc::new(OwnerTable::default());

        // 1. Mint session token
        let mint_req = "POST /auth/token HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer bootstrap-secret\r\nTailscale-User-Login: alice@example.com\r\nContent-Length: 0\r\n\r\n";
        let (code, body) = exchange(
            mint_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 200);
        let session_tok = serde_json::from_str::<Value>(&body).unwrap()["token"]
            .as_str()
            .unwrap()
            .to_string();

        // 2. POST /attach creates observe grant and returns capability_token ONCE
        let attach_body = r#"{"runtime":"wss://runtime.example.test/ws","session":"sess-cap","profile":"observe","ttl_secs":300,"secret":"runtime-slot-secret","computer_id":"test-linux"}"#;
        let attach_req = format!(
            "POST /attach HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {session_tok}\r\nTailscale-User-Login: alice@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            attach_body.len(),
            attach_body
        );
        let (code, body) = exchange(
            &attach_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 202, "attach body: {body}");
        let created: Value = serde_json::from_str(&body).unwrap();
        let grant_id = created["id"].as_str().unwrap().to_string();
        let cap_tok = created["capability_token"].as_str().unwrap().to_string();
        assert_eq!(
            created["capability_scope"]["grant_id"].as_str(),
            Some(grant_id.as_str())
        );
        assert_eq!(
            created["capability_scope"]["session"].as_str(),
            Some("sess-cap")
        );
        assert_eq!(
            created["capability_scope"]["profile"].as_str(),
            Some("observe")
        );
        assert_eq!(
            created["capability_scope"]["runtime"].as_str(),
            Some("wss://runtime.example.test/ws")
        );

        // 3. GET /attach and GET /attach/{id} never expose capability_token
        let list_req = format!(
            "GET /attach HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {session_tok}\r\nTailscale-User-Login: alice@example.com\r\n\r\n"
        );
        let (code, body) = exchange(
            &list_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 200);
        assert!(!body.contains(&cap_tok));

        let get_own_req = format!(
            "GET /attach/{grant_id} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {cap_tok}\r\nTailscale-User-Login: alice@example.com\r\n\r\n"
        );
        let (code, body) = exchange(
            &get_own_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 200);
        assert!(!body.contains(&cap_tok));

        // 4. Out-of-scope routes rejected with 403
        for (method, path) in [
            ("GET", "/attach"),
            ("POST", "/attach"),
            ("GET", "/attach/other-grant"),
            ("DELETE", "/attach/other-grant"),
        ] {
            let req = format!(
                "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {cap_tok}\r\nTailscale-User-Login: alice@example.com\r\n\r\n"
            );
            let (code, _) = exchange(&req, registry.clone(), policy.clone(), &sessions, &table);
            assert_eq!(
                code, 403,
                "{method} {path} must return 403 for capability token"
            );
        }

        // 5. Scoped MCP routing: observe sees sys_info + screenshot, never bash
        let tools_list = r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#;
        let mcp_req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {cap_tok}\r\nTailscale-User-Login: alice@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            tools_list.len(),
            tools_list
        );
        let (code, body) = exchange(
            &mcp_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 200);
        assert!(body.contains("sys_info"));
        assert!(body.contains("screenshot"));
        assert!(!body.contains("\"bash\""));

        // 6. Replacing grant on same (runtime, session) immediately revokes old capability token
        let (code2, body2) = exchange(
            &attach_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code2, 202);
        let created2: Value = serde_json::from_str(&body2).unwrap();
        let grant_id2 = created2["id"].as_str().unwrap().to_string();
        let cap_tok2 = created2["capability_token"].as_str().unwrap().to_string();
        assert!(
            policy.session_store.verify(&cap_tok).is_none(),
            "replaced grant capability must be revoked"
        );
        assert!(
            policy.session_store.verify(&cap_tok2).is_some(),
            "new grant capability must be active"
        );

        // 7. DELETE /attach/{grant_id2} immediately invalidates cap_tok2 while session_tok remains valid
        let del_req = format!(
            "DELETE /attach/{grant_id2} HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {cap_tok2}\r\nTailscale-User-Login: alice@example.com\r\n\r\n"
        );
        let (code, _) = exchange(
            &del_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 204);

        let after_del_req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {cap_tok2}\r\nTailscale-User-Login: alice@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            tools_list.len(),
            tools_list
        );
        let (code, _) = exchange(&after_del_req, registry, policy.clone(), &sessions, &table);
        assert_eq!(
            code, 401,
            "capability token must be rejected immediately after DELETE"
        );
        assert!(
            policy.session_store.verify(&session_tok).is_some(),
            "session token must remain valid"
        );
    }

    #[test]
    fn pairing_attach_replacement_revokes_old_capability_token() {
        let policy = Arc::new(
            AuthPolicy::new(
                Some("bootstrap-secret".to_string()),
                vec!["alice@example.com".to_string()],
                false,
            )
            .unwrap(),
        );
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let sessions = Arc::new(McpSessions::default());
        let table = Arc::new(OwnerTable::default());
        let pairing = Arc::new(owner_auth::PairingCodeTable::default());
        let now = now_epoch_secs();
        let runtime = "wss://peer.tail1234.ts.net";
        let session = "sess-pair-repl";
        let fake_status = || {
            Some(
                r#"{
                    "Self": {"DNSName": "local.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.1"]},
                    "Peer": {
                        "k1": {"DNSName": "peer.tail1234.ts.net.", "TailscaleIPs": ["100.64.0.2"]}
                    }
                }"#
                .to_string(),
            )
        };

        let redeem = |code: &str| -> (u16, Value) {
            let body = json!({
                "runtime": runtime,
                "session": session,
                "ttl_secs": 300,
                "secret": "runtime-slot-secret",
                "computer_id": "test-linux",
            })
            .to_string();
            let mut out = TestRespWriter::default();
            let status = handle_pairing_attach(
                &mut out,
                &body,
                code,
                registry.clone(),
                "alice@example.com",
                &table,
                &pairing,
                now,
                fake_status,
                &policy.session_store,
                Some(policy.session_store.current_generation()),
            )
            .unwrap();
            let text = String::from_utf8(out.buf).unwrap();
            let (_, json_part) = text.split_once("\r\n\r\n").unwrap();
            (status, serde_json::from_str(json_part).unwrap())
        };

        // 1. First pairing grant
        let code1 = pairing.create(3600, Some(session), 600, now).unwrap();
        let (status1, created1) = redeem(&code1.code);
        assert_eq!(status1, 202, "first pairing attach body: {created1}");
        let cap_tok1 = created1["capability_token"].as_str().unwrap().to_string();

        let tools_list = r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#;
        let mcp_req = |tok: &str| {
            format!(
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {tok}\r\nTailscale-User-Login: alice@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
                tools_list.len(),
                tools_list
            )
        };
        let (code, _) = exchange(
            &mcp_req(&cap_tok1),
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(
            code, 200,
            "first pairing capability token must work on /mcp"
        );

        // 2. Replace grant on same (runtime, session) via pairing path
        let code2 = pairing.create(3600, Some(session), 600, now).unwrap();
        let (status2, created2) = redeem(&code2.code);
        assert_eq!(status2, 202, "second pairing attach body: {created2}");
        let cap_tok2 = created2["capability_token"].as_str().unwrap().to_string();

        // 3. Old capability token must be rejected immediately on /mcp; new token works
        assert!(
            policy.session_store.verify(&cap_tok1).is_none(),
            "replaced pairing grant capability token must be revoked immediately"
        );
        let (old_code, _) = exchange(
            &mcp_req(&cap_tok1),
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(
            old_code, 401,
            "replaced pairing capability token must be rejected on /mcp"
        );
        let (new_code, _) = exchange(&mcp_req(&cap_tok2), registry, policy, &sessions, &table);
        assert_eq!(
            new_code, 200,
            "new pairing capability token must work on /mcp"
        );
    }

    #[derive(Default)]
    struct TestRespWriter {
        buf: Vec<u8>,
    }

    impl Write for TestRespWriter {
        fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
            self.buf.extend_from_slice(data);
            Ok(data.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    impl ResponseDeadline for TestRespWriter {
        fn begin_response(&mut self) {}
    }

    #[test]
    fn owner_socket_replacement_revokes_old_capability_token() {
        use std::os::unix::net::UnixStream;

        let dir = std::env::temp_dir().join(format!(
            "oab-owner-sock-repl-{}-{}",
            std::process::id(),
            now_epoch_secs()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let sock = dir.join("oab-computer/owner.sock");
        std::fs::create_dir_all(sock.parent().unwrap()).unwrap();
        let pass =
            crate::owner_passphrase::init(&dir.join("oab-computer/owner.passphrase")).unwrap();

        let policy = Arc::new(
            AuthPolicy::new(
                Some("bootstrap-secret".to_string()),
                vec!["alice@example.com".to_string()],
                false,
            )
            .unwrap(),
        );
        let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
        let sessions = Arc::new(McpSessions::default());
        let table = Arc::new(OwnerTable::default());
        let pairing = Arc::new(owner_auth::PairingCodeTable::default());
        crate::owner_socket::serve_at_dialing(
            &sock,
            table.clone(),
            pairing,
            Some(registry.clone()),
            policy.session_store.clone(),
        )
        .unwrap();

        let runtime = "wss://127.0.0.1:9/ws";
        let session = "sess-owner-repl";

        // 1. Mint session token and create incumbent grant via POST /attach
        let session_tok = policy
            .session_store
            .mint_session("alice@example.com", None)
            .unwrap()
            .token;
        let attach_body = json!({
            "runtime": runtime,
            "session": session,
            "profile": "observe",
            "ttl_secs": 300,
            "secret": "runtime-slot-secret",
            "computer_id": "test-linux",
        })
        .to_string();
        let attach_req = format!(
            "POST /attach HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {session_tok}\r\nTailscale-User-Login: alice@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            attach_body.len(),
            attach_body
        );
        let (code, body) = exchange(
            &attach_req,
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(code, 202, "attach body: {body}");
        let created1: Value = serde_json::from_str(&body).unwrap();
        let cap_tok1 = created1["capability_token"].as_str().unwrap().to_string();

        let tools_list = r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#;
        let mcp_req = |tok: &str| {
            format!(
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {tok}\r\nTailscale-User-Login: alice@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
                tools_list.len(),
                tools_list
            )
        };
        let (ok_code, _) = exchange(
            &mcp_req(&cap_tok1),
            registry.clone(),
            policy.clone(),
            &sessions,
            &table,
        );
        assert_eq!(ok_code, 200, "incumbent capability token must work on /mcp");

        // 2. Replace incumbent grant through the real owner Unix socket -> http::start_owner_dial
        let owner_body = json!({
            "runtime": runtime,
            "session": session,
            "secret": "owner-slot-secret",
            "ttl_secs": 300,
            "passphrase": pass,
        })
        .to_string();
        let mut conn = UnixStream::connect(&sock).unwrap();
        let req = format!(
            "POST {} HTTP/1.1\r\nContent-Length: {}\r\n\r\n{owner_body}",
            crate::owner_socket::ROUTE,
            owner_body.len()
        );
        conn.write_all(req.as_bytes()).unwrap();
        let mut answer = String::new();
        conn.read_to_string(&mut answer).unwrap();
        let sock_status: u16 = answer
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        assert_eq!(sock_status, 201, "owner socket response: {answer}");

        // 3. Old capability token must be revoked immediately and rejected on /mcp with 401
        assert!(
            policy.session_store.verify(&cap_tok1).is_none(),
            "replaced incumbent capability token must be revoked immediately by owner socket"
        );
        let (old_code, _) = exchange(&mcp_req(&cap_tok1), registry, policy, &sessions, &table);
        assert_eq!(
            old_code, 401,
            "replaced incumbent capability token must be rejected on /mcp"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn runtime_session_end_revokes_capability_token() {
        for (code_label, reason) in [
            ("4002", "runtime closed session (4002)"),
            ("4004", "runtime closed session (4004)"),
            ("4010", "runtime closed session (4010)"),
        ] {
            let policy = Arc::new(
                AuthPolicy::new(
                    Some("bootstrap-secret".to_string()),
                    vec!["alice@example.com".to_string()],
                    false,
                )
                .unwrap(),
            );
            let registry: Registry = Arc::new(Mutex::new(HashMap::new()));
            let sessions = Arc::new(McpSessions::default());
            let table = Arc::new(OwnerTable::default());
            let session_tok = policy
                .session_store
                .mint_session("alice@example.com", None)
                .unwrap()
                .token;
            let attach_body = json!({
                "runtime": "wss://127.0.0.1:9/ws",
                "session": format!("sess-end-{code_label}"),
                "profile": "observe",
                "ttl_secs": 300,
                "secret": "runtime-slot-secret",
                "computer_id": "test-linux",
            })
            .to_string();
            let attach_req = format!(
                "POST /attach HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {session_tok}\r\nTailscale-User-Login: alice@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
                attach_body.len(),
                attach_body
            );
            let (code, body) = exchange(
                &attach_req,
                registry.clone(),
                policy.clone(),
                &sessions,
                &table,
            );
            assert_eq!(code, 202, "attach body: {body}");
            let created: Value = serde_json::from_str(&body).unwrap();
            let grant_id = created["id"].as_str().unwrap().to_string();
            let cap_tok = created["capability_token"].as_str().unwrap().to_string();

            let tools_list = r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#;
            let mcp_req = format!(
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {cap_tok}\r\nTailscale-User-Login: alice@example.com\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
                tools_list.len(),
                tools_list
            );
            let (ok_code, _) = exchange(
                &mcp_req,
                registry.clone(),
                policy.clone(),
                &sessions,
                &table,
            );
            assert_eq!(
                ok_code, 200,
                "{code_label}: capability token must work before session end"
            );

            // Runtime session end (4002/4004/4010) calls set_ended -> revokes capability token.
            crate::attach::set_ended(&registry, &grant_id, reason);

            assert!(
                policy.session_store.verify(&cap_tok).is_none(),
                "{code_label}: capability token must be revoked immediately on session end"
            );
            let (after_code, _) = exchange(&mcp_req, registry, policy, &sessions, &table);
            assert_eq!(
                after_code, 401,
                "{code_label}: capability token must return 401 on /mcp after session end"
            );
        }
    }
}
