//! Direct-bind standalone access (openab-computer#257).
//!
//! Off unless `MCP_DIRECT_BIND=1` or `true`. When on, the daemon additionally binds the node's
//! tailnet IPv4 address, terminates TLS in-process with a certificate obtained through
//! `tailscale cert`, and resolves each caller first-hand with `tailscale whois`. The loopback
//! listener used by a legacy `tailscale serve` mapping is independent and unchanged.
//!
//! The CLI is behind [`CliFn`] so tests never touch the host's Tailscale state.

use std::collections::HashMap;
use std::fs;
use std::io::Read;
use std::net::{IpAddr, Ipv4Addr};
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::thread;
use std::time::{Duration, Instant};

use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::ServerConfig;
use serde_json::{json, Value};

/// The public port used when `MCP_DIRECT_BIND_PORT` is unset. It is high enough for an
/// unprivileged user unit and does not collide with the legacy `tailscale serve` port 8444.
pub(crate) const DEFAULT_PORT: u16 = 8443;
const RENEW_EVERY: Duration = Duration::from_secs(12 * 60 * 60);
const RETRY_EVERY: Duration = Duration::from_secs(30);
const CLI_TIMEOUT: Duration = Duration::from_secs(60);
const WHOIS_TIMEOUT: Duration = Duration::from_secs(2);
const WHOIS_TTL: Duration = Duration::from_secs(5);
const WHOIS_NEGATIVE_TTL: Duration = Duration::from_secs(2);
const WHOIS_CACHE_CAP: usize = 1024;
const WHOIS_MAX_INFLIGHT: usize = 4;
pub(crate) const DIRECT_AUDIT_MAX_BYTES: u64 = 10 * 1024 * 1024;
const PREAUTH_AUDIT_WINDOW: Duration = Duration::from_secs(60);
const PREAUTH_AUDIT_BURST: u32 = 10;
const PREAUTH_AUDIT_PEERS_CAP: usize = 1024;
/// Renew when the certificate has less than this much validity left. `tailscale cert` returns
/// the unchanged certificate while it still has this validity, so the normal 12-hourly check is
/// not a new Let's Encrypt issuance.
const MIN_VALIDITY: &str = "720h";

pub(crate) type CliFn = dyn Fn(&[&str], Duration) -> Result<String, String> + Send + Sync;
pub(crate) type TlsHolder = Arc<RwLock<Option<Arc<ServerConfig>>>>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum WhoIsMode {
    /// Log the first-hand identity and what would happen, but do not use it in authorization.
    Audit,
    /// Reject callers that do not satisfy the configured user/tag binding with 403.
    Enforce,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Config {
    pub(crate) port: u16,
    pub(crate) mode: WhoIsMode,
    /// Lowercased logins allowed by first-hand WhoIs (`MCP_REQUIRE_USER`).
    pub(crate) require_users: Vec<String>,
    /// Tags allowed by first-hand WhoIs (`MCP_REQUIRE_TAG`).
    pub(crate) require_tags: Vec<String>,
}

impl Config {
    pub(crate) fn from_env() -> Result<Option<Config>, String> {
        Self::from_values(
            std::env::var("MCP_DIRECT_BIND").ok().as_deref(),
            std::env::var("MCP_DIRECT_BIND_PORT").ok().as_deref(),
            std::env::var("MCP_WHOIS_MODE").ok().as_deref(),
            std::env::var("MCP_REQUIRE_USER").ok().as_deref(),
            std::env::var("MCP_REQUIRE_TAG").ok().as_deref(),
        )
    }

    fn from_values(
        on: Option<&str>,
        port: Option<&str>,
        mode: Option<&str>,
        users: Option<&str>,
        tags: Option<&str>,
    ) -> Result<Option<Config>, String> {
        if !matches!(on, Some("1") | Some("true")) {
            return Ok(None);
        }
        let port = match port {
            None | Some("") => DEFAULT_PORT,
            Some(p) => parse_port(p)?,
        };
        let mode = match mode.unwrap_or("audit") {
            "audit" => WhoIsMode::Audit,
            "enforce" => WhoIsMode::Enforce,
            other => {
                return Err(format!(
                    "MCP_WHOIS_MODE must be audit or enforce, got {other:?}"
                ))
            }
        };
        let require_users = comma_list(users, true);
        let require_tags = comma_list(tags, true);
        if mode == WhoIsMode::Enforce && require_users.is_empty() && require_tags.is_empty() {
            return Err(
                "MCP_WHOIS_MODE=enforce requires MCP_REQUIRE_USER or MCP_REQUIRE_TAG".to_string(),
            );
        }
        Ok(Some(Config {
            port,
            mode,
            require_users,
            require_tags,
        }))
    }
}

fn comma_list(value: Option<&str>, lower: bool) -> Vec<String> {
    value
        .unwrap_or("")
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| {
            if lower {
                s.to_lowercase()
            } else {
                s.to_string()
            }
        })
        .collect()
}

