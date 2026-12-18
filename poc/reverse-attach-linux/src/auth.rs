//! AuthPolicy — same decision table as the Swift daemon: every configured check must pass.

use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{SystemTime, UNIX_EPOCH};

use sha2::{Digest, Sha256};

use crate::http::HttpRequest;

struct TokenFileWatcher {
    path: PathBuf,
    last_stamp: Mutex<Option<(u64, SystemTime, u64)>>,
    warned_stat_failure: Mutex<bool>,
}

impl TokenFileWatcher {
    fn from_path(path: PathBuf) -> Self {
        let stamp = fs::metadata(&path)
            .ok()
            .and_then(|m| m.modified().ok().map(|mt| (m.ino(), mt, m.len())));
        Self {
            path,
            last_stamp: Mutex::new(stamp),
            warned_stat_failure: Mutex::new(false),
        }
    }
}

struct TempFileGuard {
    path: PathBuf,
    committed: bool,
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if !self.committed {
            let _ = fs::remove_file(&self.path);
        }
    }
}

pub(crate) fn default_token_path() -> Result<PathBuf, String> {
    if let Ok(path) = std::env::var("MCP_TOKEN_FILE") {
        let trimmed = path.trim();
        if !trimmed.is_empty() {
            return Ok(PathBuf::from(trimmed));
        }
    }
    let base = std::env::var_os("XDG_CONFIG_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")))
        .ok_or_else(|| {
            "cannot resolve config directory (HOME and XDG_CONFIG_HOME unset)".to_string()
        })?;
    Ok(base.join("oab-computer/token"))
}

pub(crate) fn rotate_token_file(path: &Path) -> Result<(), String> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| format!("invalid token path: {}", path.display()))?;
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(parent)
        .map_err(|e| format!("create {}: {e}", parent.display()))?;
    let _ = fs::set_permissions(parent, fs::Permissions::from_mode(0o700));

    let mut flock_os = path.as_os_str().to_os_string();
    flock_os.push(".flock");
    let flock_path = PathBuf::from(flock_os);
    let flock_fd = rustix::fs::open(
        &flock_path,
        rustix::fs::OFlags::CREATE
            | rustix::fs::OFlags::RDWR
            | rustix::fs::OFlags::NOFOLLOW
            | rustix::fs::OFlags::CLOEXEC,
        rustix::fs::Mode::from_raw_mode(0o600),
    )
    .map_err(|e| format!("open token flock {}: {e}", flock_path.display()))?;
    let flock_file = fs::File::from(flock_fd);
    flock_file
        .set_permissions(fs::Permissions::from_mode(0o600))
        .map_err(|e| format!("chmod 600 {}: {e}", flock_path.display()))?;
    loop {
        match rustix::fs::flock(&flock_file, rustix::fs::FlockOperation::LockExclusive) {
            Ok(()) => break,
            Err(rustix::io::Errno::INTR) => continue,
            Err(e) => return Err(format!("lock token flock {}: {e}", flock_path.display())),
        }
    }

    // 32 bytes for the 256-bit bearer token + 8 bytes nonce for the O_EXCL staging filename.
    let mut rnd = [0u8; 40];
    fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut rnd))
        .map_err(|e| format!("read /dev/urandom: {e}"))?;
    let mut line = String::with_capacity(65);
    for b in &rnd[..32] {
        use std::fmt::Write as _;
        let _ = write!(&mut line, "{b:02x}");
    }
    line.push('\n');
    let mut nonce = String::with_capacity(16);
    for b in &rnd[32..] {
        use std::fmt::Write as _;
        let _ = write!(&mut nonce, "{b:02x}");
    }

    let tmp = parent.join(format!(".token.tmp.{}.{nonce}", std::process::id()));
    let mut guard = TempFileGuard {
        path: tmp.clone(),
        committed: false,
    };
    {
        let mut f = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
            .map_err(|e| format!("create {}: {e}", tmp.display()))?;
        f.write_all(line.as_bytes())
            .map_err(|e| format!("write {}: {e}", tmp.display()))?;
        f.sync_all()
            .map_err(|e| format!("sync {}: {e}", tmp.display()))?;
    }
    fs::rename(&tmp, path).map_err(|e| format!("rename to {}: {e}", path.display()))?;
    guard.committed = true;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
        .map_err(|e| format!("chmod 600 {}: {e}", path.display()))?;
    fs::File::open(parent)
        .and_then(|d| d.sync_all())
        .map_err(|e| format!("sync {}: {e}", parent.display()))?;
    drop(flock_file);
    Ok(())
}

// AuthPolicy — direct-only: every request requires a bearer token (`MCP_TOKEN` / `MCP_TOKEN_FILE`).
//   MCP_TOKEN / MCP_TOKEN_FILE   require `Authorization: Bearer` (constant-time compare)
//   MCP_INSECURE_LOCAL           deprecated in direct-only mode (refused at startup with exit 64)
// ---------------------------------------------------------------------------

pub(crate) struct AuthPolicy {
    token: RwLock<Option<String>>,
    token_file: Option<TokenFileWatcher>,
    pub(crate) session_store: Arc<SessionTokenStore>,
    // Retained for #[cfg(test)] conformance/auth_vectors.json (shared with Swift); always empty/false in from_env().
    allow_logins: Vec<String>,
    insecure_local: bool,
    // Retained for #[cfg(test)] conformance/auth_vectors.json; always false in from_env().
    serve_identity: bool,
}

impl AuthPolicy {
    pub(crate) fn from_env() -> Result<AuthPolicy, String> {
        let env_token = std::env::var("MCP_TOKEN").ok();
        let env_token_file = std::env::var("MCP_TOKEN_FILE").ok();
        let env_insecure = std::env::var("MCP_INSECURE_LOCAL").ok();
        Self::from_env_values(
            env_token.as_deref(),
            env_token_file.as_deref(),
            env_insecure.as_deref(),
        )
    }

    pub(crate) fn from_env_values(
        env_token: Option<&str>,
        env_token_file: Option<&str>,
        env_insecure: Option<&str>,
    ) -> Result<AuthPolicy, String> {
        let inline = env_token.map(str::trim).filter(|s| !s.is_empty());
        let file_path = env_token_file.map(str::trim).filter(|s| !s.is_empty());
        if inline.is_some() && file_path.is_some() {
            return Err(
                "set only one of MCP_TOKEN or MCP_TOKEN_FILE (inline MCP_TOKEN disables live token-file reload)"
                    .to_string(),
            );
        }
        let mut token = inline.map(str::to_string);
        let mut token_file = None;
        if token.is_none() {
            if let Some(path) = file_path {
                let t =
                    fs::read_to_string(path).map_err(|e| format!("MCP_TOKEN_FILE {path}: {e}"))?;
                let t = t.trim().to_string();
                if !t.is_empty() {
                    token = Some(t);
                    token_file = Some(TokenFileWatcher::from_path(PathBuf::from(path)));
                }
            }
        }
        let insecure_local = matches!(env_insecure, Some("1") | Some("true"));
        if insecure_local {
            return Err(
                "MCP_INSECURE_LOCAL is not supported in direct-only mode (no loopback listener); set MCP_TOKEN or MCP_TOKEN_FILE"
                    .to_string(),
            );
        }
        // Direct-only: forwarded Tailscale-User-Login headers are never trusted at runtime;
        // authentication is bearer-token only (with optional WhoIs binding in direct_bind).
        Self::new_with_token_file(token, token_file, Vec::new(), false, false)
    }

