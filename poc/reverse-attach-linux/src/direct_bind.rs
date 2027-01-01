//! Direct-bind standalone access (openab-computer#257).
//!
//! The Linux daemon is direct-only: it binds the node's tailnet IPv4 address, terminates TLS
//! in-process with a certificate obtained through `tailscale cert`, and resolves each caller
//! first-hand with `tailscale whois`.
//!
//! The CLI is behind [`CliFn`] so tests never touch the host's Tailscale state.

use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr};
use std::os::unix::fs::{symlink, DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::ServerConfig;
use serde_json::{json, Value};

/// The public port used when `MCP_DIRECT_BIND_PORT` is unset. Converged on `:8444` (legacy
/// `tailscale serve` port; installers remove any stale `serve :8444` mapping before starting).
pub(crate) const DEFAULT_PORT: u16 = 8444;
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

/// A tag-based allow-list entry: unbound (`tag:computer`) or bound to a specific node ID or node name
/// (`tag:computer@nExampleNode123` or `tag:computer@workstation`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct TagRule {
    /// Lowercased Tailscale tag, always starting with `"tag:"`.
    pub(crate) tag: String,
    /// Optional bound node identifier (node ID matched exact after trim, or first DNS label matched case-insensitively).
    pub(crate) node: Option<String>,
}

impl TagRule {
    /// Parses `<tag>`, `<tag>@<node>`, `<tag>@id:<node-id>`, or `<tag>@name:<node-name>`.
    /// Prefixes `id:` and `name:` are matched in lowercase only (uppercase `ID:` / `NAME:` are treated
    /// as legacy unprefixed values). Name matching uses ASCII case-insensitive folding
    /// (`eq_ignore_ascii_case`); Swift uses Unicode `lowercased()`, so outcomes agree for ASCII DNS labels.
    /// Rejects blank tags, missing `tag:` prefix or empty suffix, whitespace in either part,
    /// empty node after `@` / `id:` / `name:`, or multiple `@`.
    pub(crate) fn parse(raw: &str) -> Result<TagRule, String> {
        let trimmed = raw.trim();
        if trimmed.is_empty() || trimmed.chars().any(char::is_whitespace) {
            return Err(format!(
                "invalid MCP_REQUIRE_TAG entry {raw:?}: expected tag:<name> or tag:<name>@<node>"
            ));
        }
        let mut parts = trimmed.split('@');
        let tag = parts.next().unwrap_or("").to_lowercase();
        let node_part = parts.next();
        if parts.next().is_some() {
            return Err(format!(
                "invalid MCP_REQUIRE_TAG entry {raw:?}: expected at most one '@'"
            ));
        }
        if !tag.starts_with("tag:") || tag.len() <= 4 {
            return Err(format!(
                "invalid MCP_REQUIRE_TAG entry {raw:?}: tag must start with 'tag:' and have a non-empty name"
            ));
        }
        let node = match node_part {
            None => None,
            Some("") => {
                return Err(format!(
                    "invalid MCP_REQUIRE_TAG entry {raw:?}: node binding after '@' cannot be empty"
                ))
            }
            Some(n) => {
                if let Some(id_val) = n.strip_prefix("id:") {
                    if id_val.is_empty() {
                        return Err(format!(
                            "invalid MCP_REQUIRE_TAG entry {raw:?}: node ID after 'id:' cannot be empty"
                        ));
                    }
                } else if let Some(name_val) = n.strip_prefix("name:") {
                    if name_val.is_empty() {
                        return Err(format!(
                            "invalid MCP_REQUIRE_TAG entry {raw:?}: node name after 'name:' cannot be empty"
                        ));
                    }
                }
                Some(n.to_string())
            }
        };
        Ok(TagRule { tag, node })
    }

    pub(crate) fn matches_node(&self, id: &Identity) -> bool {
        let Some(bound) = &self.node else {
            return true;
        };
        if let Some(target) = bound.strip_prefix("id:") {
            return !target.is_empty() && id.node_id.as_deref() == Some(target);
        }
        if let Some(target) = bound.strip_prefix("name:") {
            return !target.is_empty() && id.node.eq_ignore_ascii_case(target);
        }
        if id.node_id.as_deref() == Some(bound.as_str()) {
            return true;
        }
        id.node.eq_ignore_ascii_case(bound)
    }
}

/// Detailed WhoIs binding evaluation result carrying which kind of allow-list entry matched.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct BindingEvaluation {
    pub(crate) allowed: bool,
    pub(crate) reason: &'static str,
    /// `"login"`, `"tag"`, `"tag+node"`, or `None` when denied / no binding configured.
    pub(crate) match_kind: Option<&'static str>,
    /// Matched tag when `match_kind` is `"tag"` or `"tag+node"`.
    pub(crate) matched_tag: Option<String>,
    /// Configured bound node when `match_kind` is `"tag+node"`.
    pub(crate) matched_node: Option<String>,
}

impl BindingEvaluation {
    fn allow(
        reason: &'static str,
        match_kind: Option<&'static str>,
        matched_tag: Option<String>,
        matched_node: Option<String>,
    ) -> Self {
        Self {
            allowed: true,
            reason,
            match_kind,
            matched_tag,
            matched_node,
        }
    }