fn parse_port(s: &str) -> Result<u16, String> {
    match s.trim().parse::<u16>() {
        Ok(p) if p != 0 => Ok(p),
        _ => Err(format!("MCP_DIRECT_BIND_PORT must be 1..=65535, got {s:?}")),
    }
}

/// The production Tailscale CLI runner. Stderr is dropped; stdout is returned to the caller. A
/// runaway command is killed at `timeout`.
pub(crate) fn tailscale_cli(args: &[&str], timeout: Duration) -> Result<String, String> {
    let name = args.first().copied().unwrap_or("");
    let mut child = Command::new("tailscale")
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("tailscale {name}: cannot run: {e}"))?;
    let Some(mut out) = child.stdout.take() else {
        return Err(format!("tailscale {name}: no stdout pipe"));
    };
    let reader = thread::spawn(move || {
        let mut text = String::new();
        let _ = out.read_to_string(&mut text);
        text
    });
    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let text = reader.join().unwrap_or_default();
                return if status.success() {
                    Ok(text)
                } else {
                    Err(format!("tailscale {name} exited with {status}"))
                };
            }
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("tailscale {name} timed out"));
            }
            Err(e) => return Err(format!("tailscale {name}: wait: {e}")),
        }
    }
}

/// `100.64.0.0/10`, the address range Tailscale assigns to nodes.
pub(crate) fn is_tailnet_ipv4(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    o[0] == 100 && (o[1] & 0xC0) == 64
}

/// The node's tailnet IPv4 address, refusing LAN, loopback and wildcard answers.
pub(crate) fn tailnet_ipv4(cli: &CliFn) -> Result<Ipv4Addr, String> {
    let out = cli(&["ip", "-4"], CLI_TIMEOUT)?;
    let ip: Ipv4Addr = out
        .lines()
        .next()
        .unwrap_or("")
        .trim()
        .parse()
        .map_err(|_| "tailscale ip -4 printed no IPv4 address".to_string())?;
    if is_tailnet_ipv4(ip) {
        Ok(ip)
    } else {
        Err("tailscale ip -4 is outside the tailnet range 100.64.0.0/10".to_string())
    }
}

/// `Self.DNSName` without its trailing dot.
pub(crate) fn fqdn_from_status(text: &str) -> Result<String, String> {
    let v: Value =
        serde_json::from_str(text).map_err(|e| format!("tailscale status: invalid JSON: {e}"))?;
    let name = v
        .pointer("/Self/DNSName")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim_end_matches('.');
    if valid_fqdn(name) {
        Ok(name.to_string())
    } else {
        Err("tailscale status has no usable Self.DNSName".to_string())
    }
}

pub(crate) fn fqdn(cli: &CliFn) -> Result<String, String> {
    fqdn_from_status(&cli(&["status", "--json"], CLI_TIMEOUT)?)
}

/// Dot-separated labels of ASCII letters, digits and hyphens, safe as a file name.
pub(crate) fn valid_fqdn(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 253
        && s.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && label
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

pub(crate) fn cert_paths(dir: &Path, fqdn: &str) -> (PathBuf, PathBuf) {
    (
        dir.join(format!("{fqdn}.crt")),
        dir.join(format!("{fqdn}.key")),
    )
}

/// `$XDG_CONFIG_HOME/oab-computer/direct-bind`, or the same below `~/.config`.
pub(crate) fn cert_dir() -> Result<PathBuf, String> {
    if let Some(xdg) = std::env::var_os("XDG_CONFIG_HOME").filter(|v| !v.is_empty()) {
        return Ok(PathBuf::from(xdg).join("oab-computer/direct-bind"));
    }
    let home = std::env::var_os("HOME").ok_or("HOME is not set, so no certificate directory")?;
    Ok(PathBuf::from(home).join(".config/oab-computer/direct-bind"))
}

fn ensure_private_dir(path: &Path) -> Result<(), String> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)
        .map_err(|e| format!("create {}: {e}", path.display()))?;
    let mode = fs::metadata(path)
        .map_err(|e| format!("stat {}: {e}", path.display()))?
        .permissions()
        .mode();
    if mode & 0o077 != 0 {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))
            .map_err(|e| format!("chmod {}: {e}", path.display()))?;
    }
    Ok(())
}

fn set_private(path: &Path) -> Result<(), String> {
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
        .map_err(|e| format!("chmod {}: {e}", path.display()))
}

