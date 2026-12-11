//! AuthPolicy — same decision table as the Swift daemon: every configured check must pass.

use std::fs;
use std::io::{Read, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, RwLock};
use std::time::{Duration, SystemTime};

use crate::http::HttpRequest;

struct TokenFileWatcher {
    path: PathBuf,
    last_stamp: Mutex<Option<(u64, SystemTime, u64)>>,
}

struct LockDirGuard(PathBuf);

impl Drop for LockDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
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

    let mut lock_os = path.as_os_str().to_os_string();
    lock_os.push(".lock");
    let lock = PathBuf::from(lock_os);
    let mut acquired = false;
    for _ in 0..50 {
        match fs::DirBuilder::new().mode(0o700).create(&lock) {
            Ok(()) => {
                acquired = true;
                break;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
                std::thread::sleep(Duration::from_millis(100));
            }
            Err(e) => return Err(format!("create lock {}: {e}", lock.display())),
        }
    }
    if !acquired {
        return Err(format!("timed out waiting for lock {}", lock.display()));
    }
    let _guard = LockDirGuard(lock.clone());

    let mut bytes = [0u8; 32];
    fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .map_err(|e| format!("read /dev/urandom: {e}"))?;
    let mut line = String::with_capacity(65);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut line, "{b:02x}");
    }
    line.push('\n');

    let tmp = lock.join("token");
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
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
        .map_err(|e| format!("chmod 600 {}: {e}", path.display()))?;
    Ok(())
}

// AuthPolicy — same shape as the Swift daemon: every configured check must pass.
//   MCP_TOKEN / MCP_TOKEN_FILE   require `Authorization: Bearer` (constant-time compare)
//   MCP_ALLOW_LOGIN              comma list matched against `Tailscale-User-Login`
//                                (injected+overwritten by `tailscale serve`)
//   MCP_INSECURE_LOCAL=1         allow bare loopback requests with nothing else set
// ---------------------------------------------------------------------------

pub(crate) struct AuthPolicy {
    token: RwLock<Option<String>>,
    token_file: Option<TokenFileWatcher>,
    allow_logins: Vec<String>,
    insecure_local: bool,
    /// Whether identity forwarded by `tailscale serve` is trusted on the loopback path.
    serve_identity: bool,
}

/// Dual mode with a login allow-list cannot authorize direct callers (they carry no forwarded login).
pub(crate) fn direct_serve_login_conflict(
    direct_bind: bool,
    serve_identity: bool,
    allow_logins: &[String],
) -> bool {
    direct_bind && serve_identity && !allow_logins.is_empty()
}

fn serve_identity_enabled(value: Option<&str>) -> bool {
    // Default on, as on main. The installer's direct unit writes off explicitly.
    !matches!(value, Some("off") | Some("0") | Some("false"))
}