    fn deny(reason: &'static str) -> Self {
        Self {
            allowed: false,
            reason,
            match_kind: None,
            matched_tag: None,
            matched_node: None,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Config {
    pub(crate) port: u16,
    pub(crate) mode: WhoIsMode,
    /// Lowercased logins allowed by first-hand WhoIs (`MCP_REQUIRE_USER`).
    pub(crate) require_users: Vec<String>,
    /// Pre-parsed tag rules (unbound `tag:name` or node-bound `tag:name@node`) allowed by first-hand WhoIs (`MCP_REQUIRE_TAG`).
    pub(crate) require_tags: Vec<TagRule>,
}

impl Config {
    pub(crate) fn from_env() -> Result<Config, String> {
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
    ) -> Result<Config, String> {
        match on.map(str::trim) {
            None | Some("") | Some("1") => {}
            Some(v) if v.eq_ignore_ascii_case("true") => {}
            Some(v) => {
                return Err(format!(
                    "MCP_DIRECT_BIND={v} is not supported: this daemon is direct-only (loopback listener removed)"
                ));
            }
        }
        let port = match port {
            None | Some("") => DEFAULT_PORT,
            Some(p) => parse_port(p)?,
        };
        let mode = match mode.unwrap_or("enforce") {
            "audit" => WhoIsMode::Audit,
            "enforce" => WhoIsMode::Enforce,
            other => {
                return Err(format!(
                    "MCP_WHOIS_MODE must be audit or enforce, got {other:?}"
                ))
            }
        };
        let require_users = comma_list(users, true);
        let require_tags: Vec<TagRule> = comma_list(tags, false)
            .into_iter()
            .map(|raw| TagRule::parse(&raw))
            .collect::<Result<Vec<_>, _>>()?;
        if mode == WhoIsMode::Enforce && require_users.is_empty() && require_tags.is_empty() {
            return Err(
                "MCP_WHOIS_MODE=enforce requires MCP_REQUIRE_USER or MCP_REQUIRE_TAG".to_string(),
            );
        }
        Ok(Config {
            port,
            mode,
            require_users,
            require_tags,
        })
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

fn pair_paths(base: &Path, fqdn: &str) -> (PathBuf, PathBuf) {
    (
        base.join(format!("{fqdn}.crt")),
        base.join(format!("{fqdn}.key")),
    )
}

fn resolve_current_dir(dir: &Path) -> Option<PathBuf> {
    let target = fs::read_link(dir.join("current")).ok()?;
    let resolved = if target.is_absolute() {
        target
    } else {
        dir.join(target)
    };
    resolved.is_dir().then_some(resolved)
}

fn selected_generation_name(dir: &Path) -> Option<String> {
    let target = fs::read_link(dir.join("current")).ok()?;
    let is_gen = target
        .parent()
        .and_then(|p| p.file_name())
        .is_some_and(|n| n == "generations");
    if !is_gen {
        return None;
    }
    target.file_name()?.to_str().map(str::to_string)
}

pub(crate) fn cert_paths(dir: &Path, fqdn: &str) -> (PathBuf, PathBuf) {
    match resolve_current_dir(dir) {
        Some(gen_dir) => pair_paths(&gen_dir, fqdn),
        None => pair_paths(dir, fqdn),
    }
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

static GEN_SEQ: AtomicU64 = AtomicU64::new(0);

fn next_generation_name() -> String {
    let millis = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    let seq = GEN_SEQ.fetch_add(1, Ordering::Relaxed);
    format!("gen-{millis}-{}-{seq}", std::process::id())
}

fn acquire_cert_lock(dir: &Path) -> Result<fs::File, String> {
    let lock_path = dir.join(".renew.lock");
    let file = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(&lock_path)
        .map_err(|e| format!("open certificate lock: {e}"))?;
    set_private(&lock_path)?;
    loop {
        match rustix::fs::flock(&file, rustix::fs::FlockOperation::LockExclusive) {
            Ok(()) => return Ok(file),
            Err(rustix::io::Errno::INTR) => continue,
            Err(e) => return Err(format!("lock certificate directory: {e}")),
        }
    }
}

fn sync_path(path: &Path, label: &str) -> Result<(), String> {
    fs::File::open(path)
        .and_then(|f| f.sync_all())
        .map_err(|e| format!("sync {label}: {e}"))
}

fn write_private_marker(path: &Path, content: &[u8]) -> Result<(), String> {
    let mut file = fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| format!("write {}: {e}", path.display()))?;
    set_private(path)?;
    file.write_all(content)
        .and_then(|()| file.sync_all())
        .map_err(|e| format!("sync {}: {e}", path.display()))
}

fn build_server_config(crt: &[u8], key: &[u8]) -> Result<Arc<ServerConfig>, String> {
    let (certs, key) = load_pem(crt, key)?;
    let cfg = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| format!("TLS server config: {e}"))?;
    Ok(Arc::new(cfg))
}

fn publish_generation(dir: &Path, gen_name: &str, fqdn: &str) -> Result<(), String> {
    let gens_dir = dir.join("generations");
    let gen_dir = gens_dir.join(gen_name);
    let (crt, key) = pair_paths(&gen_dir, fqdn);
    sync_path(&crt, "certificate file")?;
    sync_path(&key, "key file")?;
    sync_path(&gen_dir, "generation directory")?;
    sync_path(&gens_dir, "generations directory")?;
    let tmp_link = dir.join(format!(".current.tmp.{gen_name}"));
    let _ = fs::remove_file(&tmp_link);
    let target = Path::new("generations").join(gen_name);
    symlink(&target, &tmp_link).map_err(|e| format!("stage generation symlink: {e}"))?;
    // Ensure `generations/`, `.publish.pending`, and the staged symlink are durable in `dir` before
    // moving `current` onto `generations/<gen_name>`.
    if let Err(e) = sync_path(dir, "certificate directory before rename") {
        let _ = fs::remove_file(&tmp_link);
        return Err(e);
    }
    if let Err(e) = fs::rename(&tmp_link, dir.join("current")) {
        let _ = fs::remove_file(&tmp_link);
        return Err(format!("publish certificate generation: {e}"));
    }
    sync_path(dir, "certificate directory")?;
    Ok(())
}

fn prune_old_generations(dir: &Path, gens_dir: &Path, keep: &str, prev_keep: Option<&str>) {
    let live_keep = selected_generation_name(dir);
    let Ok(entries) = fs::read_dir(gens_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let name_str = name.to_str();
        if name_str == Some(keep)
            || (live_keep.is_some() && name_str == live_keep.as_deref())
            || (prev_keep.is_some() && name_str == prev_keep)
        {
            continue;
        }
        let _ = fs::remove_dir_all(entry.path());
    }
}

/// Runs `tailscale cert` under an exclusive cross-process flock into a new `generations/<gen>`
/// directory, validates the staged bytes by constructing a complete `ServerConfig`, persists the
/// files and parent directories via an ordered fsync durability chain (`generations/` creation sync
/// on `dir` -> cert/key files -> generation dir -> `generations/` -> `dir` pre-rename sync -> atomic
/// `current` symlink rename -> `dir` post-rename sync, failing publication on any sync error), and
/// retains an unresolved `.publish.pending` marker across post-rename failures so subsequent renewals
/// never silently short-circuit past a failed durability sync. Prunes older generations only after a
/// successful changed publication while keeping the selected generation and the immediate previous
/// generation so concurrent readers resolving `current` within that one-previous-generation retention
/// window finish cleanly without `ENOENT`.
pub(crate) fn issue_or_renew(cli: &CliFn, dir: &Path, fqdn: &str) -> Result<bool, String> {
    issue_or_renew_with_publisher(cli, dir, fqdn, publish_generation)
}

fn issue_or_renew_with_publisher<F>(
    cli: &CliFn,
    dir: &Path,
    fqdn: &str,
    publish: F,
) -> Result<bool, String>
where
    F: FnOnce(&Path, &str, &str) -> Result<(), String>,
{
    if !valid_fqdn(fqdn) {
        return Err("invalid certificate FQDN".to_string());
    }
    ensure_private_dir(dir)?;
    let _lock = acquire_cert_lock(dir)?;
    let gens_dir = dir.join("generations");
    let gens_dir_created = !gens_dir.exists();
    ensure_private_dir(&gens_dir)?;
    if gens_dir_created {
        sync_path(dir, "certificate directory")?;
    }
    let pending_path = dir.join(".publish.pending");
    let had_pending = pending_path.exists();
    let gen_name = next_generation_name();
    let gen_dir = gens_dir.join(&gen_name);
    ensure_private_dir(&gen_dir)?;
    let (stage_crt, stage_key) = pair_paths(&gen_dir, fqdn);
    let prev_gen = selected_generation_name(dir);
    let live_dir = resolve_current_dir(dir);
    let has_current = live_dir.is_some();
    let (live_crt, live_key) = match &live_dir {
        Some(d) => pair_paths(d, fqdn),
        None => pair_paths(dir, fqdn),
    };
    let outcome = issue_into(cli, &stage_crt, &stage_key, fqdn).and_then(|(crt, key)| {
        let changed = !has_current
            || fs::read(&live_crt).ok().as_deref() != Some(&crt[..])
            || fs::read(&live_key).ok().as_deref() != Some(&key[..]);
        if !changed && !had_pending {
            return Ok(false);
        }
        write_private_marker(&pending_path, gen_name.as_bytes())?;
        publish(dir, &gen_name, fqdn)?;
        Ok(true)
    });
    match outcome {
        Ok(true) => {
            let _ = fs::remove_file(&pending_path);
            prune_old_generations(dir, &gens_dir, &gen_name, prev_gen.as_deref());
            Ok(true)
        }
        Ok(false) => {
            let _ = fs::remove_dir_all(&gen_dir);
            Ok(false)
        }
        Err(e) => {
            let published_this_gen =
                selected_generation_name(dir).as_deref() == Some(gen_name.as_str());
            if !published_this_gen {
                let _ = fs::remove_dir_all(&gen_dir);
                if !had_pending {
                    let _ = fs::remove_file(&pending_path);
                }
            }
            Err(e)
        }
    }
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
    let _ = build_server_config(&crt_bytes, &key_bytes)?;
    Ok((crt_bytes, key_bytes))
}

pub(crate) fn load_server_config(dir: &Path, fqdn: &str) -> Result<Arc<ServerConfig>, String> {
    load_server_config_with_hook(dir, fqdn, || {})
}

fn load_server_config_with_hook<F>(
    dir: &Path,
    fqdn: &str,
    between_reads: F,
) -> Result<Arc<ServerConfig>, String>
where
    F: FnOnce(),
{
    let (crt, key) = cert_paths(dir, fqdn);
    let crt = fs::read(&crt).map_err(|e| format!("read certificate: {e}"))?;
    between_reads();
    let key = fs::read(&key).map_err(|e| format!("read key: {e}"))?;
    build_server_config(&crt, &key)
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
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let raw_tags = v.pointer("/Node/Tags").and_then(Value::as_array);
    let has_raw_tags = raw_tags.is_some_and(|a| !a.is_empty());
    let tags: Vec<String> = raw_tags
        .map(|tags| {
            tags.iter()
                .filter_map(|t| t.as_str().map(|s| s.to_lowercase()))
                .collect()
        })
        .unwrap_or_default();
    // A tagged machine is a machine principal, not the user profile Tailscale may still expose.
    let user = if !has_raw_tags && tags.is_empty() {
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

/// Detailed first-hand binding evaluation. With no user/tag binding configured there is nothing to
/// enforce; the bearer token remains the door. Pure either-match: matching ANY user login OR ANY
/// tag rule (bound or unbound) allows the caller. When both a bound and an unbound entry match the
/// same caller tag, the more specific `tag+node` match is reported.
pub(crate) fn evaluate_binding(id: Option<&Identity>, cfg: &Config) -> BindingEvaluation {
    if cfg.require_users.is_empty() && cfg.require_tags.is_empty() {
        return BindingEvaluation::allow("no-binding", None, None, None);
    }
    let Some(id) = id else {
        return BindingEvaluation::deny("no-whois");
    };
    if let Some(user) = &id.user {
        if cfg.require_users.iter().any(|u| u == user) {
            return BindingEvaluation::allow("user-matched", Some("login"), None, None);
        }
    }
    if !id.tags.is_empty() && !cfg.require_tags.is_empty() {
        let mut saw_bound_mismatch = false;
        for raw_tag in &id.tags {
            let caller_tag = raw_tag.to_lowercase();
            let bound: Vec<&TagRule> = cfg
                .require_tags
                .iter()
                .filter(|r| r.tag == caller_tag && r.node.is_some())
                .collect();
            if let Some(hit) = bound.iter().find(|r| r.matches_node(id)) {
                return BindingEvaluation::allow(
                    "tag-node-matched",
                    Some("tag+node"),
                    Some(hit.tag.clone()),
                    hit.node.clone(),
                );
            }
            if cfg
                .require_tags
                .iter()
                .any(|r| r.tag == caller_tag && r.node.is_none())
            {
                return BindingEvaluation::allow(
                    "tag-matched",
                    Some("tag"),
                    Some(caller_tag),
                    None,
                );
            }
            if !bound.is_empty() {
                saw_bound_mismatch = true;
            }
        }
        if saw_bound_mismatch {
            return BindingEvaluation::deny("tag-node-mismatch");
        }
        if id.user.is_none() {
            return BindingEvaluation::deny("tag-not-in-allow-list");
        }
    }
    if id.user.is_none() {
        return BindingEvaluation::deny("tagged-node-no-user");
    }
    BindingEvaluation::deny("login-not-in-allow-list")
}

/// The first-hand binding decision `(allowed, reason)`.
pub(crate) fn binding_decision(id: Option<&Identity>, cfg: &Config) -> (bool, &'static str) {
    let eval = evaluate_binding(id, cfg);
    (eval.allowed, eval.reason)
}

struct InflightGuard<'a>(&'a AtomicUsize);

impl Drop for InflightGuard<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

struct InflightEntry {
    state: Mutex<Option<Option<Identity>>>,
    cv: Condvar,
}

impl InflightEntry {
    fn new() -> Self {
        Self {
            state: Mutex::new(None),
            cv: Condvar::new(),
        }
    }

    fn wait(&self) -> Option<Identity> {
        let mut g = self.state.lock().unwrap_or_else(|p| p.into_inner());
        while g.is_none() {
            g = self.cv.wait(g).unwrap_or_else(|p| p.into_inner());
        }
        g.as_ref().and_then(|res| res.clone())
    }

    fn finish(&self, result: Option<Identity>) {
        let mut g = self.state.lock().unwrap_or_else(|p| p.into_inner());
        *g = Some(result);
        self.cv.notify_all();
    }
}

/// Ensures an in-flight leader entry is always removed and waiters notified even on early return or panic.
struct LeaderGuard<'a> {
    inflight_ips: &'a Mutex<HashMap<IpAddr, Arc<InflightEntry>>>,
    ip: IpAddr,
    entry: Arc<InflightEntry>,
    completed: bool,
}

impl LeaderGuard<'_> {
    fn complete(mut self, result: Option<Identity>) {
        self.completed = true;
        {
            let mut map = self.inflight_ips.lock().unwrap_or_else(|p| p.into_inner());
            map.remove(&self.ip);
        }
        self.entry.finish(result);
    }
}

impl Drop for LeaderGuard<'_> {
    fn drop(&mut self) {
        if !self.completed {
            {
                let mut map = self.inflight_ips.lock().unwrap_or_else(|p| p.into_inner());
                map.remove(&self.ip);
            }
            self.entry.finish(None);
        }
    }
}

/// Bounded lookup cache for positive and failed WhoIs lookups, with per-IP in-flight coalescing
/// and an overall in-flight concurrency cap.
pub(crate) struct WhoIs {
    cli: Arc<CliFn>,
    cache: Mutex<HashMap<IpAddr, (Instant, Option<Identity>)>>,
    inflight_ips: Mutex<HashMap<IpAddr, Arc<InflightEntry>>>,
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
            inflight_ips: Mutex::new(HashMap::new()),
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
            inflight_ips: Mutex::new(HashMap::new()),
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

    fn cached_entry(&self, ip: IpAddr) -> Option<Option<Identity>> {
        let cache = self.cache.lock().unwrap_or_else(|p| p.into_inner());
        let (at, entry) = cache.get(&ip)?;
        match entry {
            Some(id) if at.elapsed() < self.positive_ttl => Some(Some(id.clone())),
            None if at.elapsed() < self.negative_ttl => Some(None),
            _ => None,
        }
    }

    pub(crate) fn lookup(&self, ip: IpAddr) -> Option<Identity> {
        if let Some(hit) = self.cached_entry(ip) {
            return hit;
        }
        let entry = {
            let mut inflight_ips = self.inflight_ips.lock().unwrap_or_else(|p| p.into_inner());
            if let Some(existing) = inflight_ips.get(&ip).cloned() {
                drop(inflight_ips);
                return existing.wait();
            }
            // Re-check the cache under `inflight_ips` so a miss just populated by a finishing
            // leader is served from cache instead of starting a redundant lookup.
            if let Some(hit) = self.cached_entry(ip) {
                return hit;
            }
            let entry = Arc::new(InflightEntry::new());
            inflight_ips.insert(ip, Arc::clone(&entry));
            entry
        };
        let leader = LeaderGuard {
            inflight_ips: &self.inflight_ips,
            ip,
            entry,
            completed: false,
        };
        let mut cur = self.inflight.load(Ordering::Acquire);
        loop {
            if cur >= self.max_inflight {
                leader.complete(None);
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
        {
            let mut cache = self.cache.lock().unwrap_or_else(|p| p.into_inner());
            if cache.len() >= WHOIS_CACHE_CAP {
                cache.clear();
            }
            cache.insert(ip, (Instant::now(), id.clone()));
        }
        leader.complete(id.clone());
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
    let eval = evaluate_binding(id, cfg);
    let would = if eval.allowed { "allow" } else { "deny" };
    let reason = eval.reason;
    let auth = auth_label;
    let enforced = cfg.mode == WhoIsMode::Enforce;
    let node = id.map(|i| i.node.as_str()).unwrap_or("-");
    let user = id.and_then(|i| i.user.as_deref()).unwrap_or("-");
    let tags = id
        .filter(|i| !i.tags.is_empty())
        .map(|i| i.tags.join(","))
        .unwrap_or_else(|| "-".to_string());
    let final_decision = if served { "allow" } else { "deny" };
    let mut extras = String::new();
    if let Some(kind) = eval.match_kind {
        extras.push_str(&format!(" match_kind={kind}"));
    }
    if let Some(tag) = &eval.matched_tag {
        extras.push_str(&format!(" matched_tag={tag}"));
    }
    if let Some(bound_node) = &eval.matched_node {
        extras.push_str(&format!(" matched_node={bound_node}"));
    }
    let line = format!(
        "direct-bind whois: peer={peer} node={node} user={user} tags={tags} decision={final_decision} would={would} auth={auth} reason={reason}{extras} enforced={enforced} served={final_decision}"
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
        "match_kind": eval.match_kind,
        "matched_tag": eval.matched_tag,
        "matched_node": eval.matched_node,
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
            require_tags: tags
                .iter()
                .map(|s| TagRule::parse(s).expect("valid tag rule in test"))
                .collect(),
        }
    }

    #[test]
    fn config_defaults_to_direct_and_enforce_and_accepts_audit() {
        assert_eq!(
            Config::from_values(None, None, None, None, None),
            Err("MCP_WHOIS_MODE=enforce requires MCP_REQUIRE_USER or MCP_REQUIRE_TAG".to_string())
        );
        let c = Config::from_values(None, None, None, Some("user@example.com"), None).unwrap();
        assert_eq!(c.port, DEFAULT_PORT);
        assert_eq!(c.mode, WhoIsMode::Enforce);
        let audit_opt_in = Config::from_values(None, None, Some("audit"), None, None).unwrap();
        assert_eq!(audit_opt_in.port, DEFAULT_PORT);
        assert_eq!(audit_opt_in.mode, WhoIsMode::Audit);
        assert!(
            Config::from_values(Some("0"), None, None, Some("user@example.com"), None).is_err()
        );
        assert!(
            Config::from_values(Some("false"), None, None, Some("user@example.com"), None).is_err()
        );
        assert!(
            Config::from_values(Some("off"), None, None, Some("user@example.com"), None).is_err()
        );
        assert_eq!(
            Config::from_values(Some("TRUE"), None, None, Some("user@example.com"), None)
                .unwrap()
                .port,
            DEFAULT_PORT
        );
        assert_eq!(
            Config::from_values(Some(" 1 "), None, None, Some("user@example.com"), None)
                .unwrap()
                .port,
            DEFAULT_PORT
        );
        let c = Config::from_values(
            Some("1"),
            None,
            None,
            Some("User@Example.com"),
            Some("tag:example"),
        )
        .unwrap();
        assert_eq!(c.port, DEFAULT_PORT);
        assert_eq!(c.mode, WhoIsMode::Enforce);
        assert!(Config::from_values(Some("1"), None, Some("enforce"), None, None).is_err());
        let enforced_user = Config::from_values(
            Some("1"),
            None,
            Some("enforce"),
            Some("User@Example.com"),
            None,
        )
        .unwrap();
        assert_eq!(enforced_user.mode, WhoIsMode::Enforce);
        let enforced_tag =
            Config::from_values(Some("1"), None, Some("enforce"), None, Some("tag:example"))
                .unwrap();
        assert_eq!(enforced_tag.mode, WhoIsMode::Enforce);
        assert_eq!(WHOIS_TTL, Duration::from_secs(5));
        assert_eq!(c.require_users, ["user@example.com"]);
        assert_eq!(c.require_tags, [TagRule::parse("tag:example").unwrap()]);
        assert!(
            Config::from_values(Some("1"), Some("0"), None, Some("user@example.com"), None)
                .is_err()
        );
        assert!(Config::from_values(
            Some("1"),
            None,
            Some("invalid"),
            Some("user@example.com"),
            None
        )
        .is_err());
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
    fn tag_rule_parsing_and_config_validation() {
        assert_eq!(
            TagRule::parse("tag:computer").unwrap(),
            TagRule {
                tag: "tag:computer".into(),
                node: None,
            }
        );
        assert_eq!(
            TagRule::parse("TAG:Computer@nExampleNode123").unwrap(),
            TagRule {
                tag: "tag:computer".into(),
                node: Some("nExampleNode123".into()),
            }
        );
        assert_eq!(
            TagRule::parse("tag:computer@workstation").unwrap(),
            TagRule {
                tag: "tag:computer".into(),
                node: Some("workstation".into()),
            }
        );
        for bad in [
            "",
            "computer",
            "tag:",
            "tag:computer@",
            "tag:computer@a@b",
            "tag:bad name",
            "tag:computer@bad node",
        ] {
            assert!(TagRule::parse(bad).is_err(), "expected error for {bad:?}");
            assert!(
                Config::from_values(Some("1"), None, Some("enforce"), None, Some(bad)).is_err(),
                "expected config error for {bad:?}"
            );
        }
        assert_eq!(
            TagRule::parse("tag:computer@id:nExampleNode123").unwrap(),
            TagRule {
                tag: "tag:computer".into(),
                node: Some("id:nExampleNode123".into()),
            }
        );
        assert_eq!(
            TagRule::parse("tag:computer@name:Workstation").unwrap(),
            TagRule {
                tag: "tag:computer".into(),
                node: Some("name:Workstation".into()),
            }
        );
        for bad_prefix in ["tag:computer@id:", "tag:computer@name:"] {
            assert!(
                TagRule::parse(bad_prefix).is_err(),
                "expected error for {bad_prefix:?}"
            );
        }
        let c = Config::from_values(
            Some("1"),
            None,
            Some("enforce"),
            Some("alice@example.com"),
            Some("tag:computer,TAG:Agent@nExampleNode123"),
        )
        .unwrap();
        assert_eq!(
            c.require_tags,
            [
                TagRule::parse("tag:computer").unwrap(),
                TagRule::parse("tag:agent@nExampleNode123").unwrap(),
            ]
        );
    }

    #[test]
    fn tag_allow_list_match_matrix_and_audit_fields() {
        let user = parse_whois(
            r#"{"Node":{"Name":"laptop.example.ts.net.","StableID":"nUser1","Tags":[]},"UserProfile":{"LoginName":"alice@example.com"}}"#,
        )
        .unwrap();
        let computer_a = parse_whois(
            r#"{"Node":{"Name":"workstation.example.ts.net.","StableID":"nExampleNode123","Tags":["tag:computer"]},"UserProfile":{"LoginName":"tagged-devices"}}"#,
        )
        .unwrap();
        let computer_b = parse_whois(
            r#"{"Node":{"Name":"other-box.example.ts.net.","StableID":"nOtherNode456","Tags":["tag:computer"]},"UserProfile":{"LoginName":"tagged-devices"}}"#,
        )
        .unwrap();
        let computer_c = parse_whois(
            r#"{"Node":{"Name":"third-box.example.ts.net.","StableID":"nThirdNode789","Tags":["tag:computer"]},"UserProfile":{"LoginName":"tagged-devices"}}"#,
        )
        .unwrap();
        let multi_tag = parse_whois(
            r#"{"Node":{"Name":"multi.example.ts.net.","StableID":"nMulti1","Tags":["tag:computer","tag:agent"]},"UserProfile":{"LoginName":"tagged-devices"}}"#,
        )
        .unwrap();
        let mixed_types = parse_whois(
            r#"{"Node":{"Name":"box.example.ts.net.","StableID":" nMixed1 ","Tags":["tag:computer",123]},"UserProfile":{"LoginName":"alice@example.com"}}"#,
        )
        .unwrap();
        assert_eq!(mixed_types.node_id.as_deref(), Some("nMixed1"));
        assert_eq!(mixed_types.user, None);
        assert_eq!(mixed_types.tags, ["tag:computer"]);
        let all_malformed = parse_whois(
            r#"{"Node":{"Name":"box.example.ts.net.","Tags":[123]},"UserProfile":{"LoginName":"alice@example.com"}}"#,
        )
        .unwrap();
        assert_eq!(all_malformed.user, None);
        assert!(all_malformed.tags.is_empty());

        let unrelated_tag = parse_whois(
            r#"{"Node":{"Name":"bot.example.ts.net.","StableID":"nBot789","Tags":["tag:other"]},"UserProfile":{"LoginName":"tagged-devices"}}"#,
        )
        .unwrap();
        let no_user_no_tags = Identity {
            node: "anon".into(),
            node_id: Some("nAnon".into()),
            user: None,
            tags: vec![],
        };

        let mixed_unbound = cfg(
            &["alice@example.com"],
            &["tag:computer"],
            WhoIsMode::Enforce,
        );
        let mixed_bound_id = cfg(
            &["alice@example.com"],
            &["tag:computer@nExampleNode123"],
            WhoIsMode::Enforce,
        );
        let mixed_bound_name = cfg(
            &["alice@example.com"],
            &["tag:computer@Workstation"],
            WhoIsMode::Enforce,
        );
        let two_bindings = cfg(
            &["alice@example.com"],
            &["tag:computer@nExampleNode123", "tag:computer@nOtherNode456"],
            WhoIsMode::Enforce,
        );
        let overlap = cfg(
            &["alice@example.com"],
            &["tag:computer", "tag:computer@nExampleNode123"],
            WhoIsMode::Enforce,
        );
        let mixed_multi_tag = cfg(
            &["alice@example.com"],
            &["tag:computer@nExampleNode123", "tag:agent"],
            WhoIsMode::Enforce,
        );
        let login_only = cfg(&["alice@example.com"], &[], WhoIsMode::Enforce);

        // Login entry match
        let e = evaluate_binding(Some(&user), &mixed_unbound);
        assert_eq!(
            (e.allowed, e.reason, e.match_kind),
            (true, "user-matched", Some("login"))
        );
        // Unbound tag match (even when require_users is also configured: tagged-node-no-user must NOT fire)
        let e = evaluate_binding(Some(&computer_a), &mixed_unbound);
        assert_eq!(
            (
                e.allowed,
                e.reason,
                e.match_kind,
                e.matched_tag.as_deref(),
                e.matched_node.as_deref()
            ),
            (true, "tag-matched", Some("tag"), Some("tag:computer"), None)
        );
        // Node-bound tag match by node ID
        let e = evaluate_binding(Some(&computer_a), &mixed_bound_id);
        assert_eq!(
            (
                e.allowed,
                e.reason,
                e.match_kind,
                e.matched_tag.as_deref(),
                e.matched_node.as_deref()
            ),
            (
                true,
                "tag-node-matched",
                Some("tag+node"),
                Some("tag:computer"),
                Some("nExampleNode123")
            )
        );
        // Node-bound tag match by node name (case-insensitive)
        let e = evaluate_binding(Some(&computer_a), &mixed_bound_name);
        assert_eq!(
            (
                e.allowed,
                e.reason,
                e.match_kind,
                e.matched_tag.as_deref(),
                e.matched_node.as_deref()
            ),
            (
                true,
                "tag-node-matched",
                Some("tag+node"),
                Some("tag:computer"),
                Some("Workstation")
            )
        );
        // Node-bound tag mismatch
        let e = evaluate_binding(Some(&computer_b), &mixed_bound_id);
        assert_eq!(
            (e.allowed, e.reason, e.match_kind),
            (false, "tag-node-mismatch", None)
        );
        // Two bindings for the same tag: nodeB allowed, nodeC tag-node-mismatch
        let e = evaluate_binding(Some(&computer_b), &two_bindings);
        assert_eq!(
            (
                e.allowed,
                e.reason,
                e.match_kind,
                e.matched_tag.as_deref(),
                e.matched_node.as_deref()
            ),
            (
                true,
                "tag-node-matched",
                Some("tag+node"),
                Some("tag:computer"),
                Some("nOtherNode456")
            )
        );
        let e = evaluate_binding(Some(&computer_c), &two_bindings);
        assert_eq!(
            (e.allowed, e.reason, e.match_kind),
            (false, "tag-node-mismatch", None)
        );
        // Pure either-match overlap: nodeB matches unbound tag:computer -> allowed; nodeA reports more-specific tag+node
        let e = evaluate_binding(Some(&computer_b), &overlap);
        assert_eq!(
            (
                e.allowed,
                e.reason,
                e.match_kind,
                e.matched_tag.as_deref(),
                e.matched_node.as_deref()
            ),
            (true, "tag-matched", Some("tag"), Some("tag:computer"), None)
        );
        let e = evaluate_binding(Some(&computer_a), &overlap);
        assert_eq!(
            (e.allowed, e.reason, e.match_kind),
            (true, "tag-node-matched", Some("tag+node"))
        );
        // Multi-tag caller: tag:computer bound-mismatches, tag:agent matches unbound -> allowed under either-match
        let e = evaluate_binding(Some(&multi_tag), &mixed_multi_tag);
        assert_eq!(
            (
                e.allowed,
                e.reason,
                e.match_kind,
                e.matched_tag.as_deref(),
                e.matched_node.as_deref()
            ),
            (true, "tag-matched", Some("tag"), Some("tag:agent"), None)
        );
        // Unrelated tag deny
        let e = evaluate_binding(Some(&unrelated_tag), &mixed_unbound);
        assert_eq!(
            (e.allowed, e.reason, e.match_kind),
            (false, "tag-not-in-allow-list", None)
        );
        // No identity (None) deny
        let e = evaluate_binding(None, &mixed_unbound);
        assert_eq!(
            (e.allowed, e.reason, e.match_kind),
            (false, "no-whois", None)
        );
        // Legacy no-user / no-matching-tag-rule deny
        let e = evaluate_binding(Some(&no_user_no_tags), &mixed_unbound);
        assert_eq!(
            (e.allowed, e.reason, e.match_kind),
            (false, "tagged-node-no-user", None)
        );
        let e = evaluate_binding(Some(&computer_a), &login_only);
        assert_eq!(
            (e.allowed, e.reason, e.match_kind),
            (false, "tagged-node-no-user", None)
        );

        // Audit records distinguish login vs tag vs tag+node and all deny paths
        let (line_login, rec_login) = audit_record(
            "100.64.0.1:1111",
            Some(&user),
            &mixed_unbound,
            true,
            "allow",
            1,
        );
        assert!(line_login.contains("match_kind=login"));
        assert_eq!(rec_login["match_kind"], "login");
        assert!(rec_login["matched_tag"].is_null());

        let (line_tag, rec_tag) = audit_record(
            "100.64.0.2:2222",
            Some(&computer_a),
            &mixed_unbound,
            true,
            "allow",
            2,
        );
        assert!(line_tag.contains("match_kind=tag matched_tag=tag:computer"));
        assert_eq!(rec_tag["reason"], "tag-matched");
        assert_eq!(rec_tag["match_kind"], "tag");
        assert_eq!(rec_tag["matched_tag"], "tag:computer");
        assert!(rec_tag["matched_node"].is_null());

        let (line_tag_node, rec_tag_node) = audit_record(
            "100.64.0.3:3333",
            Some(&computer_a),
            &mixed_bound_id,
            true,
            "allow",
            3,
        );
        assert!(line_tag_node
            .contains("match_kind=tag+node matched_tag=tag:computer matched_node=nExampleNode123"));
        assert_eq!(rec_tag_node["reason"], "tag-node-matched");
        assert_eq!(rec_tag_node["match_kind"], "tag+node");
        assert_eq!(rec_tag_node["matched_tag"], "tag:computer");
        assert_eq!(rec_tag_node["matched_node"], "nExampleNode123");

        let (line_deny, rec_deny) = audit_record(
            "100.64.0.4:4444",
            Some(&computer_b),
            &mixed_bound_id,
            false,
            "deny",
            4,
        );
        assert!(line_deny.contains("reason=tag-node-mismatch"));
        assert!(!line_deny.contains("match_kind="));
        assert_eq!(rec_deny["reason"], "tag-node-mismatch");
        assert!(rec_deny["match_kind"].is_null());

        let (line_unrelated, rec_unrelated) = audit_record(
            "100.64.0.5:5555",
            Some(&unrelated_tag),
            &mixed_unbound,
            false,
            "deny",
            5,
        );
        assert!(line_unrelated.contains("reason=tag-not-in-allow-list"));
        assert_eq!(rec_unrelated["reason"], "tag-not-in-allow-list");
        assert!(rec_unrelated["match_kind"].is_null());

        let (line_no_user, rec_no_user) = audit_record(
            "100.64.0.6:6666",
            Some(&no_user_no_tags),
            &mixed_unbound,
            false,
            "deny",
            6,
        );
        assert!(line_no_user.contains("reason=tagged-node-no-user"));
        assert_eq!(rec_no_user["reason"], "tagged-node-no-user");
        assert!(rec_no_user["match_kind"].is_null());

        let (line_no_whois, rec_no_whois) =
            audit_record("100.64.0.7:7777", None, &mixed_unbound, false, "deny", 7);
        assert!(line_no_whois.contains("reason=no-whois"));
        assert_eq!(rec_no_whois["reason"], "no-whois");
        assert!(rec_no_whois["match_kind"].is_null());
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
    fn whois_trims_newlines_in_stable_id_and_login_name() {
        let user_json = r#"{"Node":{"Name":"box.ts.net.","StableID":" nUser1\n"},"UserProfile":{"LoginName":" user@example.com\n"}}"#;
        let id = parse_whois(user_json).unwrap();
        assert_eq!(id.node_id.as_deref(), Some("nUser1"));
        assert_eq!(id.user.as_deref(), Some("user@example.com"));
        let e = evaluate_binding(
            Some(&id),
            &cfg(&["user@example.com"], &[], WhoIsMode::Enforce),
        );
        assert_eq!((e.allowed, e.reason), (true, "user-matched"));
    }

    #[test]
    fn tag_rule_id_and_name_prefixes_prevent_fallback_ambiguity() {
        // Node renamed to another node's StableID string.
        let impostor = Identity {
            node: "nTrusted123".into(),
            node_id: Some("nOther999".into()),
            user: None,
            tags: vec!["tag:computer".into()],
        };
        let real = Identity {
            node: "workstation".into(),
            node_id: Some("nTrusted123".into()),
            user: None,
            tags: vec!["tag:computer".into()],
        };
        // Unprefixed legacy form still matches either.
        let legacy = TagRule::parse("tag:computer@nTrusted123").unwrap();
        assert!(legacy.matches_node(&real));
        assert!(legacy.matches_node(&impostor));

        // Strict id: prefix matches StableID only.
        let by_id = TagRule::parse("tag:computer@id:nTrusted123").unwrap();
        assert!(by_id.matches_node(&real));
        assert!(!by_id.matches_node(&impostor));
        let e = evaluate_binding(
            Some(&impostor),
            &cfg(&[], &["tag:computer@id:nTrusted123"], WhoIsMode::Enforce),
        );
        assert_eq!((e.allowed, e.reason), (false, "tag-node-mismatch"));
        let e_ok = evaluate_binding(
            Some(&real),
            &cfg(&[], &["tag:computer@id:nTrusted123"], WhoIsMode::Enforce),
        );
        assert_eq!(
            (e_ok.allowed, e_ok.reason, e_ok.matched_node.as_deref()),
            (true, "tag-node-matched", Some("id:nTrusted123"))
        );

        // Fail-closed: missing StableID (node_id == None) must deny on strict id: even if node name matches.
        let missing_id = Identity {
            node: "nTrusted123".into(),
            node_id: None,
            user: None,
            tags: vec!["tag:computer".into()],
        };
        assert!(!by_id.matches_node(&missing_id));
        let e_missing = evaluate_binding(
            Some(&missing_id),
            &cfg(&[], &["tag:computer@id:nTrusted123"], WhoIsMode::Enforce),
        );
        assert_eq!(
            (e_missing.allowed, e_missing.reason),
            (false, "tag-node-mismatch")
        );

        // Strict name: prefix matches first DNS label case-insensitively only.
        let by_name = TagRule::parse("tag:computer@name:Workstation").unwrap();
        assert!(by_name.matches_node(&real));
        assert!(!by_name.matches_node(&impostor));
        let wrong_name = Identity {
            node: "other".into(),
            node_id: Some("Workstation".into()),
            user: None,
            tags: vec!["tag:computer".into()],
        };
        assert!(!by_name.matches_node(&wrong_name));

        // Uppercase ID: / NAME: prefixes are NOT recognized as strict prefixes; they are treated as legacy unprefixed strings.
        let upper_id = TagRule::parse("tag:computer@ID:nTrusted123").unwrap();
        assert_eq!(upper_id.node.as_deref(), Some("ID:nTrusted123"));
        assert!(!upper_id.matches_node(&real));
        let upper_name = TagRule::parse("tag:computer@NAME:Workstation").unwrap();
        assert_eq!(upper_name.node.as_deref(), Some("NAME:Workstation"));
        assert!(!upper_name.matches_node(&real));
    }

    fn write_pem_cli(
        pem: (Vec<u8>, Vec<u8>),
    ) -> impl Fn(&[&str], Duration) -> Result<String, String> {
        move |args: &[&str], _: Duration| -> Result<String, String> {
            let crt = args[args.iter().position(|a| *a == "--cert-file").unwrap() + 1];
            let key = args[args.iter().position(|a| *a == "--key-file").unwrap() + 1];
            assert!(args.contains(&"--min-validity=720h"));
            fs::write(crt, &pem.0).unwrap();
            fs::write(key, &pem.1).unwrap();
            Ok(String::new())
        }
    }

    #[test]
    fn cert_issue_installs_private_files_and_failed_reissue_keeps_live_pair() {
        let root = std::env::temp_dir().join(format!("direct-bind-test-{}", std::process::id()));
        let dir = root.join("certs");
        let _ = fs::remove_dir_all(&root);
        let pem = self_signed_pem("node.example.ts.net");
        let cli = write_pem_cli(pem);
        let fqdn = "node.example.ts.net";
        assert_eq!(issue_or_renew(&cli, &dir, fqdn), Ok(true));
        let (crt, key) = cert_paths(&dir, fqdn);
        let gens_dir = dir.join("generations");
        let gen1 = fs::read_link(dir.join("current")).unwrap();
        for path in [&dir, &gens_dir, &dir.join(&gen1), &crt, &key] {
            let mode = fs::metadata(path).unwrap().permissions().mode() & 0o777;
            if path == &crt || path == &key {
                assert_eq!(mode, 0o600);
            } else {
                assert_eq!(mode, 0o700);
            }
        }
        assert_eq!(issue_or_renew(&cli, &dir, fqdn), Ok(false));
        assert_eq!(fs::read_link(dir.join("current")).unwrap(), gen1);
        let before = fs::read(&crt).unwrap();
        let bad = |_: &[&str], _: Duration| -> Result<String, String> { Err("boom".into()) };
        assert!(issue_or_renew(&bad, &dir, fqdn).is_err());
        assert_eq!(fs::read_link(dir.join("current")).unwrap(), gen1);
        assert_eq!(fs::read(&crt).unwrap(), before);
        let _ = load_server_config(&dir, fqdn).unwrap();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn mismatched_cert_and_key_keeps_previous_generation_selected_and_loadable() {
        let root =
            std::env::temp_dir().join(format!("direct-bind-mismatch-{}", std::process::id()));
        let dir = root.join("certs");
        let _ = fs::remove_dir_all(&root);
        let fqdn = "node.example.ts.net";
        let pem1 = self_signed_pem(fqdn);
        let pem2 = self_signed_pem(fqdn);
        // Both halves parse independently as PEM, but cert2 does not match key1.
        assert!(load_pem(&pem2.0, &pem1.1).is_ok());

        let cli1 = write_pem_cli(pem1.clone());
        assert_eq!(issue_or_renew(&cli1, &dir, fqdn), Ok(true));
        let gen1 = fs::read_link(dir.join("current")).unwrap();

        let cli_mismatch = write_pem_cli((pem2.0, pem1.1));
        assert!(issue_or_renew(&cli_mismatch, &dir, fqdn).is_err());
        assert_eq!(fs::read_link(dir.join("current")).unwrap(), gen1);
        let (crt, key) = cert_paths(&dir, fqdn);
        assert_eq!(fs::read(&crt).unwrap(), pem1.0);
        let gens: Vec<_> = fs::read_dir(dir.join("generations"))
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(gens.len(), 1);
        assert!(crt.starts_with(dir.join(&gen1)));
        assert!(key.starts_with(dir.join(&gen1)));
        let _ = load_server_config(&dir, fqdn).unwrap();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn publication_failure_keeps_previous_generation_selected_and_loadable() {
        let root = std::env::temp_dir().join(format!("direct-bind-pubfail-{}", std::process::id()));
        let dir = root.join("certs");
        let _ = fs::remove_dir_all(&root);
        let fqdn = "node.example.ts.net";
        let pem1 = self_signed_pem(fqdn);
        let pem2 = self_signed_pem(fqdn);

        let cli1 = write_pem_cli(pem1.clone());
        assert_eq!(issue_or_renew(&cli1, &dir, fqdn), Ok(true));
        let gen1 = fs::read_link(dir.join("current")).unwrap();

        let cli2 = write_pem_cli(pem2);
        let err = issue_or_renew_with_publisher(&cli2, &dir, fqdn, |_, _, _| {
            Err("simulated publish error".to_string())
        })
        .unwrap_err();
        assert!(err.contains("simulated publish error"));
        assert_eq!(fs::read_link(dir.join("current")).unwrap(), gen1);
        let (crt, _key) = cert_paths(&dir, fqdn);
        assert_eq!(fs::read(&crt).unwrap(), pem1.0);
        let gens: Vec<_> = fs::read_dir(dir.join("generations"))
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(gens.len(), 1);
        let _ = load_server_config(&dir, fqdn).unwrap();

        // Also confirm real publish_generation cleans its temp symlink on rename failure.
        let blocked = root.join("blocked");
        let blocked_gen = blocked.join("generations").join("gen-test");
        ensure_private_dir(&blocked_gen).unwrap();
        let (bcrt, bkey) = pair_paths(&blocked_gen, fqdn);
        fs::write(bcrt, &pem1.0).unwrap();
        fs::write(bkey, &pem1.1).unwrap();
        ensure_private_dir(&blocked.join("current")).unwrap();
        fs::write(blocked.join("current/nonempty"), b"x").unwrap();
        assert!(publish_generation(&blocked, "gen-test", fqdn).is_err());
        assert!(!blocked.join(".current.tmp.gen-test").exists());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn concurrent_publish_prune_never_deletes_selected_generation() {
        let root = std::env::temp_dir().join(format!(
            "direct-bind-concurrent-prune-{}",
            std::process::id()
        ));
        let dir = root.join("certs");
        let _ = fs::remove_dir_all(&root);
        let fqdn = "node.example.ts.net";
        let pem1 = self_signed_pem(fqdn);
        let pem2 = self_signed_pem(fqdn);

        // Part 1: Deterministic A/B interleaving where writer A pauses after publishing genA,
        // writer B publishes genB and prunes, then A resumes and calls prune_old_generations(..., genA).
        let gens_dir = dir.join("generations");
        let gen_0 = "gen-0".to_string();
        let gen_a = "gen-a".to_string();
        let gen_b = "gen-b".to_string();
        ensure_private_dir(&gens_dir.join(&gen_0)).unwrap();
        ensure_private_dir(&gens_dir.join(&gen_a)).unwrap();
        ensure_private_dir(&gens_dir.join(&gen_b)).unwrap();
        let (z_crt, z_key) = pair_paths(&gens_dir.join(&gen_0), fqdn);
        let (a_crt, a_key) = pair_paths(&gens_dir.join(&gen_a), fqdn);
        let (b_crt, b_key) = pair_paths(&gens_dir.join(&gen_b), fqdn);
        fs::write(&z_crt, &pem1.0).unwrap();
        fs::write(&z_key, &pem1.1).unwrap();
        fs::write(&a_crt, &pem1.0).unwrap();
        fs::write(&a_key, &pem1.1).unwrap();
        fs::write(&b_crt, &pem2.0).unwrap();
        fs::write(&b_key, &pem2.1).unwrap();

        publish_generation(&dir, &gen_a, fqdn).unwrap();
        publish_generation(&dir, &gen_b, fqdn).unwrap();
        prune_old_generations(&dir, &gens_dir, &gen_b, Some(&gen_a));
        assert!(!gens_dir.join(&gen_0).exists());
        // Paused writer A now runs prune expecting only gen_a to survive.
        prune_old_generations(&dir, &gens_dir, &gen_a, None);
        assert_eq!(selected_generation_name(&dir).as_deref(), Some("gen-b"));
        assert!(gens_dir.join(&gen_b).is_dir());
        let _ = load_server_config(&dir, fqdn).unwrap();
        let (live_crt, _) = cert_paths(&dir, fqdn);
        assert_eq!(fs::read(&live_crt).unwrap(), pem2.0);

        // Part 2: Real concurrent issue_or_renew writers under exclusive flock.
        let _ = fs::remove_dir_all(&dir);
        let mut handles = Vec::new();
        for tid in 0..4usize {
            let d = dir.clone();
            let pair_a = pem1.clone();
            let pair_b = pem2.clone();
            handles.push(thread::spawn(move || {
                for step in 0..5usize {
                    let pem = if (tid + step) % 2 == 0 {
                        pair_a.clone()
                    } else {
                        pair_b.clone()
                    };
                    let cli = write_pem_cli(pem);
                    issue_or_renew(&cli, &d, fqdn).unwrap();
                }
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        assert!(resolve_current_dir(&dir).is_some());
        let remaining_gens = fs::read_dir(dir.join("generations"))
            .unwrap()
            .filter_map(Result::ok)
            .count();
        assert!(
            (1..=2).contains(&remaining_gens),
            "expected <= 2 generations, got {remaining_gens}"
        );
        let _ = load_server_config(&dir, fqdn).unwrap();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn issue_or_renew_blocks_on_flock_until_holder_releases() {
        let root =
            std::env::temp_dir().join(format!("direct-bind-flock-blocks-{}", std::process::id()));
        let dir = root.join("certs");
        let _ = fs::remove_dir_all(&root);
        ensure_private_dir(&dir).unwrap();
        let fqdn = "node.example.ts.net";
        let pem = self_signed_pem(fqdn);

        let guard = acquire_cert_lock(&dir).unwrap();
        let entered = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let entered_clone = Arc::clone(&entered);
        let dir_clone = dir.clone();
        let pem_clone = pem.clone();
        let handle = thread::spawn(move || {
            let cli: Box<CliFn> = Box::new(move |args, _| {
                entered_clone.store(true, Ordering::SeqCst);
                let crt = Path::new(args[2]);
                let key = Path::new(args[4]);
                fs::write(crt, &pem_clone.0).unwrap();
                fs::write(key, &pem_clone.1).unwrap();
                Ok(String::new())
            });
            issue_or_renew(&cli, &dir_clone, fqdn)
        });

        thread::sleep(Duration::from_millis(120));
        assert!(
            !entered.load(Ordering::SeqCst),
            "issue_or_renew must block on flock before invoking tailscale cli"
        );
        drop(guard);
        assert_eq!(handle.join().unwrap(), Ok(true));
        assert!(entered.load(Ordering::SeqCst));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn post_rename_publication_error_does_not_silently_drop_durability_retry() {
        let root = std::env::temp_dir().join(format!(
            "direct-bind-post-rename-retry-{}",
            std::process::id()
        ));
        let dir = root.join("certs");
        let _ = fs::remove_dir_all(&root);
        let fqdn = "node.example.ts.net";
        let pem = self_signed_pem(fqdn);
        let cli = write_pem_cli(pem.clone());

        let err = issue_or_renew_with_publisher(&cli, &dir, fqdn, |d, g, f| {
            publish_generation(d, g, f)?;
            Err("injected post-rename directory sync error".to_string())
        })
        .unwrap_err();
        assert!(err.contains("injected post-rename"));
        let selected_after_fail = selected_generation_name(&dir).unwrap();
        assert!(dir.join(".publish.pending").exists());
        assert!(dir.join("generations").join(&selected_after_fail).is_dir());

        // Subsequent identical-bytes renewal must still retry durability (not silently return Ok(false)).
        let err2 = issue_or_renew_with_publisher(&cli, &dir, fqdn, |d, g, f| {
            publish_generation(d, g, f)?;
            Err("still failing sync".to_string())
        })
        .unwrap_err();
        assert!(err2.contains("still failing"));
        assert!(dir.join(".publish.pending").exists());

        // Once the real publisher succeeds, the retry completes with Ok(true) and clears the marker.
        assert_eq!(issue_or_renew(&cli, &dir, fqdn), Ok(true));
        assert!(!dir.join(".publish.pending").exists());
        // Now an unchanged renewal cleanly short-circuits to Ok(false).
        assert_eq!(issue_or_renew(&cli, &dir, fqdn), Ok(false));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn load_server_config_reads_one_generation_during_swap() {
        let root =
            std::env::temp_dir().join(format!("direct-bind-swap-read-{}", std::process::id()));
        let dir = root.join("certs");
        let _ = fs::remove_dir_all(&root);
        let fqdn = "node.example.ts.net";
        let pem1 = self_signed_pem(fqdn);
        let pem2 = self_signed_pem(fqdn);

        let cli1 = write_pem_cli(pem1.clone());
        assert_eq!(issue_or_renew(&cli1, &dir, fqdn), Ok(true));
        let gen1 = selected_generation_name(&dir).unwrap();

        // Stage gen2 cleanly, then swap current + prune between reading crt and reading key.
        let gens_dir = dir.join("generations");
        let gen2 = "gen-2".to_string();
        let gen2_dir = gens_dir.join(&gen2);
        ensure_private_dir(&gen2_dir).unwrap();
        let (crt2, key2) = pair_paths(&gen2_dir, fqdn);
        fs::write(crt2, &pem2.0).unwrap();
        fs::write(key2, &pem2.1).unwrap();

        let _ = load_server_config_with_hook(&dir, fqdn, || {
            publish_generation(&dir, &gen2, fqdn).unwrap();
            prune_old_generations(&dir, &gens_dir, &gen2, Some(&gen1));
        })
        .unwrap();
        assert_eq!(
            selected_generation_name(&dir).as_deref(),
            Some(gen2.as_str())
        );
        let _ = load_server_config(&dir, fqdn).unwrap();

        // Concurrent reader/writer loop while rotating between distinct cert/key pairs.
        let dir_w = dir.clone();
        let pair_a = pem1.clone();
        let pair_b = pem2.clone();
        let writer = thread::spawn(move || {
            for step in 0..16usize {
                let pem = if step % 2 == 0 {
                    pair_a.clone()
                } else {
                    pair_b.clone()
                };
                let cli = write_pem_cli(pem);
                issue_or_renew(&cli, &dir_w, fqdn).unwrap();
            }
        });
        for _ in 0..40 {
            let _ = load_server_config(&dir, fqdn).unwrap();
        }
        writer.join().unwrap();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn dangling_current_falls_back_to_legacy_pair_and_heals_on_renew() {
        let root =
            std::env::temp_dir().join(format!("direct-bind-dangling-{}", std::process::id()));
        let dir = root.join("certs");
        let _ = fs::remove_dir_all(&root);
        ensure_private_dir(&dir).unwrap();
        let fqdn = "node.example.ts.net";
        let pem1 = self_signed_pem(fqdn);
        let pem2 = self_signed_pem(fqdn);

        let (legacy_crt, legacy_key) = pair_paths(&dir, fqdn);
        fs::write(&legacy_crt, &pem1.0).unwrap();
        fs::write(&legacy_key, &pem1.1).unwrap();
        symlink(Path::new("generations/missing"), dir.join("current")).unwrap();

        let _ = load_server_config(&dir, fqdn).unwrap();
        // Identical bytes still heal a dangling `current` symlink into `generations/`.
        let cli1 = write_pem_cli(pem1.clone());
        assert_eq!(issue_or_renew(&cli1, &dir, fqdn), Ok(true));
        let healed_dir_1 = resolve_current_dir(&dir).expect("current healed on identical bytes");
        assert!(healed_dir_1.starts_with(dir.join("generations")));
        let (crt_1, key_1) = cert_paths(&dir, fqdn);
        assert!(crt_1.starts_with(dir.join("generations")));
        assert_eq!(fs::read(&crt_1).unwrap(), pem1.0);
        assert_eq!(fs::read(&key_1).unwrap(), pem1.1);
        let _ = load_server_config(&dir, fqdn).unwrap();

        // Changed bytes also publish and update `cert_paths` to the new generation.
        let cli2 = write_pem_cli(pem2.clone());
        assert_eq!(issue_or_renew(&cli2, &dir, fqdn), Ok(true));
        let healed_dir_2 = resolve_current_dir(&dir).expect("current updated on changed bytes");
        assert!(healed_dir_2.starts_with(dir.join("generations")));
        assert_ne!(healed_dir_2, healed_dir_1);
        let (crt_2, key_2) = cert_paths(&dir, fqdn);
        assert!(crt_2.starts_with(dir.join("generations")));
        assert_eq!(fs::read(&crt_2).unwrap(), pem2.0);
        assert_eq!(fs::read(&key_2).unwrap(), pem2.1);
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
    fn whois_coalesces_concurrent_misses_for_same_ip() {
        let calls = Arc::new(AtomicUsize::new(0));
        let (started_tx, started_rx) = std::sync::mpsc::channel::<()>();
        let (unblock_tx, unblock_rx) = std::sync::mpsc::channel::<()>();
        let unblock_rx = Arc::new(Mutex::new(unblock_rx));
        let cli: Arc<CliFn> = {
            let calls = Arc::clone(&calls);
            let unblock_rx = Arc::clone(&unblock_rx);
            Arc::new(move |_: &[&str], _: Duration| {
                calls.fetch_add(1, Ordering::SeqCst);
                let _ = started_tx.send(());
                let _ = unblock_rx.lock().unwrap().recv();
                Ok(WHOIS_USER.to_string())
            })
        };
        let whois = Arc::new(WhoIs::with_limits(
            cli,
            Duration::from_secs(5),
            Duration::from_secs(5),
            4,
        ));
        let ip = IpAddr::V4(Ipv4Addr::new(100, 64, 0, 42));
        let mut handles = Vec::new();
        for _ in 0..8 {
            let w = Arc::clone(&whois);
            handles.push(thread::spawn(move || w.lookup(ip)));
        }
        started_rx.recv().unwrap();
        // Give the remaining threads a moment to enter lookup and wait on the leader.
        thread::sleep(Duration::from_millis(50));
        unblock_tx.send(()).unwrap();
        for h in handles {
            let id = h.join().unwrap().expect("expected coalesced identity");
            assert_eq!(id.user.as_deref(), Some("user@example.com"));
        }
        assert_eq!(calls.load(Ordering::SeqCst), 1);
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