fn path_str(path: &Path) -> Result<&str, String> {
    path.to_str().ok_or_else(|| "non-UTF-8 path".to_string())
}

fn load_pem(
    crt: &[u8],
    key: &[u8],
) -> Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>), String> {
    let certs = rustls_pemfile::certs(&mut &crt[..])
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("certificate PEM: {e}"))?;
    if certs.is_empty() {
        return Err("certificate PEM holds no certificate".to_string());
    }
    let key = rustls_pemfile::private_key(&mut &key[..])
        .map_err(|e| format!("key PEM: {e}"))?
        .ok_or_else(|| "key PEM holds no private key".to_string())?;
    Ok((certs, key))
}

/// Runs `tailscale cert` into `.staging`, validates the pair, then renames it over the live pair.
/// Returns whether the bytes changed. Known gap (follow-up): the two files are renamed one after
/// the other and the pair is checked only after both are live, so a crash between the renames or a
/// mismatched pair can sit on disk until the next renewal. The in-memory config keeps serving.
pub(crate) fn issue_or_renew(cli: &CliFn, dir: &Path, fqdn: &str) -> Result<bool, String> {
    if !valid_fqdn(fqdn) {
        return Err("invalid certificate FQDN".to_string());
    }
    ensure_private_dir(dir)?;
    let staging = dir.join(".staging");
    ensure_private_dir(&staging)?;
    let (stage_crt, stage_key) = cert_paths(&staging, fqdn);
    let (live_crt, live_key) = cert_paths(dir, fqdn);
    let result = issue_into(cli, &stage_crt, &stage_key, fqdn).and_then(|(crt, key)| {
        let changed = fs::read(&live_crt).ok().as_deref() != Some(&crt[..])
            || fs::read(&live_key).ok().as_deref() != Some(&key[..]);
        fs::rename(&stage_crt, &live_crt).map_err(|e| format!("install certificate: {e}"))?;
        fs::rename(&stage_key, &live_key).map_err(|e| format!("install key: {e}"))?;
        Ok(changed)
    });
    if result.is_err() {
        let _ = fs::remove_file(&stage_crt);
        let _ = fs::remove_file(&stage_key);
    }
    result
}

fn issue_into(
    cli: &CliFn,
    crt: &Path,
    key: &Path,
    fqdn: &str,
) -> Result<(Vec<u8>, Vec<u8>), String> {
    let _ = fs::remove_file(crt);
    let _ = fs::remove_file(key);
    let crt_s = path_str(crt)?;
    let key_s = path_str(key)?;
    let min_validity = format!("--min-validity={MIN_VALIDITY}");
    cli(
        &[
            "cert",
            "--cert-file",
            crt_s,
            "--key-file",
            key_s,
            min_validity.as_str(),
            fqdn,
        ],
        CLI_TIMEOUT,
    )
    .map_err(|e| format!("tailscale cert: {e}"))?;
    set_private(crt)?;
    set_private(key)?;
    let crt_bytes = fs::read(crt).map_err(|e| format!("read certificate: {e}"))?;
    let key_bytes = fs::read(key).map_err(|e| format!("read key: {e}"))?;
    load_pem(&crt_bytes, &key_bytes)?;
    Ok((crt_bytes, key_bytes))
}

pub(crate) fn load_server_config(dir: &Path, fqdn: &str) -> Result<Arc<ServerConfig>, String> {
    let (crt, key) = cert_paths(dir, fqdn);
    let crt = fs::read(&crt).map_err(|e| format!("read certificate: {e}"))?;
    let key = fs::read(&key).map_err(|e| format!("read key: {e}"))?;
    let (certs, key) = load_pem(&crt, &key)?;
    let cfg = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| format!("TLS server config: {e}"))?;
    Ok(Arc::new(cfg))
}

pub(crate) fn renew_once(
    cli: &CliFn,
    dir: &Path,
    cached_fqdn: &mut Option<String>,
    holder: &TlsHolder,
) -> Result<bool, String> {
    let name = match cached_fqdn {
        Some(name) => name.clone(),
        None => {
            let name = fqdn(cli)?;
            *cached_fqdn = Some(name.clone());
            name
        }
    };
    let changed = issue_or_renew(cli, dir, &name)?;
    let cfg = load_server_config(dir, &name)?;
    let mut slot = holder.write().unwrap_or_else(|p| p.into_inner());
    if changed || slot.is_none() {
        *slot = Some(cfg);
    }
    Ok(changed)
}