impl AuthPolicy {
    pub(crate) fn from_env() -> Result<AuthPolicy, String> {
        let mut token = std::env::var("MCP_TOKEN").ok().filter(|s| !s.is_empty());
        let mut token_file = None;
        if token.is_none() {
            if let Ok(path) = std::env::var("MCP_TOKEN_FILE") {
                let t =
                    fs::read_to_string(&path).map_err(|e| format!("MCP_TOKEN_FILE {path}: {e}"))?;
                let t = t.trim().to_string();
                if !t.is_empty() {
                    token = Some(t);
                    let path_buf = PathBuf::from(&path);
                    let stamp = fs::metadata(&path_buf)
                        .ok()
                        .and_then(|m| m.modified().ok().map(|mt| (m.ino(), mt, m.len())));
                    token_file = Some(TokenFileWatcher {
                        path: path_buf,
                        last_stamp: Mutex::new(stamp),
                    });
                }
            }
        }
        let allow_logins: Vec<String> = std::env::var("MCP_ALLOW_LOGIN")
            .unwrap_or_default()
            .split(',')
            .map(|s| s.trim().to_lowercase())
            .filter(|s| !s.is_empty())
            .collect();
        let insecure_local = matches!(
            std::env::var("MCP_INSECURE_LOCAL").as_deref(),
            Ok("1") | Ok("true")
        );
        let serve_identity =
            serve_identity_enabled(std::env::var("MCP_SERVE_IDENTITY").ok().as_deref());
        // Dual mode: direct requests carry no forwarded login, so a login allow-list would refuse
        // every direct caller. Refuse the combination at startup instead.
        let direct_bind = matches!(
            std::env::var("MCP_DIRECT_BIND").as_deref(),
            Ok("1") | Ok("true")
        );
        if direct_serve_login_conflict(direct_bind, serve_identity, &allow_logins) {
            return Err(
                "MCP_SERVE_IDENTITY=on with MCP_DIRECT_BIND and MCP_ALLOW_LOGIN is not supported"
                    .to_string(),
            );
        }
        Self::new_with_token_file(
            token,
            token_file,
            allow_logins,
            insecure_local,
            serve_identity,
        )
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
                "refusing to start with no auth: set MCP_TOKEN / MCP_TOKEN_FILE and/or \
                        MCP_ALLOW_LOGIN (or MCP_INSECURE_LOCAL=1 for loopback debugging)"
                    .to_string(),
            );
        }
        Ok(AuthPolicy {
            token: RwLock::new(token),
            token_file,
            allow_logins,
            insecure_local,
            serve_identity,
        })
    }

    fn current_token(&self) -> Option<String> {
        if let Some(watcher) = &self.token_file {
            if let Ok(meta) = fs::metadata(&watcher.path) {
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
                                        eprintln!(
                                            "auth: reloaded rotated token from {}",
                                            watcher.path.display()
                                        );
                                    }
                                    *guard = Some(trimmed);
                                    *watcher.last_stamp.lock().unwrap_or_else(|p| p.into_inner()) =
                                        Some(stamp);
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
        }
        self.token.read().unwrap_or_else(|p| p.into_inner()).clone()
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
        let forwarded_login = ts_login.map(str::to_lowercase);
        let via_tailscale = forwarded_login.is_some() || forwarded;
        let login = if self.serve_identity {
            forwarded_login
        } else {
            None
        };
        let token = self.current_token();
        let local_ok = remote_is_loopback && !via_tailscale && self.insecure_local;

        if !self.serve_identity {
            if let Some(expected) = token.as_deref() {
                return Self::check_token_value(expected, authorization);
            }
            return if local_ok {
                Decision::Allow("local".into())
            } else {
                Decision::Deny("unauthenticated".into())
            };
        }

        if let Some(expected) = token.as_deref() {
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
mod serve_identity_tests {
    use super::*;

    #[test]
    fn serve_identity_off_makes_the_loopback_path_bearer_or_local_only() {
        let policy = AuthPolicy::new_with_serve_identity(
            Some("token".to_string()),
            vec!["user@example.com".to_string()],
            false,
            false,
        )
        .unwrap();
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
    fn serve_identity_off_does_not_count_forwarded_logins_as_startup_auth() {
        assert!(AuthPolicy::new_with_serve_identity(
            None,
            vec!["user@example.com".to_string()],
            false,
            false,
        )
        .is_err());
    }

    #[test]
    fn direct_serve_login_conflict_only_when_all_three_are_set() {
        let users = vec!["a.com".to_string()];
        assert!(direct_serve_login_conflict(true, true, &users));
        assert!(!direct_serve_login_conflict(true, false, &users));
        assert!(!direct_serve_login_conflict(false, true, &users));
        assert!(!direct_serve_login_conflict(true, true, &[]));
    }

    #[test]
    fn dual_mode_direct_bearer_request_is_allowed_and_bad_bearer_denied() {
        // Direct listener: forwarded headers are stripped before auth, so only the bearer decides.
        let p = AuthPolicy::new_with_serve_identity(Some("t".into()), vec![], false, true).unwrap();
        assert!(matches!(
            p.decide(Some("Bearer t"), None, false, false),
            Decision::Allow(_)
        ));
        assert!(matches!(
            p.decide(Some("Bearer x"), None, false, false),
            Decision::Deny(_)
        ));
    }

    #[test]
    fn serve_identity_defaults_on_as_on_main_even_with_direct_bind() {
        assert!(serve_identity_enabled(None));
        assert!(serve_identity_enabled(Some("on")));
        assert!(!serve_identity_enabled(Some("off")));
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
        let stamp = fs::metadata(&path)
            .ok()
            .and_then(|m| m.modified().ok().map(|mt| (m.ino(), mt, m.len())));
        let policy = AuthPolicy::new_with_token_file(
            Some(first.clone()),
            Some(TokenFileWatcher {
                path: path.clone(),
                last_stamp: Mutex::new(stamp),
            }),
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
}