    #[cfg(test)]
    /// Refuses a policy with nothing configured, like Swift `validate()`: a
    /// loopback listener behind `tailscale serve` is reachable by the tailnet.
    pub(crate) fn new(
        token: Option<String>,
        allow_logins: Vec<String>,
        insecure_local: bool,
    ) -> Result<AuthPolicy, String> {
        Self::new_with_serve_identity(token, allow_logins, insecure_local, true)
    }

    #[cfg(test)]
    fn new_with_serve_identity(
        token: Option<String>,
        allow_logins: Vec<String>,
        insecure_local: bool,
        serve_identity: bool,
    ) -> Result<AuthPolicy, String> {
        Self::new_with_token_file(token, None, allow_logins, insecure_local, serve_identity)
    }

    fn new_with_token_file(
        token: Option<String>,
        token_file: Option<TokenFileWatcher>,
        allow_logins: Vec<String>,
        insecure_local: bool,
        serve_identity: bool,
    ) -> Result<AuthPolicy, String> {
        let allow_logins: Vec<String> = allow_logins.iter().map(|l| l.to_lowercase()).collect();
        let login_auth_effective = serve_identity && !allow_logins.is_empty();
        if token.is_none() && !login_auth_effective && !insecure_local {
            return Err(
                "refusing to start with no auth: set MCP_TOKEN / MCP_TOKEN_FILE".to_string(),
            );
        }
        Ok(AuthPolicy {
            token: RwLock::new(token),
            token_file,
            session_store: Arc::new(SessionTokenStore::default()),
            allow_logins,
            insecure_local,
            serve_identity,
        })
    }

    pub(crate) fn refresh_and_get_token(&self) -> (Option<String>, bool) {
        let mut rotated = false;
        if let Some(watcher) = &self.token_file {
            match fs::metadata(&watcher.path) {
                Ok(meta) => {
                    *watcher
                        .warned_stat_failure
                        .lock()
                        .unwrap_or_else(|p| p.into_inner()) = false;
                    if let Ok(mt) = meta.modified() {
                        let stamp = (meta.ino(), mt, meta.len());
                        let unchanged = watcher
                            .last_stamp
                            .lock()
                            .unwrap_or_else(|p| p.into_inner())
                            .as_ref()
                            .is_some_and(|s| *s == stamp);
                        if !unchanged {
                            match fs::read_to_string(&watcher.path) {
                                Ok(raw) => {
                                    let trimmed = raw.trim().to_string();
                                    if trimmed.is_empty() {
                                        eprintln!(
                                            "auth: token file {} is empty; keeping previous token",
                                            watcher.path.display()
                                        );
                                    } else {
                                        let mut guard =
                                            self.token.write().unwrap_or_else(|p| p.into_inner());
                                        if guard.as_deref() != Some(trimmed.as_str()) {
                                            if guard.is_some() {
                                                rotated = true;
                                                let gen_num = self.session_store.bump_generation();
                                                eprintln!("auth: bootstrap token rotated; bumped session generation to {gen_num}");
                                            }
                                            eprintln!(
                                                "auth: reloaded rotated token from {}",
                                                watcher.path.display()
                                            );
                                        }
                                        *guard = Some(trimmed);
                                        *watcher
                                            .last_stamp
                                            .lock()
                                            .unwrap_or_else(|p| p.into_inner()) = Some(stamp);
                                    }
                                }
                                Err(e) => {
                                    eprintln!(
                                        "auth: cannot read rotated token file {}: {e}; keeping previous token",
                                        watcher.path.display()
                                    );
                                }
                            }
                        }
                    }
                }
                Err(e) => {
                    let mut warned = watcher
                        .warned_stat_failure
                        .lock()
                        .unwrap_or_else(|p| p.into_inner());
                    if !*warned {
                        *warned = true;
                        eprintln!(
                            "auth: cannot stat token file {}: {e}; keeping previous token",
                            watcher.path.display()
                        );
                    }
                }
            }
        }
        (
            self.token.read().unwrap_or_else(|p| p.into_inner()).clone(),
            rotated,
        )
    }

    fn current_token(&self) -> Option<String> {
        self.refresh_and_get_token().0
    }

    pub(crate) fn describe(&self) -> String {
        let has_token = self
            .token
            .read()
            .unwrap_or_else(|p| p.into_inner())
            .is_some();
        let mut out = format!(
            "token={} allow_login={:?} insecure_local={}",
            has_token, self.allow_logins, self.insecure_local
        );
        if !self.serve_identity {
            out.push_str(" serve_identity=off");
        }
        out
    }

    pub(crate) fn extract_bearer_token(authorization: Option<&str>) -> Option<&str> {
        let auth = authorization?;
        const PREFIX: &str = "bearer ";
        let head = auth.get(..PREFIX.len())?;
        if !head.eq_ignore_ascii_case(PREFIX) {
            return None;
        }
        auth.get(PREFIX.len()..)
    }

    /// Evaluates the identity portion of the policy on the direct tailnet listener using first-hand
    /// WhoIs identity (user login or tagged-node identity), rejecting if it does not match
    /// `verified_principal`.
    pub(crate) fn decide_identity_only_direct(
        &self,
        whois_user: Option<&str>,
        whois_node: Option<&str>,
        verified_principal: &str,
    ) -> Result<String, String> {
        let expected = verified_principal.to_lowercase();
        if let Some(user) = whois_user.map(str::trim).filter(|s| !s.is_empty()) {
            let actual = user.to_lowercase();
            if actual != expected {
                return Err(format!(
                    "token principal mismatch: expected {verified_principal}, got {actual}"
                ));
            }
            return Ok(actual);
        }
        if let Some(node) = whois_node.map(str::trim).filter(|s| !s.is_empty()) {
            let node_lc = node.to_lowercase();
            let node_principal = format!("tailnet-node:{node_lc}");
            if expected != node_lc && expected != node_principal {
                return Err(format!(
                    "token principal mismatch: expected {verified_principal}, got {node_principal}"
                ));
            }
            return Ok(verified_principal.to_string());
        }
        Err(format!(
            "token principal mismatch: expected {verified_principal}, got anonymous direct peer"
        ))
    }