/// Renew at startup and then twice a day. Failures keep the installed identity and retry sooner.
pub(crate) fn spawn_renewal(holder: TlsHolder, cli: Arc<CliFn>, dir: PathBuf) {
    thread::spawn(move || {
        let mut cached_fqdn = None;
        loop {
            let wait = match renew_once(&*cli, &dir, &mut cached_fqdn, &holder) {
                Ok(true) => {
                    eprintln!("direct-bind: certificate installed or renewed");
                    RENEW_EVERY
                }
                Ok(false) => RENEW_EVERY,
                Err(e) => {
                    eprintln!("direct-bind: certificate not updated: {e}");
                    RETRY_EVERY
                }
            };
            thread::sleep(wait);
        }
    });
}

/// First-hand caller identity returned by local tailscaled WhoIs.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Identity {
    /// First DNS label of the machine name.
    pub(crate) node: String,
    /// Stable node id, when Tailscale reports one.
    pub(crate) node_id: Option<String>,
    /// Lowercased user login. Tagged machines have no user login for authorization purposes.
    pub(crate) user: Option<String>,
    pub(crate) tags: Vec<String>,
}

pub(crate) fn parse_whois(text: &str) -> Option<Identity> {
    let v: Value = serde_json::from_str(text).ok()?;
    let full = v.pointer("/Node/Name")?.as_str()?.trim_end_matches('.');
    let node = full.split('.').next().filter(|s| !s.is_empty())?;
    let node_id = v
        .pointer("/Node/StableID")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let tags: Vec<String> = v
        .pointer("/Node/Tags")
        .and_then(Value::as_array)
        .map(|tags| {
            tags.iter()
                .filter_map(|t| t.as_str().map(|s| s.to_lowercase()))
                .collect()
        })
        .unwrap_or_default();
    // A tagged machine is a machine principal, not the user profile Tailscale may still expose.
    let user = if tags.is_empty() {
        v.pointer("/UserProfile/LoginName")
            .and_then(Value::as_str)
            .map(|s| s.trim().to_lowercase())
            .filter(|s| !s.is_empty())
    } else {
        None
    };
    Some(Identity {
        node: node.to_string(),
        node_id,
        user,
        tags,
    })
}

/// The first-hand binding decision. With no user/tag binding configured there is nothing to
/// enforce; the bearer token remains the door. Otherwise any one configured user or tag match is
/// enough (a tagged machine has no user, so requiring both kinds at once would be impossible).
pub(crate) fn binding_decision(id: Option<&Identity>, cfg: &Config) -> (bool, &'static str) {
    if cfg.require_users.is_empty() && cfg.require_tags.is_empty() {
        return (true, "no-binding");
    }
    let Some(id) = id else {
        return (false, "no-whois");
    };
    if let Some(user) = &id.user {
        if cfg.require_users.iter().any(|u| u == user) {
            return (true, "user-matched");
        }
    }
    if id.tags.iter().any(|t| cfg.require_tags.contains(t)) {
        return (true, "tag-matched");
    }
    if !cfg.require_users.is_empty() && id.user.is_none() && cfg.require_tags.is_empty() {
        return (false, "tagged-node-no-user");
    }
    (false, "binding-not-matched")
}

struct InflightGuard<'a>(&'a AtomicUsize);

impl Drop for InflightGuard<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

/// Bounded lookup cache for positive and failed WhoIs lookups, with an in-flight concurrency cap.
pub(crate) struct WhoIs {
    cli: Arc<CliFn>,
    cache: Mutex<HashMap<IpAddr, (Instant, Option<Identity>)>>,
    positive_ttl: Duration,
    negative_ttl: Duration,
    inflight: AtomicUsize,
    max_inflight: usize,
}

impl WhoIs {
    pub(crate) fn new(cli: Arc<CliFn>) -> WhoIs {
        WhoIs {
            cli,
            cache: Mutex::new(HashMap::new()),
            positive_ttl: WHOIS_TTL,
            negative_ttl: WHOIS_NEGATIVE_TTL,
            inflight: AtomicUsize::new(0),
            max_inflight: WHOIS_MAX_INFLIGHT,
        }
    }

    #[cfg(test)]
    pub(crate) fn with_limits(
        cli: Arc<CliFn>,
        positive_ttl: Duration,
        negative_ttl: Duration,
        max_inflight: usize,
    ) -> WhoIs {
        WhoIs {
            cli,
            cache: Mutex::new(HashMap::new()),
            positive_ttl,
            negative_ttl,
            inflight: AtomicUsize::new(0),
            max_inflight,
        }
    }

    /// Return a valid positive cache entry without spawning `tailscale whois`.
    pub(crate) fn lookup_cached(&self, ip: IpAddr) -> Option<Identity> {
        let cache = self.cache.lock().unwrap_or_else(|p| p.into_inner());
        let (at, entry) = cache.get(&ip)?;
        let id = entry.as_ref()?;
        (at.elapsed() < self.positive_ttl).then(|| id.clone())
    }

    pub(crate) fn lookup(&self, ip: IpAddr) -> Option<Identity> {
        {
            let cache = self.cache.lock().unwrap_or_else(|p| p.into_inner());
            if let Some((at, entry)) = cache.get(&ip) {
                match entry {
                    Some(id) if at.elapsed() < self.positive_ttl => return Some(id.clone()),
                    None if at.elapsed() < self.negative_ttl => return None,
                    _ => {}
                }
            }
        }
        let mut cur = self.inflight.load(Ordering::Acquire);
        loop {
            if cur >= self.max_inflight {
                return None;
            }
            match self.inflight.compare_exchange_weak(
                cur,
                cur + 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => break,
                Err(next) => cur = next,
            }
        }
        let _guard = InflightGuard(&self.inflight);
        let ip_text = ip.to_string();
        let id = (*self.cli)(&["whois", "--json", ip_text.as_str()], WHOIS_TIMEOUT)
            .ok()
            .and_then(|out| parse_whois(&out));
        let mut cache = self.cache.lock().unwrap_or_else(|p| p.into_inner());
        if cache.len() >= WHOIS_CACHE_CAP {
            cache.clear();
        }
        cache.insert(ip, (Instant::now(), id.clone()));
        id
    }
}

/// Per-peer fixed-window budget for pre-auth and unknown-path direct-bind audit entries.
pub(crate) struct PreAuthAuditLimiter {
    peers: Mutex<HashMap<IpAddr, (Instant, u32)>>,
    burst: u32,
    window: Duration,
    peers_cap: usize,
}

impl PreAuthAuditLimiter {
    pub(crate) fn new() -> Self {
        Self::with_limits(PREAUTH_AUDIT_BURST, PREAUTH_AUDIT_WINDOW)
    }

    pub(crate) fn with_limits(burst: u32, window: Duration) -> Self {
        Self::with_cap(burst, window, PREAUTH_AUDIT_PEERS_CAP)
    }

    pub(crate) fn with_cap(burst: u32, window: Duration, peers_cap: usize) -> Self {
        Self {
            peers: Mutex::new(HashMap::new()),
            burst,
            window,
            peers_cap,
        }
    }

    pub(crate) fn allow(&self, ip: IpAddr) -> bool {
        if self.burst == 0 || self.peers_cap == 0 {
            return false;
        }
        let now = Instant::now();
        let mut peers = self.peers.lock().unwrap_or_else(|p| p.into_inner());
        if !peers.contains_key(&ip) && peers.len() >= self.peers_cap {
            peers.retain(|_, (started, _)| now.duration_since(*started) < self.window);
            if peers.len() >= self.peers_cap {
                if let Some((&oldest_ip, _)) = peers.iter().min_by_key(|(_, (started, _))| *started)
                {
                    peers.remove(&oldest_ip);
                }
            }
        }
        let entry = peers.entry(ip).or_insert((now, 0));
        if now.duration_since(entry.0) >= self.window {
            *entry = (now, 1);
            true
        } else if entry.1 < self.burst {
            entry.1 += 1;
            true
        } else {
            false
        }
    }
}

/// The log line and audit record for a direct request. `served` is the final response decision.
pub(crate) fn audit_record(
    peer: &str,
    id: Option<&Identity>,
    cfg: &Config,
    served: bool,
    auth_label: &str,
    ts_epoch_secs: u64,
) -> (String, Value) {
    let (allowed, reason) = binding_decision(id, cfg);
    let would = if allowed { "allow" } else { "deny" };
    let auth = auth_label;
    let enforced = cfg.mode == WhoIsMode::Enforce;
    let node = id.map(|i| i.node.as_str()).unwrap_or("-");
    let user = id.and_then(|i| i.user.as_deref()).unwrap_or("-");
    let tags = id
        .filter(|i| !i.tags.is_empty())
        .map(|i| i.tags.join(","))
        .unwrap_or_else(|| "-".to_string());
    let final_decision = if served { "allow" } else { "deny" };
    let line = format!(
        "direct-bind whois: peer={peer} node={node} user={user} tags={tags} decision={final_decision} would={would} auth={auth} reason={reason} enforced={enforced} served={final_decision}"
    );
    let record = json!({
        "event": "direct_bind_whois",
        "peer": peer,
        "node": id.map(|i| i.node.clone()),
        "node_id": id.and_then(|i| i.node_id.clone()),
        "user": id.and_then(|i| i.user.clone()),
        "tags": id.map(|i| i.tags.clone()).unwrap_or_default(),
        "decision": final_decision,
        "would": would,
        "auth": auth,
        "reason": reason,
        "enforced": enforced,
        "served": if served { "allow" } else { "deny" },
        "ts_epoch_secs": ts_epoch_secs,
    });
    (line, record)
}