    /// Evaluates the identity portion of the policy after a short-lived session or capability token
    /// has already been verified. Rejects if the resolved caller identity does not match `verified_principal`.
    pub(crate) fn decide_identity_only(
        &self,
        ts_login: Option<&str>,
        forwarded_for: bool,
        peer_is_loopback: bool,
        verified_principal: &str,
    ) -> Result<String, String> {
        let expected = verified_principal.to_lowercase();
        let login_auth_effective = self.serve_identity && !self.allow_logins.is_empty();
        if !login_auth_effective {
            if let Some(login) = ts_login.map(str::to_lowercase) {
                if login != expected {
                    return Err(format!(
                        "token principal mismatch: expected {verified_principal}, got {login}"
                    ));
                }
            }
            return Ok(verified_principal.to_string());
        }
        let login = ts_login.map(str::to_lowercase);
        let via_tailscale = login.is_some() || forwarded_for;
        let resolved = if peer_is_loopback && !via_tailscale {
            if self.insecure_local {
                "local".to_string()
            } else {
                return Err("loopback request missing Tailscale-User-Login".to_string());
            }
        } else {
            match login {
                Some(l) if self.allow_logins.iter().any(|allowed| allowed == &l) => l,
                Some(l) => return Err(format!("login {l} not allowed")),
                None => return Err("missing Tailscale-User-Login".to_string()),
            }
        };
        if resolved != expected {
            return Err(format!(
                "token principal mismatch: expected {verified_principal}, got {resolved}"
            ));
        }
        Ok(resolved)
    }

    /// Adapter from a parsed request to [`AuthPolicy::decide`], also capturing the current
    /// `SessionTokenStore` generation under the bootstrap token read lock so an in-flight
    /// `POST /auth/token` cannot mint under a post-rotation generation (F8).
    pub(crate) fn check_with_generation(&self, req: &HttpRequest) -> Result<(String, u64), String> {
        let _ = self.refresh_and_get_token();
        let guard = self.token.read().unwrap_or_else(|p| p.into_inner());
        let gen_num = self.session_store.current_generation();
        match self.decide_with_token(
            guard.as_deref(),
            req.authorization.as_deref(),
            req.ts_login.as_deref(),
            req.forwarded_for.is_some(),
            req.peer_is_loopback,
        ) {
            Decision::Allow(principal) => Ok((principal, gen_num)),
            Decision::Deny(reason) => Err(reason),
        }
    }

    /// Adapter from a parsed request to [`AuthPolicy::decide`].
    pub(crate) fn check(&self, req: &HttpRequest) -> Result<String, String> {
        match self.decide(
            req.authorization.as_deref(),
            req.ts_login.as_deref(),
            req.forwarded_for.is_some(),
            req.peer_is_loopback,
        ) {
            Decision::Allow(principal) => Ok(principal),
            Decision::Deny(reason) => Err(reason),
        }
    }

    /// The decision table, as a pure function. Same algorithm, order and reason
    /// strings as Swift `AuthPolicy.decide(headers:remoteIsLoopback:)`, pinned by
    /// `conformance/auth_vectors.json` (Swift is the oracle).
    ///
    /// - Bearer first: a wrong token is a deny even for an allow-listed login.
    /// - The `Bearer` scheme is case-insensitive; the token is not.
    /// - A request relayed by `tailscale serve` (it carries `Tailscale-User-Login`
    ///   or `X-Forwarded-For`) is never "local", whatever its TCP peer is.
    pub(crate) fn decide(
        &self,
        authorization: Option<&str>,
        ts_login: Option<&str>,
        forwarded: bool,
        remote_is_loopback: bool,
    ) -> Decision {
        let token = self.current_token();
        self.decide_with_token(
            token.as_deref(),
            authorization,
            ts_login,
            forwarded,
            remote_is_loopback,
        )
    }

    fn decide_with_token(
        &self,
        token: Option<&str>,
        authorization: Option<&str>,
        ts_login: Option<&str>,
        forwarded: bool,
        remote_is_loopback: bool,
    ) -> Decision {
        let forwarded_login = ts_login.map(str::to_lowercase);
        let via_tailscale = forwarded_login.is_some() || forwarded;
        let login = if self.serve_identity {
            forwarded_login
        } else {
            None
        };
        let local_ok = remote_is_loopback && !via_tailscale && self.insecure_local;

        if !self.serve_identity {
            if let Some(expected) = token {
                return Self::check_token_value(expected, authorization);
            }
            return if local_ok {
                Decision::Allow("local".into())
            } else {
                Decision::Deny("unauthenticated".into())
            };
        }

        if let Some(expected) = token {
            let Some(auth) = authorization else {
                return Decision::Deny("missing Authorization header".into());
            };
            const PREFIX: &str = "bearer ";
            let scheme_ok = auth
                .get(..PREFIX.len())
                .is_some_and(|p| p.eq_ignore_ascii_case(PREFIX));
            if !scheme_ok {
                return Decision::Deny("Authorization must be Bearer".into());
            }
            if !constant_time_eq(&auth.as_bytes()[PREFIX.len()..], expected.as_bytes()) {
                return Decision::Deny("bad token".into());
            }
        }

        if !self.allow_logins.is_empty() {
            return match login {
                None if local_ok => Decision::Allow("local".into()),
                None => Decision::Deny("no Tailscale identity on request".into()),
                Some(l) if self.allow_logins.contains(&l) => Decision::Allow(l),
                Some(l) => Decision::Deny(format!("login {l} not allowed")),
            };
        }

        if let Some(l) = login {
            return Decision::Allow(l);
        }
        if token.is_some() {
            return Decision::Allow("token".into());
        }
        if local_ok {
            return Decision::Allow("local".into());
        }
        Decision::Deny("unauthenticated".into())
    }

    fn check_token_value(expected: &str, authorization: Option<&str>) -> Decision {
        let Some(auth) = authorization else {
            return Decision::Deny("missing Authorization header".into());
        };
        const PREFIX: &str = "bearer ";
        let scheme_ok = auth
            .get(..PREFIX.len())
            .is_some_and(|p| p.eq_ignore_ascii_case(PREFIX));
        if !scheme_ok {
            return Decision::Deny("Authorization must be Bearer".into());
        }
        if !constant_time_eq(&auth.as_bytes()[PREFIX.len()..], expected.as_bytes()) {
            return Decision::Deny("bad token".into());
        }
        Decision::Allow("token".into())
    }
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Decision {
    Allow(String),
    Deny(String),
}

pub(crate) fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

// ---------------------------------------------------------------------------
// Short-lived session & capability tokens (openabdev/openab-computer#292 Phases 2-3)
// ---------------------------------------------------------------------------

/// Scoped capability binding for a minted `/attach` token (openabdev/openab-computer#427).
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct AttachCapabilityScope {
    pub(crate) session: String,
    pub(crate) grant_id: String,
    pub(crate) profile: String,
    pub(crate) runtime: String,
}

impl AttachCapabilityScope {
    /// Whether this capability token may invoke the given HTTP method and path.
    /// Scoped strictly to its own `/attach/{grant_id}` (`GET`/`DELETE`), `/mcp` (filtered by
    /// `profile`), and self-revocation (`DELETE /auth/token`).
    pub(crate) fn allows_route(&self, method: &str, path: &str) -> bool {
        if path == "/mcp" {
            return true;
        }
        if path == "/auth/token" && method == "DELETE" {
            return true;
        }
        let Some(rest) = path.strip_prefix("/attach/") else {
            return false;
        };
        if rest.is_empty() || rest.contains('/') {
            return false;
        }
        rest == self.grant_id && matches!(method, "GET" | "DELETE")
    }

    /// Whether a tool name is permitted under this capability scope's profile.
    #[cfg(test)]
    pub(crate) fn allows_tool(&self, name: &str) -> bool {
        crate::mcp::local_tool_allowed(name, &self.profile)
            || crate::mcp::upstream_tool_allowed(name, &self.profile)
    }

    /// Whether this capability scope matches the expected `(session, runtime)` binding.
    /// Fails closed on any mismatch or empty value.
    #[cfg(test)]
    pub(crate) fn matches_binding(&self, session: &str, runtime: &str) -> bool {
        !session.is_empty()
            && !runtime.is_empty()
            && self.session == session
            && self.runtime == runtime
    }