#[cfg(test)]
pub(crate) fn self_signed_pem(name: &str) -> (Vec<u8>, Vec<u8>) {
    let key = rcgen::KeyPair::generate().unwrap();
    let cert = rcgen::CertificateParams::new(vec![name.to_string()])
        .unwrap()
        .self_signed(&key)
        .unwrap();
    (
        pem_block("CERTIFICATE", cert.der()),
        pem_block("PRIVATE KEY", &key.serialize_der()),
    )
}

#[cfg(test)]
fn pem_block(label: &str, der: &[u8]) -> Vec<u8> {
    use base64::Engine;
    format!(
        "-----BEGIN {label}-----\n{}\n-----END {label}-----\n",
        base64::engine::general_purpose::STANDARD.encode(der)
    )
    .into_bytes()
}

#[cfg(test)]
mod tests {
    use super::*;

    const STATUS: &str = r#"{"Self":{"DNSName":"node.example.ts.net."}}"#;
    const WHOIS_USER: &str = r#"{"Node":{"Name":"node.example.ts.net.","StableID":"n1","Tags":[]},"UserProfile":{"LoginName":"User@Example.com"}}"#;
    const WHOIS_TAGGED: &str = r#"{"Node":{"Name":"box.example.ts.net.","StableID":"n2","Tags":["tag:example"]},"UserProfile":{"LoginName":"tagged-devices"}}"#;

    fn cfg(users: &[&str], tags: &[&str], mode: WhoIsMode) -> Config {
        Config {
            port: DEFAULT_PORT,
            mode,
            require_users: users.iter().map(|s| s.to_string()).collect(),
            require_tags: tags.iter().map(|s| s.to_string()).collect(),
        }
    }

    #[test]
    fn config_defaults_to_off_and_audit_and_accepts_enforce() {
        assert_eq!(Config::from_values(None, None, None, None, None), Ok(None));
        let c = Config::from_values(
            Some("1"),
            None,
            None,
            Some("User@Example.com"),
            Some("tag:example"),
        )
        .unwrap()
        .unwrap();
        assert_eq!(c.port, DEFAULT_PORT);
        assert_eq!(c.mode, WhoIsMode::Audit);
        assert!(Config::from_values(Some("1"), None, Some("enforce"), None, None).is_err());
        let enforced_user = Config::from_values(
            Some("1"),
            None,
            Some("enforce"),
            Some("User@Example.com"),
            None,
        )
        .unwrap()
        .unwrap();
        assert_eq!(enforced_user.mode, WhoIsMode::Enforce);
        let enforced_tag =
            Config::from_values(Some("1"), None, Some("enforce"), None, Some("tag:example"))
                .unwrap()
                .unwrap();
        assert_eq!(enforced_tag.mode, WhoIsMode::Enforce);
        assert_eq!(WHOIS_TTL, Duration::from_secs(5));
        assert_eq!(c.require_users, ["user@example.com"]);
        assert_eq!(c.require_tags, ["tag:example"]);
        assert!(Config::from_values(Some("1"), Some("0"), None, None, None).is_err());
        assert!(Config::from_values(Some("1"), None, Some("invalid"), None, None).is_err());
    }

    #[test]
    fn tailnet_address_is_restricted_to_cgnat() {
        assert!(is_tailnet_ipv4(Ipv4Addr::new(100, 64, 0, 7)));
        let upper: Ipv4Addr = format!("100.{}.255.1", 127).parse().unwrap();
        assert!(is_tailnet_ipv4(upper));
        for ip in ["100.128.0.1", "192.0.2.5", "0.0.0.0", "127.0.0.1"] {
            assert!(!is_tailnet_ipv4(ip.parse().unwrap()));
        }
    }