    pub(crate) fn to_json(&self) -> serde_json::Value {
        serde_json::json!({
            "session": self.session,
            "grant_id": self.grant_id,
            "profile": self.profile,
            "runtime": self.runtime,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum TokenScope {
    Session,
    AttachCapability(AttachCapabilityScope),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum MintError {
    InvalidTtl(String),
    ExpiredCapability,
    GenerationMismatch,
}

#[derive(Debug, Clone)]
pub(crate) struct MintedToken {
    pub(crate) token: String,
    pub(crate) expires_in_secs: u64,
    pub(crate) expires_at_epoch_secs: u64,
    pub(crate) principal: String,
    pub(crate) generation: u64,
    pub(crate) scope: TokenScope,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct VerifiedToken {
    pub(crate) principal: String,
    pub(crate) scope: TokenScope,
    pub(crate) generation: u64,
    pub(crate) expires_at_epoch_secs: u64,
}

struct SessionEntry {
    digest: [u8; 32],
    principal: String,
    scope: TokenScope,
    expires_at_epoch_secs: u64,
    generation: u64,
}

struct SessionStoreState {
    generation: u64,
    entries: Vec<SessionEntry>,
}

pub(crate) struct SessionTokenStore {
    pub(crate) default_session_ttl_secs: u64,
    pub(crate) max_session_ttl_secs: u64,
    max_entries: usize,
    state: Mutex<SessionStoreState>,
}

impl Default for SessionTokenStore {
    fn default() -> Self {
        let max_ttl = std::env::var("MCP_SESSION_MAX_TTL_SECS")
            .ok()
            .and_then(|v| v.trim().parse::<u64>().ok())
            .filter(|&v| v >= 1)
            .unwrap_or(3600);
        Self::new(900.min(max_ttl), max_ttl, 2048)
    }
}

impl SessionTokenStore {
    pub(crate) fn new(
        default_session_ttl_secs: u64,
        max_session_ttl_secs: u64,
        max_entries: usize,
    ) -> Self {
        Self {
            default_session_ttl_secs: default_session_ttl_secs.max(1),
            max_session_ttl_secs: max_session_ttl_secs.max(1),
            max_entries: max_entries.max(1),
            state: Mutex::new(SessionStoreState {
                generation: 1,
                entries: Vec::new(),
            }),
        }
    }

    fn now_secs() -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(u64::MAX)
    }

    pub(crate) fn current_generation(&self) -> u64 {
        self.state
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .generation
    }

    #[cfg(test)]
    pub(crate) fn mint_session(
        &self,
        principal: &str,
        ttl_secs: Option<u64>,
    ) -> Result<MintedToken, String> {
        self.mint_session_for_generation(principal, ttl_secs, None)
            .map_err(|e| match e {
                MintError::InvalidTtl(msg) => msg,
                MintError::ExpiredCapability => {
                    "capability token expires_at must be in the future".to_string()
                }
                MintError::GenerationMismatch => "bootstrap token rotated during mint".to_string(),
            })
    }

    /// Mints a scoped capability token bound to a single `/attach` grant.
    /// Fails fast if `expires_at_epoch_secs <= now` or if generation changed since `expected_generation`.
    pub(crate) fn mint_attach_capability_for_generation(
        &self,
        scope: AttachCapabilityScope,
        principal: &str,
        expires_at_epoch_secs: u64,
        expected_generation: Option<u64>,
    ) -> Result<MintedToken, MintError> {
        self.mint_attach_capability_at(
            scope,
            principal,
            expires_at_epoch_secs,
            Self::now_secs(),
            expected_generation,
        )
    }

    pub(crate) fn mint_attach_capability_at(
        &self,
        scope: AttachCapabilityScope,
        principal: &str,
        expires_at_epoch_secs: u64,
        now_secs: u64,
        expected_generation: Option<u64>,
    ) -> Result<MintedToken, MintError> {
        if expires_at_epoch_secs <= now_secs {
            return Err(MintError::ExpiredCapability);
        }
        self.insert_at_expected_generation(
            principal,
            TokenScope::AttachCapability(scope),
            expires_at_epoch_secs,
            now_secs,
            expected_generation,
        )
    }

    pub(crate) fn mint_session_for_generation(
        &self,
        principal: &str,
        ttl_secs: Option<u64>,
        expected_generation: Option<u64>,
    ) -> Result<MintedToken, MintError> {
        let now = Self::now_secs();
        let ttl = ttl_secs.unwrap_or(self.default_session_ttl_secs);
        if ttl == 0 || ttl > self.max_session_ttl_secs {
            return Err(MintError::InvalidTtl(format!(
                "ttl_secs must be in 1..={}",
                self.max_session_ttl_secs
            )));
        }
        let expires_at = now.saturating_add(ttl);
        self.insert_at_expected_generation(
            principal,
            TokenScope::Session,
            expires_at,
            now,
            expected_generation,
        )
    }

    #[cfg(test)]
    pub(crate) fn insert_at(
        &self,
        principal: &str,
        scope: TokenScope,
        expires_at_epoch_secs: u64,
        now_secs: u64,
    ) -> MintedToken {
        self.insert_at_expected_generation(principal, scope, expires_at_epoch_secs, now_secs, None)
            .expect("unconditional insert_at cannot fail generation check")
    }

    fn insert_at_expected_generation(
        &self,
        principal: &str,
        scope: TokenScope,
        expires_at_epoch_secs: u64,
        now_secs: u64,
        expected_generation: Option<u64>,
    ) -> Result<MintedToken, MintError> {
        let token = generate_hex_token();
        let digest = sha256_bytes(token.as_bytes());

        let scope_for_return = scope.clone();
        let gen_num = {
            let mut guard = self.state.lock().unwrap_or_else(|p| p.into_inner());
            let gen_num = guard.generation;
            if let Some(expected) = expected_generation {
                if gen_num != expected {
                    return Err(MintError::GenerationMismatch);
                }
            }
            guard
                .entries
                .retain(|e| e.generation == gen_num && e.expires_at_epoch_secs > now_secs);
            while guard.entries.len() >= self.max_entries {
                evict_one_entry(&mut guard.entries);
            }
            guard.entries.push(SessionEntry {
                digest,
                principal: principal.to_string(),
                scope,
                expires_at_epoch_secs,
                generation: gen_num,
            });
            gen_num
        };

        Ok(MintedToken {
            token,
            expires_in_secs: expires_at_epoch_secs.saturating_sub(now_secs),
            expires_at_epoch_secs,
            principal: principal.to_string(),
            generation: gen_num,
            scope: scope_for_return,
        })
    }

    pub(crate) fn verify(&self, token: &str) -> Option<VerifiedToken> {
        self.verify_at(token, Self::now_secs())
    }

    pub(crate) fn verify_at(&self, token: &str, now_secs: u64) -> Option<VerifiedToken> {
        if token.is_empty() {
            return None;
        }
        let candidate = sha256_bytes(token.as_bytes());
        let mut guard = self.state.lock().unwrap_or_else(|p| p.into_inner());
        let gen_num = guard.generation;
        guard
            .entries
            .retain(|e| e.generation == gen_num && e.expires_at_epoch_secs > now_secs);
        let mut matched: Option<VerifiedToken> = None;
        for entry in guard.entries.iter() {
            if entry.generation == gen_num
                && entry.expires_at_epoch_secs > now_secs
                && constant_time_eq(&candidate, &entry.digest)
            {
                matched = Some(VerifiedToken {
                    principal: entry.principal.clone(),
                    scope: entry.scope.clone(),
                    generation: entry.generation,
                    expires_at_epoch_secs: entry.expires_at_epoch_secs,
                });
            }
        }
        matched
    }

    pub(crate) fn revoke(&self, token: &str) -> bool {
        if token.is_empty() {
            return false;
        }
        let candidate = sha256_bytes(token.as_bytes());
        let mut guard = self.state.lock().unwrap_or_else(|p| p.into_inner());
        let before = guard.entries.len();
        guard
            .entries
            .retain(|e| !constant_time_eq(&candidate, &e.digest));
        guard.entries.len() < before
    }

    /// Immediately revokes all capability tokens bound to `grant_id`.
    pub(crate) fn revoke_grant(&self, grant_id: &str) -> usize {
        if grant_id.is_empty() {
            return 0;
        }
        let mut guard = self.state.lock().unwrap_or_else(|p| p.into_inner());
        let before = guard.entries.len();
        guard.entries.retain(|e| match &e.scope {
            TokenScope::AttachCapability(scope) => scope.grant_id != grant_id,
            TokenScope::Session => true,
        });
        before - guard.entries.len()
    }

    /// Bumps the daemon token generation and clears all prior-generation tokens.
    ///
    /// Note: `generation` uses `saturating_add(1)`. At `u64::MAX` rotations (~5.8e11 years at
    /// 1 rotation/sec), `guard.entries.clear()` still invalidates every existing token in-memory,
    /// though in-flight mints captured before a theoretical saturation would share the saturated
    /// generation number.
    pub(crate) fn bump_generation(&self) -> u64 {
        let mut guard = self.state.lock().unwrap_or_else(|p| p.into_inner());
        guard.generation = guard.generation.saturating_add(1);
        guard.entries.clear();
        guard.generation
    }
}

/// Evicts the oldest entry belonging to the principal with the most active entries,
/// preventing a single principal from evicting another principal's active sessions.
fn evict_one_entry(entries: &mut Vec<SessionEntry>) {
    if entries.is_empty() {
        return;
    }
    let mut counts: std::collections::HashMap<&str, usize> = std::collections::HashMap::new();
    for entry in entries.iter() {
        *counts.entry(entry.principal.as_str()).or_insert(0) += 1;
    }
    let mut target_idx = 0usize;
    let mut max_count = 0usize;
    for (idx, entry) in entries.iter().enumerate() {
        let count = counts.get(entry.principal.as_str()).copied().unwrap_or(0);
        if count > max_count {
            max_count = count;
            target_idx = idx;
        }
    }
    entries.remove(target_idx);
}

fn generate_hex_token() -> String {
    let mut raw = [0u8; 32];
    let mut f = fs::File::open("/dev/urandom").expect("open /dev/urandom");
    f.read_exact(&mut raw).expect("read /dev/urandom");
    let mut out = String::with_capacity(64);
    for b in raw {
        use std::fmt::Write as _;
        let _ = write!(out, "{b:02x}");
    }
    out
}

fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(data);
    hasher.finalize().into()
}

#[cfg(test)]
mod conformance {
    //! `conformance/auth_vectors.json` — shared with the Swift test target; Swift
    //! is the oracle. A case that fails here is a behaviour drift, not a test to
    //! edit.
    use super::*;
    use serde_json::Value;

    const VECTORS: &str = include_str!("../../../conformance/auth_vectors.json");

    fn policy(config: &Value) -> Result<AuthPolicy, String> {
        let logins = config["allowedLogins"]
            .as_array()
            .map(|a| {
                a.iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect()
            })
            .unwrap_or_default();
        let token = config["bearerToken"].as_str().map(String::from);
        let local = config["allowLocalUnauthenticated"]
            .as_bool()
            .unwrap_or(false);
        AuthPolicy::new(token, logins, local)
    }

    #[test]
    fn auth_policy_matches_the_swift_oracle_vectors() {
        let doc: Value = serde_json::from_str(VECTORS).unwrap();
        let cases = doc["cases"].as_array().unwrap();
        assert!(cases.len() >= 16, "vector file shrank: {}", cases.len());
        let mut failures = Vec::new();
        for case in cases {
            let name = case["name"].as_str().unwrap();
            if case["validate"].as_str() == Some("error") {
                if policy(&case["config"]).is_ok() {
                    failures.push(format!("{name}: validate should have failed"));
                }
                continue;
            }
            let policy = policy(&case["config"]).unwrap_or_else(|e| panic!("{name}: {e}"));
            let headers: std::collections::HashMap<String, String> = case["headers"]
                .as_object()
                .map(|h| {
                    h.iter()
                        .map(|(k, v)| (k.to_lowercase(), v.as_str().unwrap_or("").to_owned()))
                        .collect()
                })
                .unwrap_or_default();
            let got = policy.decide(
                headers.get("authorization").map(String::as_str),
                headers.get("tailscale-user-login").map(String::as_str),
                headers.contains_key("x-forwarded-for"),
                case["remoteIsLoopback"].as_bool().unwrap_or(false),
            );
            let want = match (
                case["expect"]["allow"].as_str(),
                case["expect"]["deny"].as_str(),
            ) {
                (Some(p), _) => Decision::Allow(p.into()),
                (_, Some(r)) => Decision::Deny(r.into()),
                _ => panic!("{name}: vector has no expect"),
            };
            if got != want {
                failures.push(format!("{name}: got {got:?}, want {want:?}"));
            }
        }
        assert!(
            failures.is_empty(),
            "drift from Swift oracle:\n{}",
            failures.join("\n")
        );
    }
}

#[cfg(test)]
mod direct_only_auth_tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn runtime_policy_is_bearer_only_and_ignores_forwarded_headers() {
        let policy = AuthPolicy::from_env_values(Some("token"), None, None).unwrap();
        assert_eq!(
            policy.decide(None, Some("user@example.com"), true, false),
            Decision::Deny("missing Authorization header".into())
        );
        assert_eq!(
            policy.decide(Some("Bearer token"), Some("user@example.com"), true, false),
            Decision::Allow("token".into())
        );
        assert!(policy.describe().contains("serve_identity=off"));
    }

    #[test]
    fn runtime_policy_requires_token_and_refuses_insecure_local() {
        assert!(AuthPolicy::from_env_values(None, None, None).is_err());
        let err = AuthPolicy::from_env_values(None, None, Some("1"))
            .err()
            .expect("MCP_INSECURE_LOCAL=1 must be refused in direct-only mode");
        assert!(err.contains("MCP_INSECURE_LOCAL is not supported"));
    }

    #[test]
    fn rotate_token_file_creates_private_distinct_per_node_tokens() {
        let root = std::env::temp_dir().join(format!("auth-rotate-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let node1 = root.join("node1/token");
        let node2 = root.join("node2/token");
        rotate_token_file(&node1).unwrap();
        rotate_token_file(&node2).unwrap();

        let t1 = fs::read_to_string(&node1).unwrap();
        let t2 = fs::read_to_string(&node2).unwrap();
        assert_eq!(t1.trim().len(), 64);
        assert_eq!(t2.trim().len(), 64);
        assert!(t1.trim().chars().all(|c| c.is_ascii_hexdigit()));
        assert_ne!(t1, t2);
        assert_eq!(
            fs::metadata(&node1).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(
            fs::metadata(node1.parent().unwrap())
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o700
        );

        rotate_token_file(&node1).unwrap();
        let t1_next = fs::read_to_string(&node1).unwrap();
        assert_eq!(t1_next.trim().len(), 64);
        assert_ne!(t1, t1_next);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn auth_policy_live_reloads_rotated_token_file_without_restart() {
        let root = std::env::temp_dir().join(format!("auth-live-reload-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let path = root.join("token");
        rotate_token_file(&path).unwrap();
        let first = fs::read_to_string(&path).unwrap().trim().to_string();
        let policy = AuthPolicy::new_with_token_file(
            Some(first.clone()),
            Some(TokenFileWatcher::from_path(path.clone())),
            vec![],
            false,
            false,
        )
        .unwrap();

        assert!(matches!(
            policy.decide(Some(&format!("Bearer {first}")), None, false, false),
            Decision::Allow(_)
        ));

        // Atomic rotation supersedes the old token without recreating AuthPolicy.
        std::thread::sleep(Duration::from_millis(20));
        rotate_token_file(&path).unwrap();
        let second = fs::read_to_string(&path).unwrap().trim().to_string();
        assert_ne!(first, second);
        assert!(matches!(
            policy.decide(Some(&format!("Bearer {first}")), None, false, false),
            Decision::Deny(_)
        ));
        assert!(matches!(
            policy.decide(Some(&format!("Bearer {second}")), None, false, false),
            Decision::Allow(_)
        ));

        // Empty replacement preserves last known good token.
        std::thread::sleep(Duration::from_millis(20));
        fs::write(&path, "  \n").unwrap();
        assert!(matches!(
            policy.decide(Some(&format!("Bearer {second}")), None, false, false),
            Decision::Allow(_)
        ));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn rotate_token_uses_flock_ignores_stale_lock_dir_and_cleans_staging() {
        let root = std::env::temp_dir().join(format!("auth-flock-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let path = root.join("token");
        // Simulate a crashed prior .lock directory and pre-existing .flock file.
        fs::create_dir_all(root.join("token.lock")).unwrap();
        fs::write(root.join("token.flock"), b"").unwrap();

        rotate_token_file(&path).unwrap();
        let tok = fs::read_to_string(&path).unwrap();
        assert_eq!(tok.trim().len(), 64);
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(
            fs::metadata(root.join("token.flock"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        let leftovers: Vec<_> = fs::read_dir(&root)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_name()
                    .to_str()
                    .is_some_and(|n| n.starts_with(".token.tmp."))
            })
            .collect();
        assert!(leftovers.is_empty());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn watcher_keeps_token_on_stat_failure_and_legacy_40_char_token_rotates_live() {
        let root = std::env::temp_dir().join(format!("auth-stat-legacy-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        let path = root.join("token");
        let legacy_40 = "aBcDeFgHiJkLmNoPqRsTuVwXyZ0123456789ABCD";
        assert_eq!(legacy_40.len(), 40);
        fs::write(&path, format!("{legacy_40}\n")).unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).unwrap();

        let policy = AuthPolicy::from_env_values(None, Some(path.to_str().unwrap()), None).unwrap();
        assert!(matches!(
            policy.decide(Some(&format!("Bearer {legacy_40}")), None, false, false),
            Decision::Allow(_)
        ));

        // Missing file (stat failure) keeps the previous valid token.
        fs::remove_file(&path).unwrap();
        assert!(matches!(
            policy.decide(Some(&format!("Bearer {legacy_40}")), None, false, false),
            Decision::Allow(_)
        ));

        // Rotating creates a 64-hex token and supersedes the 40-char token live without restart.
        rotate_token_file(&path).unwrap();
        let rotated = fs::read_to_string(&path).unwrap().trim().to_string();
        assert_eq!(rotated.len(), 64);
        assert!(rotated.chars().all(|c| c.is_ascii_hexdigit()));
        assert!(matches!(
            policy.decide(Some(&format!("Bearer {legacy_40}")), None, false, false),
            Decision::Deny(_)
        ));
        assert!(matches!(
            policy.decide(Some(&format!("Bearer {rotated}")), None, false, false),
            Decision::Allow(_)
        ));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn mcp_token_and_mcp_token_file_both_set_is_refused() {
        let Err(err) = AuthPolicy::from_env_values(
            Some("inline-secret"),
            Some("/tmp/nonexistent-token"),
            None,
        ) else {
            panic!("expected startup refusal when both MCP_TOKEN and MCP_TOKEN_FILE are set");
        };
        assert!(err.contains("set only one of MCP_TOKEN or MCP_TOKEN_FILE"));
    }

    #[test]
    fn rotate_token_refuses_symlink_flock_without_touching_decoy() {
        let root = std::env::temp_dir().join(format!("auth-flock-symlink-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        // Intentionally non-private parent dir so symlink-following races would matter.
        fs::set_permissions(&root, fs::Permissions::from_mode(0o755)).unwrap();

        let decoy = root.join("decoy");
        let original = b"untouched-decoy\n";
        fs::write(&decoy, original).unwrap();
        fs::set_permissions(&decoy, fs::Permissions::from_mode(0o644)).unwrap();

        let token = root.join("token");
        let flock = root.join("token.flock");
        std::os::unix::fs::symlink(&decoy, &flock).unwrap();

        let Err(err) = rotate_token_file(&token) else {
            panic!("rotate_token_file must refuse a symlinked .flock");
        };
        assert!(err.contains("open token flock"), "unexpected error: {err}");
        assert!(
            !token.exists(),
            "token must not be created on symlink refusal"
        );
        assert_eq!(fs::read(&decoy).unwrap(), original);
        assert_eq!(
            fs::metadata(&decoy).unwrap().permissions().mode() & 0o777,
            0o644
        );
        let _ = fs::remove_dir_all(&root);
    }
}

#[cfg(test)]
mod session_store_tests {
    use super::*;

    #[test]
    fn session_store_verifies_expires_and_bumps_generation() {
        let store = SessionTokenStore::new(60, 300, 16);
        let minted = store.insert_at("alice@example.com", TokenScope::Session, 1060, 1000);
        assert_eq!(minted.token.len(), 64);
        assert_eq!(minted.expires_in_secs, 60);

        let verified = store.verify_at(&minted.token, 1059).unwrap();
        assert_eq!(verified.principal, "alice@example.com");
        assert_eq!(verified.scope, TokenScope::Session);

        // Expired at 1060.
        assert!(store.verify_at(&minted.token, 1060).is_none());

        // Generation bump revokes active tokens.
        let minted2 = store.insert_at("alice@example.com", TokenScope::Session, 2000, 1000);
        assert!(store.verify_at(&minted2.token, 1001).is_some());
        let gen2 = store.bump_generation();
        assert_eq!(gen2, 2);
        assert!(store.verify_at(&minted2.token, 1001).is_none());
    }

    #[test]
    fn session_store_concurrent_bump_insert_verify_no_toctou_race() {
        use std::sync::{Arc, Barrier};

        const INSERTERS: usize = 6;
        const ROUNDS: usize = 400;
        let now = 1_700_000_000u64;
        let store = Arc::new(SessionTokenStore::new(60, 300, 2048));

        for _round in 0..ROUNDS {
            let start = Arc::new(Barrier::new(INSERTERS + 1));
            let mut handles = Vec::with_capacity(INSERTERS);
            for _ in 0..INSERTERS {
                let st = Arc::clone(&store);
                let b = Arc::clone(&start);
                handles.push(std::thread::spawn(move || {
                    b.wait();
                    let minted =
                        st.insert_at("alice@example.com", TokenScope::Session, now + 60, now);
                    let _ = st.verify_at(&minted.token, now);
                    minted
                }));
            }

            start.wait();
            let post_bump_gen = store.bump_generation();

            let minted_tokens: Vec<MintedToken> =
                handles.into_iter().map(|h| h.join().unwrap()).collect();

            for minted in minted_tokens {
                if minted.generation < post_bump_gen {
                    assert!(
                        store.verify_at(&minted.token, now).is_none(),
                        "pre-bump token (gen {}) verified after bump to gen {}",
                        minted.generation,
                        post_bump_gen
                    );
                } else {
                    assert!(
                        store.verify_at(&minted.token, now).is_some(),
                        "post-bump token (gen {}) was lost after bump to gen {}",
                        minted.generation,
                        post_bump_gen
                    );
                }
            }
        }
    }

    #[test]
    fn mint_session_rejects_out_of_range_ttl_fail_fast() {
        let store = SessionTokenStore::new(60, 300, 16);
        assert!(store.mint_session("alice@example.com", Some(0)).is_err());
        assert!(store.mint_session("alice@example.com", Some(301)).is_err());
        let ok_max = store.mint_session("alice@example.com", Some(300)).unwrap();
        assert_eq!(ok_max.expires_in_secs, 300);
        let ok_default = store.mint_session("alice@example.com", None).unwrap();
        assert_eq!(ok_default.expires_in_secs, 60);
    }

    #[test]
    fn extract_bearer_token_handles_non_ascii_without_panicking() {
        assert_eq!(AuthPolicy::extract_bearer_token(Some("éééé")), None);
        assert_eq!(AuthPolicy::extract_bearer_token(Some("Bearerééé")), None);
        assert_eq!(
            AuthPolicy::extract_bearer_token(Some("Bearer ééé")),
            Some("ééé")
        );
        assert_eq!(
            AuthPolicy::extract_bearer_token(Some("bEaReR tok123")),
            Some("tok123")
        );
    }

    #[test]
    fn capacity_eviction_protects_other_principals_and_bounds_store() {
        let store = SessionTokenStore::new(60, 300, 8);
        let bob1 = store.mint_session("bob@example.com", None).unwrap();
        let bob2 = store.mint_session("bob@example.com", None).unwrap();
        for _ in 0..24 {
            let _ = store.mint_session("alice@example.com", None).unwrap();
        }
        assert!(
            store.verify(&bob1.token).is_some(),
            "alice flood must not evict bob's active session"
        );
        assert!(
            store.verify(&bob2.token).is_some(),
            "alice flood must not evict bob's active session"
        );

        let large = SessionTokenStore::new(60, 300, 2048);
        let carol = large.mint_session("carol@example.com", None).unwrap();
        for _ in 0..2100 {
            let _ = large.mint_session("mallory@example.com", None).unwrap();
        }
        assert!(
            large.verify(&carol.token).is_some(),
            "mallory flood at 2048 cap must not evict carol's active session"
        );
    }
}

#[cfg(test)]
mod attach_capability_conformance {
    //! `conformance/attach_capability_vectors.json` — shared with Swift `AttachCapabilityTokenTests`.
    use super::*;
    use serde_json::Value;

    const VECTORS: &str = include_str!("../../../conformance/attach_capability_vectors.json");

    #[test]
    fn shared_attach_capability_vectors_match() {
        let doc: Value =
            serde_json::from_str(VECTORS).expect("parse attach_capability_vectors.json");

        // 1. Route scope vectors
        for case in doc["routeCases"].as_array().expect("routeCases array") {
            let name = case["name"].as_str().unwrap_or("?");
            let scope_val = &case["scope"];
            let scope = AttachCapabilityScope {
                session: scope_val["session"].as_str().unwrap().to_string(),
                grant_id: scope_val["grant_id"].as_str().unwrap().to_string(),
                profile: scope_val["profile"].as_str().unwrap().to_string(),
                runtime: scope_val["runtime"].as_str().unwrap().to_string(),
            };
            let method = case["method"].as_str().unwrap();
            let path = case["path"].as_str().unwrap();
            let expected = case["expectedAllow"].as_bool().unwrap();
            assert_eq!(
                scope.allows_route(method, path),
                expected,
                "routeCase {name}"
            );
        }

        // 2. Tool scope vectors
        for case in doc["toolCases"].as_array().expect("toolCases array") {
            let profile = case["profile"].as_str().unwrap();
            let scope = AttachCapabilityScope {
                session: "sess-test".to_string(),
                grant_id: "grant-test".to_string(),
                profile: profile.to_string(),
                runtime: "wss://runtime.example.test/ws".to_string(),
            };
            for tool in case["allowed"].as_array().unwrap() {
                let name = tool.as_str().unwrap();
                assert!(scope.allows_tool(name), "{profile} should allow {name}");
            }
            for tool in case["denied"].as_array().unwrap() {
                let name = tool.as_str().unwrap();
                assert!(!scope.allows_tool(name), "{profile} should deny {name}");
            }
        }

        // 3. Lifecycle & revocation vectors
        for case in doc["lifecycleCases"]
            .as_array()
            .expect("lifecycleCases array")
        {
            let name = case["name"].as_str().unwrap_or("?");
            let store = SessionTokenStore::new(900, 3600, 32);
            let now = 1_700_000_000u64;
            let scope1 = AttachCapabilityScope {
                session: "sess-1".to_string(),
                grant_id: "grant-1".to_string(),
                profile: "observe".to_string(),
                runtime: "wss://runtime.example.test/ws".to_string(),
            };
            let scope2 = AttachCapabilityScope {
                session: "sess-2".to_string(),
                grant_id: "grant-2".to_string(),
                profile: "observe".to_string(),
                runtime: "wss://runtime.example.test/ws".to_string(),
            };

            if let Some(offset) = case.get("expiresOffsetSecs").and_then(Value::as_i64) {
                let deadline = (now as i64 + offset) as u64;
                if case.get("expectedMint").and_then(Value::as_str) == Some("expired_capability") {
                    assert_eq!(
                        store
                            .mint_attach_capability_at(
                                scope1,
                                "alice@example.com",
                                deadline,
                                now,
                                None
                            )
                            .unwrap_err(),
                        MintError::ExpiredCapability,
                        "lifecycleCase {name}"
                    );
                } else {
                    let minted = store
                        .mint_attach_capability_at(scope1, "alice@example.com", deadline, now, None)
                        .expect("expected mint ok");
                    assert!(
                        store.verify_at(&minted.token, now).is_some(),
                        "lifecycleCase {name}"
                    );
                    if let Some(verify_offset) =
                        case.get("verifyAtOffsetSecs").and_then(Value::as_i64)
                    {
                        let check_at = (now as i64 + verify_offset) as u64;
                        let expected_valid = case
                            .get("expectedVerifyAtDeadline")
                            .and_then(Value::as_bool)
                            .unwrap();
                        assert_eq!(
                            store.verify_at(&minted.token, check_at).is_some(),
                            expected_valid,
                            "lifecycleCase {name}"
                        );
                    }
                }
            } else if let Some(action) = case.get("action").and_then(Value::as_str) {
                let target_id = case["targetGrantId"].as_str().unwrap_or("grant-1");
                let session =
                    store.insert_at("alice@example.com", TokenScope::Session, now + 600, now);
                let cap1 = store
                    .mint_attach_capability_at(scope1, "alice@example.com", now + 600, now, None)
                    .unwrap();
                let cap2 = store
                    .mint_attach_capability_at(scope2, "alice@example.com", now + 600, now, None)
                    .unwrap();
                match action {
                    "revoke_grant" => {
                        assert_eq!(store.revoke_grant(target_id), 1, "lifecycleCase {name}")
                    }
                    "bump_generation" => {
                        let _ = store.bump_generation();
                    }
                    other => panic!("unknown action {other}"),
                }
                assert_eq!(
                    store.verify_at(&cap1.token, now).is_some(),
                    case["expectedTargetValid"].as_bool().unwrap(),
                    "lifecycleCase {name}"
                );
                assert_eq!(
                    store.verify_at(&cap2.token, now).is_some(),
                    case["expectedOtherValid"].as_bool().unwrap(),
                    "lifecycleCase {name}"
                );
                assert_eq!(
                    store.verify_at(&session.token, now).is_some(),
                    case["expectedSessionValid"].as_bool().unwrap(),
                    "lifecycleCase {name}"
                );
            } else {
                panic!("unhandled lifecycleCase {name}");
            }
        }

        // 4. Session / runtime binding vectors (F2)
        for case in doc["bindingCases"].as_array().expect("bindingCases array") {
            let name = case["name"].as_str().unwrap_or("?");
            let scope_val = &case["scope"];
            let scope = AttachCapabilityScope {
                session: scope_val["session"].as_str().unwrap().to_string(),
                grant_id: scope_val["grant_id"].as_str().unwrap().to_string(),
                profile: scope_val["profile"].as_str().unwrap().to_string(),
                runtime: scope_val["runtime"].as_str().unwrap().to_string(),
            };
            let presented_session = case["presentedSession"].as_str().unwrap();
            let presented_runtime = case["presentedRuntime"].as_str().unwrap();
            let expected = case["expectedMatch"].as_bool().unwrap();
            assert_eq!(
                scope.matches_binding(presented_session, presented_runtime),
                expected,
                "bindingCase {name}"
            );
        }
    }
}