    #[test]
    fn fqdn_is_validated_before_it_becomes_a_file_name() {
        assert_eq!(fqdn_from_status(STATUS), Ok("node.example.ts.net".into()));
        assert!(fqdn_from_status(r#"{"Self":{"DNSName":"../x"}}"#).is_err());
        assert!(valid_fqdn("node.example.ts.net"));
        assert!(!valid_fqdn("bad/../name"));
    }

    #[test]
    fn whois_identity_treats_tagged_nodes_as_machine_principals() {
        let user = parse_whois(WHOIS_USER).unwrap();
        assert_eq!(user.node, "node");
        assert_eq!(user.node_id.as_deref(), Some("n1"));
        assert_eq!(user.user.as_deref(), Some("user@example.com"));
        let tagged = parse_whois(WHOIS_TAGGED).unwrap();
        assert_eq!(tagged.user, None);
        assert_eq!(tagged.tags, ["tag:example"]);
    }

    #[test]
    fn binding_is_user_or_tag_and_open_when_unconfigured() {
        let user = parse_whois(WHOIS_USER).unwrap();
        let tagged = parse_whois(WHOIS_TAGGED).unwrap();
        assert_eq!(
            binding_decision(Some(&user), &cfg(&[], &[], WhoIsMode::Enforce)),
            (true, "no-binding")
        );
        assert_eq!(
            binding_decision(
                Some(&user),
                &cfg(&["user@example.com"], &[], WhoIsMode::Enforce)
            ),
            (true, "user-matched")
        );
        assert_eq!(
            binding_decision(
                Some(&tagged),
                &cfg(&["user@example.com"], &[], WhoIsMode::Enforce)
            ),
            (false, "tagged-node-no-user")
        );
        assert_eq!(
            binding_decision(
                Some(&tagged),
                &cfg(&[], &["tag:example"], WhoIsMode::Enforce)
            ),
            (true, "tag-matched")
        );
        assert_eq!(
            binding_decision(None, &cfg(&["user@example.com"], &[], WhoIsMode::Enforce)),
            (false, "no-whois")
        );
    }

    #[test]
    fn audit_record_carries_identity_decision_and_enforcement_shape() {
        let id = parse_whois(WHOIS_USER).unwrap();
        let cfg = cfg(&["user@example.com"], &[], WhoIsMode::Enforce);
        let (line, record) = audit_record("100.64.0.2:1234", Some(&id), &cfg, true, "allow", 42);
        assert!(line.contains("node=node"));
        assert!(line.contains("user=user@example.com"));
        assert!(line.contains("would=allow auth=allow"));
        assert_eq!(record["event"], "direct_bind_whois");
        assert_eq!(record["node_id"], "n1");
        assert_eq!(record["would"], "allow");
        assert_eq!(record["auth"], "allow");
        assert_eq!(record["reason"], "user-matched");
        assert_eq!(record["enforced"], true);
        assert_eq!(record["served"], "allow");
        assert_eq!(record["ts_epoch_secs"], 42);
    }

    #[test]
    fn cert_issue_installs_private_files_and_failed_reissue_keeps_live_pair() {
        let root = std::env::temp_dir().join(format!("direct-bind-test-{}", std::process::id()));
        let dir = root.join("certs");
        let _ = fs::remove_dir_all(&root);
        let pem = self_signed_pem("node.example.ts.net");
        let cli = {
            let pem = pem.clone();
            move |args: &[&str], _: Duration| -> Result<String, String> {
                let crt = args[args.iter().position(|a| *a == "--cert-file").unwrap() + 1];
                let key = args[args.iter().position(|a| *a == "--key-file").unwrap() + 1];
                assert!(args.iter().any(|a| *a == "--min-validity=720h"));
                fs::write(crt, &pem.0).unwrap();
                fs::write(key, &pem.1).unwrap();
                Ok(String::new())
            }
        };
        let fqdn = "node.example.ts.net";
        assert_eq!(issue_or_renew(&cli, &dir, fqdn), Ok(true));
        let (crt, key) = cert_paths(&dir, fqdn);
        for path in [&dir, &crt, &key] {
            let mode = fs::metadata(path).unwrap().permissions().mode() & 0o777;
            if path == &dir {
                assert_eq!(mode, 0o700);
            } else {
                assert_eq!(mode, 0o600);
            }
        }
        assert_eq!(issue_or_renew(&cli, &dir, fqdn), Ok(false));
        let before = fs::read(&crt).unwrap();
        let bad = |_: &[&str], _: Duration| -> Result<String, String> { Err("boom".into()) };
        assert!(issue_or_renew(&bad, &dir, fqdn).is_err());
        assert_eq!(fs::read(&crt).unwrap(), before);
        let _ = load_server_config(&dir, fqdn).unwrap();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn whois_caches_failed_lookups_for_negative_ttl() {
        let calls = Arc::new(AtomicUsize::new(0));
        let cli: Arc<CliFn> = {
            let calls = Arc::clone(&calls);
            Arc::new(move |_: &[&str], _: Duration| {
                calls.fetch_add(1, Ordering::SeqCst);
                Err("tailscaled unavailable".into())
            })
        };
        let whois = WhoIs::with_limits(cli, Duration::from_secs(5), Duration::from_millis(60), 4);
        let ip = IpAddr::V4(Ipv4Addr::new(100, 64, 0, 9));
        assert!(whois.lookup_cached(ip).is_none());
        assert!(whois.lookup(ip).is_none());
        assert!(whois.lookup(ip).is_none());
        assert!(whois.lookup(ip).is_none());
        assert_eq!(calls.load(Ordering::SeqCst), 1);

        thread::sleep(Duration::from_millis(80));
        assert!(whois.lookup(ip).is_none());
        assert_eq!(calls.load(Ordering::SeqCst), 2);
    }

    #[test]
    fn whois_caps_concurrent_inflight_lookups() {
        let active = Arc::new(AtomicUsize::new(0));
        let peak = Arc::new(AtomicUsize::new(0));
        let calls = Arc::new(AtomicUsize::new(0));
        let (tx, rx) = std::sync::mpsc::channel::<()>();
        let rx = Arc::new(Mutex::new(rx));
        let entered = Arc::new(std::sync::Barrier::new(3));
        let cli: Arc<CliFn> = {
            let active = Arc::clone(&active);
            let peak = Arc::clone(&peak);
            let calls = Arc::clone(&calls);
            let rx = Arc::clone(&rx);
            let entered = Arc::clone(&entered);
            Arc::new(move |_: &[&str], _: Duration| {
                calls.fetch_add(1, Ordering::SeqCst);
                let cur = active.fetch_add(1, Ordering::SeqCst) + 1;
                peak.fetch_max(cur, Ordering::SeqCst);
                entered.wait();
                let _ = rx.lock().unwrap().recv();
                active.fetch_sub(1, Ordering::SeqCst);
                Ok(WHOIS_USER.to_string())
            })
        };
        let whois = Arc::new(WhoIs::with_limits(
            cli,
            Duration::from_secs(5),
            Duration::from_secs(2),
            2,
        ));
        let mut blocked = Vec::new();
        for i in 1..=2u8 {
            let w = Arc::clone(&whois);
            blocked.push(thread::spawn(move || {
                w.lookup(IpAddr::V4(Ipv4Addr::new(100, 64, 0, i)))
            }));
        }
        entered.wait();
        assert!(whois
            .lookup(IpAddr::V4(Ipv4Addr::new(100, 64, 0, 99)))
            .is_none());
        assert_eq!(peak.load(Ordering::SeqCst), 2);
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        tx.send(()).unwrap();
        tx.send(()).unwrap();
        for h in blocked {
            assert!(h.join().unwrap().is_some());
        }
    }

    #[test]
    fn preauth_audit_limiter_bounds_burst_per_window() {
        let limiter = PreAuthAuditLimiter::with_limits(3, Duration::from_secs(60));
        let ip = IpAddr::V4(Ipv4Addr::new(100, 64, 0, 10));
        let other = IpAddr::V4(Ipv4Addr::new(100, 64, 0, 11));
        assert!(limiter.allow(ip));
        assert!(limiter.allow(ip));
        assert!(limiter.allow(ip));
        assert!(!limiter.allow(ip));
        assert!(limiter.allow(other));
    }

    #[test]
    fn preauth_audit_limiter_evicts_expired_then_oldest_without_clearing_table() {
        // 1. Active peer windows: hitting cap evicts only the oldest entry, keeping newer peer blocked.
        let active_cap = PreAuthAuditLimiter::with_cap(1, Duration::from_secs(60), 2);
        let peer_a = IpAddr::V4(Ipv4Addr::new(198, 51, 100, 1));
        let peer_b = IpAddr::V4(Ipv4Addr::new(198, 51, 100, 2));
        let peer_c = IpAddr::V4(Ipv4Addr::new(198, 51, 100, 3));
        assert!(active_cap.allow(peer_a));
        assert!(!active_cap.allow(peer_a));
        thread::sleep(Duration::from_millis(2));
        assert!(active_cap.allow(peer_b));
        assert!(!active_cap.allow(peer_b));

        assert!(active_cap.allow(peer_c));
        assert_eq!(active_cap.peers.lock().unwrap().len(), 2);
        assert!(
            !active_cap.allow(peer_b),
            "peer_b budget must remain exhausted when peer_c arrives"
        );

        // 2. Expired window gets reclaimed before active peers.
        let expiring = PreAuthAuditLimiter::with_cap(1, Duration::from_millis(20), 2);
        assert!(expiring.allow(peer_a));
        thread::sleep(Duration::from_millis(30));
        assert!(expiring.allow(peer_b));
        assert!(!expiring.allow(peer_b));
        assert!(expiring.allow(peer_c));
        let guard = expiring.peers.lock().unwrap();
        assert_eq!(guard.len(), 2);
        assert!(!guard.contains_key(&peer_a));
        assert!(guard.contains_key(&peer_b));
        assert!(guard.contains_key(&peer_c));
        drop(guard);
        assert!(!expiring.allow(peer_b));
    }
}
