//! Direct-bind mode (openabdev/openab-computer#257, steps 1 and 2).
//!
//! Off unless `MCP_DIRECT_BIND=1` or `true`. When on, the daemon also listens on the node's
//! tailnet IPv4 address and terminates TLS itself, with a certificate from `tailscale cert`.
//! For each request on that listener it asks `tailscale whois` who the caller is, logs the
//! identity and the decision that the login allow list would give, and writes one audit record.
//! It blocks nothing: `enforced` is always false. The loopback listener that `tailscale serve`
//! uses is unchanged.
//!
//! The `tailscale` CLI is reached through an injected [`CliFn`], so the tests need no daemon.

use std::collections::HashMap;
use std::fs;
use std::io::Read;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex, RwLock};
use std::thread;
use std::time::{Duration, Instant};

use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::ServerConfig;
use serde_json::{json, Value};

/// The port used when `MCP_DIRECT_BIND_PORT` is unset. Not 443: binding a low port needs root
/// or `CAP_NET_BIND_SERVICE`.
pub(crate) const DEFAULT_PORT: u16 = 8443;
const RENEW_EVERY: Duration = Duration::from_secs(12 * 60 * 60);
const RETRY_EVERY: Duration = Duration::from_secs(10 * 60);
const CLI_TIMEOUT: Duration = Duration::from_secs(60);
const WHOIS_TIMEOUT: Duration = Duration::from_secs(2);
const WHOIS_TTL: Duration = Duration::from_secs(60);

/// Runs `tailscale <args>` and returns its stdout. The timeout applies to the whole run.
pub(crate) type CliFn = dyn Fn(&[&str], Duration) -> Result<String, String> + Send + Sync;

/// The TLS identity the direct listener serves. `None` until the first certificate is installed.
pub(crate) type Holder = Arc<RwLock<Option<Arc<ServerConfig>>>>;

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Config {
    pub(crate) port: u16,
}

impl Config {
    /// `Ok(None)` when direct bind is off, which is the default.
    pub(crate) fn from_env() -> Result<Option<Config>, String> {
        Self::from_values(
            std::env::var("MCP_DIRECT_BIND").ok().as_deref(),
            std::env::var("MCP_DIRECT_BIND_PORT").ok().as_deref(),
        )
    }

    fn from_values(on: Option<&str>, port: Option<&str>) -> Result<Option<Config>, String> {
        if !matches!(on, Some("1") | Some("true")) {
            return Ok(None);
        }
        let port = match port {
            None => DEFAULT_PORT,
            Some(p) => parse_port(p)?,
        };
        Ok(Some(Config { port }))
    }
}

fn parse_port(s: &str) -> Result<u16, String> {
    match s.trim().parse::<u16>() {
        Ok(p) if p != 0 => Ok(p),
        _ => Err(format!("MCP_DIRECT_BIND_PORT must be 1..=65535, got {s:?}")),
    }
}

/// The production runner: the `tailscale` binary on `PATH`, with a timeout. Its stdout is
/// returned to the caller and never logged here; stderr is discarded.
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
        let mut s = String::new();
        let _ = out.read_to_string(&mut s);
        s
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
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(25)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("tailscale {name} timed out"));
            }
            Err(e) => return Err(format!("tailscale {name}: wait: {e}")),
        }
    }
}

/// `100.64.0.0/10`, the range Tailscale assigns to nodes.
pub(crate) fn is_tailnet_ipv4(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    o[0] == 100 && (o[1] & 0xC0) == 64
}

/// The node's tailnet IPv4 address, from `tailscale ip -4`. Anything outside the tailnet range
/// is an error, so the listener never binds a LAN or wildcard address.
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
        Err("tailscale ip -4 is not in the tailnet range 100.64.0.0/10".to_string())
    }
}

/// `Self.DNSName` from `tailscale status --json`, without the trailing dot.
pub(crate) fn fqdn_from_status(json: &str) -> Result<String, String> {
    let v: Value =
        serde_json::from_str(json).map_err(|e| format!("tailscale status: invalid JSON: {e}"))?;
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

/// A name that is safe to use as a file name: dot-separated labels of letters, digits and `-`.
pub(crate) fn valid_fqdn(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 253
        && s.split('.').all(|l| {
            !l.is_empty()
                && l.len() <= 63
                && l.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

/// `<fqdn>.crt` and `<fqdn>.key` inside `dir`.
pub(crate) fn cert_paths(dir: &Path, fqdn: &str) -> (PathBuf, PathBuf) {
    (
        dir.join(format!("{fqdn}.crt")),
        dir.join(format!("{fqdn}.key")),
    )
}

/// `~/.config/oab-computer/direct-bind`, created with mode 0700 on first use.
pub(crate) fn cert_dir() -> Result<PathBuf, String> {
    let home = std::env::var_os("HOME").ok_or("HOME is not set, so no certificate directory")?;
    Ok(PathBuf::from(home).join(".config/oab-computer/direct-bind"))
}

fn ensure_private_dir(p: &Path) -> Result<(), String> {
    use std::os::unix::fs::DirBuilderExt;
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(p)
        .map_err(|e| format!("create {}: {e}", p.display()))?;
    let mode = fs::metadata(p)
        .map_err(|e| format!("stat {}: {e}", p.display()))?
        .permissions()
        .mode();
    if mode & 0o077 != 0 {
        fs::set_permissions(p, fs::Permissions::from_mode(0o700))
            .map_err(|e| format!("chmod {}: {e}", p.display()))?;
    }
    Ok(())
}

fn set_private(p: &Path) -> Result<(), String> {
    fs::set_permissions(p, fs::Permissions::from_mode(0o600))
        .map_err(|e| format!("chmod {}: {e}", p.display()))
}

fn path_str(p: &Path) -> Result<&str, String> {
    p.to_str().ok_or_else(|| "non-UTF-8 path".to_string())
}

/// Parses a PEM chain and key. Errors never include the key bytes.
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

/// Runs `tailscale cert` into `.staging/`, then moves the files over the live pair. Returns
/// `true` when the bytes differ from the live pair (or there was no live pair). On any error the
/// live files are untouched and the staging files are removed.
pub(crate) fn issue_or_renew(cli: &CliFn, dir: &Path, fqdn: &str) -> Result<bool, String> {
    if !valid_fqdn(fqdn) {
        return Err("invalid FQDN for certificate".to_string());
    }
    ensure_private_dir(dir)?;
    let staging = dir.join(".staging");
    ensure_private_dir(&staging)?;
    let (stage_crt, stage_key) = cert_paths(&staging, fqdn);
    let (live_crt, live_key) = cert_paths(dir, fqdn);

    let outcome = issue_into(cli, &stage_crt, &stage_key, fqdn).and_then(|(crt, key)| {
        let changed = fs::read(&live_crt).ok().as_deref() != Some(&crt[..])
            || fs::read(&live_key).ok().as_deref() != Some(&key[..]);
        fs::rename(&stage_crt, &live_crt).map_err(|e| format!("install certificate: {e}"))?;
        fs::rename(&stage_key, &live_key).map_err(|e| format!("install key: {e}"))?;
        Ok(changed)
    });
    if outcome.is_err() {
        let _ = fs::remove_file(&stage_crt);
        let _ = fs::remove_file(&stage_key);
    }
    outcome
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
    cli(
        &["cert", "--cert-file", crt_s, "--key-file", key_s, fqdn],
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

/// The TLS server config from the live pair in `dir`.
pub(crate) fn load_server_config(dir: &Path, fqdn: &str) -> Result<Arc<ServerConfig>, String> {
    let (crt, key) = cert_paths(dir, fqdn);
    let crt_bytes = fs::read(&crt).map_err(|e| format!("read certificate: {e}"))?;
    let key_bytes = fs::read(&key).map_err(|e| format!("read key: {e}"))?;
    let (certs, key) = load_pem(&crt_bytes, &key_bytes)?;
    let cfg = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| format!("TLS config: {e}"))?;
    Ok(Arc::new(cfg))
}

/// One renewal step: issue or renew, load the result, and install it when the bytes changed or
/// nothing is installed yet. The FQDN is looked up once and cached.
pub(crate) fn renew_once(
    cli: &CliFn,
    dir: &Path,
    fqdn_cache: &mut Option<String>,
    holder: &Holder,
) -> Result<bool, String> {
    let name = match fqdn_cache {
        Some(f) => f.clone(),
        None => {
            let f = fqdn(cli)?;
            *fqdn_cache = Some(f.clone());
            f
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

/// Starts the renewal thread: at once, then every 12 hours. After a failure it retries every 10
/// minutes. A failed attempt keeps the installed identity.
pub(crate) fn spawn_renewal(holder: Holder, cli: Arc<CliFn>, dir: PathBuf) {
    thread::spawn(move || {
        let mut fqdn: Option<String> = None;
        loop {
            let wait = match renew_once(&*cli, &dir, &mut fqdn, &holder) {
                Ok(changed) => {
                    if changed {
                        eprintln!("direct-bind: certificate installed or renewed");
                    }
                    RENEW_EVERY
                }
                Err(e) => {
                    eprintln!("direct-bind: certificate not updated: {e}");
                    RETRY_EVERY
                }
            };
            thread::sleep(wait);
        }
    });
}

/// A caller identity from `tailscale whois --json`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Identity {
    /// The first DNS label of the node name.
    pub(crate) node: String,
    /// `UserProfile.LoginName`, lowercased. Absent for tagged nodes.
    pub(crate) user: Option<String>,
    pub(crate) tags: Vec<String>,
}

pub(crate) fn parse_whois(json: &str) -> Option<Identity> {
    let v: Value = serde_json::from_str(json).ok()?;
    let full = v.pointer("/Node/Name")?.as_str()?.trim_end_matches('.');
    let node = full
        .split('.')
        .next()
        .filter(|s| !s.is_empty())?
        .to_string();
    let user = v
        .pointer("/UserProfile/LoginName")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty());
    let tags = v
        .pointer("/Node/Tags")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|t| t.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();
    Some(Identity { node, user, tags })
}

/// The decision the login allow list would give this identity: `(decision, reason)`. Only
/// audit: nothing reads this to block a request.
pub(crate) fn would_decide(
    id: Option<&Identity>,
    allow: &[String],
) -> (&'static str, &'static str) {
    let Some(id) = id else {
        return ("deny", "no-whois");
    };
    if allow.is_empty() {
        return ("deny", "allow-list-empty");
    }
    let Some(user) = &id.user else {
        return ("deny", "tagged-node-no-user");
    };
    if allow.iter().any(|a| a == user) {
        ("allow", "matched")
    } else {
        ("deny", "login-not-in-allow-list")
    }
}

/// Caches `tailscale whois` results per peer address. Successes live for 60 seconds, failures are
/// not cached.
pub(crate) struct WhoIs {
    cli: Arc<CliFn>,
    cache: Mutex<HashMap<IpAddr, (Instant, Identity)>>,
}

impl WhoIs {
    pub(crate) fn new(cli: Arc<CliFn>) -> WhoIs {
        WhoIs {
            cli,
            cache: Mutex::new(HashMap::new()),
        }
    }

    pub(crate) fn lookup(&self, ip: IpAddr) -> Option<Identity> {
        let cached = {
            let cache = self.cache.lock().unwrap_or_else(|p| p.into_inner());
            cache
                .get(&ip)
                .filter(|(at, _)| at.elapsed() < WHOIS_TTL)
                .map(|(_, id)| id.clone())
        };
        if cached.is_some() {
            return cached;
        }
        let ip_s = ip.to_string();
        let out = (*self.cli)(&["whois", "--json", ip_s.as_str()], WHOIS_TIMEOUT).ok()?;
        let id = parse_whois(&out)?;
        self.cache
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .insert(ip, (Instant::now(), id.clone()));
        Some(id)
    }
}

/// The daemon log line and the audit record for one direct request. `served` is what the existing
/// `AuthPolicy` decided for the same request.
pub(crate) fn audit_record(
    peer: SocketAddr,
    id: Option<&Identity>,
    allow: &[String],
    served: bool,
    ts_epoch_secs: u64,
) -> (String, Value) {
    let (would, reason) = would_decide(id, allow);
    let served = if served { "allow" } else { "deny" };
    let node = id.map(|i| i.node.as_str()).unwrap_or("-");
    let user = id.and_then(|i| i.user.as_deref()).unwrap_or("-");
    let tags = id
        .filter(|i| !i.tags.is_empty())
        .map(|i| i.tags.join(","))
        .unwrap_or_else(|| "-".to_string());
    let line = format!(
        "direct-bind audit: peer={peer} node={node} user={user} tags={tags} would={would} reason={reason} served={served} enforced=false"
    );
    let record = json!({
        "event": "direct_bind_whois",
        "peer": peer.to_string(),
        "node": id.map(|i| i.node.clone()),
        "user": id.and_then(|i| i.user.clone()),
        "tags": id.map(|i| i.tags.clone()).unwrap_or_default(),
        "would": would,
        "reason": reason,
        "served": served,
        "enforced": false,
        "ts_epoch_secs": ts_epoch_secs,
    });
    (line, record)
}

/// A self-signed certificate and key in PEM, for `name`. Test fixture only.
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

/// One PEM block. The test fixture needs no PEM feature of rcgen.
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

    const STATUS: &str = r#"{"Self":{"DNSName":"node.example.ts.net.","HostName":"node"}}"#;
    const WHOIS_USER: &str = r#"{"Node":{"Name":"node.example.ts.net.","Tags":["tag:example"]},"UserProfile":{"LoginName":"User@Example.com"}}"#;
    const WHOIS_TAGGED: &str = r#"{"Node":{"Name":"box.example.ts.net.","Tags":["tag:example"]}}"#;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("direct-bind-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn default_is_off_and_the_port_is_checked_when_on() {
        assert_eq!(Config::from_values(None, None), Ok(None));
        assert_eq!(Config::from_values(Some("0"), Some("9")), Ok(None));
        assert_eq!(
            Config::from_values(Some("1"), None),
            Ok(Some(Config { port: DEFAULT_PORT }))
        );
        assert_eq!(
            Config::from_values(Some("true"), Some("18443")),
            Ok(Some(Config { port: 18443 }))
        );
        assert!(Config::from_values(Some("1"), Some("0")).is_err());
        assert!(Config::from_values(Some("1"), Some("65536")).is_err());
        assert!(Config::from_values(Some("1"), Some("x")).is_err());
    }

    #[test]
    fn only_tailnet_ipv4_is_accepted() {
        assert!(is_tailnet_ipv4(Ipv4Addr::new(100, 64, 0, 7)));
        assert!(is_tailnet_ipv4(Ipv4Addr::new(100, 127, 255, 1)));
        assert!(!is_tailnet_ipv4(Ipv4Addr::new(100, 128, 0, 1)));
        assert!(!is_tailnet_ipv4(Ipv4Addr::new(192, 168, 0, 5)));
        assert!(!is_tailnet_ipv4(Ipv4Addr::new(0, 0, 0, 0)));
        assert!(!is_tailnet_ipv4(Ipv4Addr::new(127, 0, 0, 1)));
        let fake =
            |_: &[&str], _: Duration| -> Result<String, String> { Ok("192.168.0.5\n".to_string()) };
        assert!(tailnet_ipv4(&fake).is_err());
        let fake =
            |_: &[&str], _: Duration| -> Result<String, String> { Ok("100.64.0.7\n".to_string()) };
        assert_eq!(tailnet_ipv4(&fake), Ok(Ipv4Addr::new(100, 64, 0, 7)));
    }

    #[test]
    fn fqdn_comes_from_self_dnsname_without_the_dot() {
        assert_eq!(
            fqdn_from_status(STATUS),
            Ok("node.example.ts.net".to_string())
        );
        assert!(fqdn_from_status(r#"{"Self":{"DNSName":""}}"#).is_err());
        assert!(fqdn_from_status(r#"{"Self":{"DNSName":"../x"}}"#).is_err());
    }

    #[test]
    fn whois_parses_identity_and_decides_against_the_allow_list() {
        let id = parse_whois(WHOIS_USER).expect("identity");
        assert_eq!(id.node, "node");
        assert_eq!(id.user.as_deref(), Some("user@example.com"));
        assert_eq!(id.tags, vec!["tag:example".to_string()]);
        let tagged = parse_whois(WHOIS_TAGGED).expect("identity");
        assert_eq!(tagged.user, None);
        assert!(parse_whois("not json").is_none());

        let allow = vec!["user@example.com".to_string()];
        assert_eq!(would_decide(None, &allow), ("deny", "no-whois"));
        assert_eq!(would_decide(Some(&id), &[]), ("deny", "allow-list-empty"));
        assert_eq!(
            would_decide(Some(&tagged), &allow),
            ("deny", "tagged-node-no-user")
        );
        assert_eq!(would_decide(Some(&id), &allow), ("allow", "matched"));
        let other = vec!["someone@example.org".to_string()];
        assert_eq!(
            would_decide(Some(&id), &other),
            ("deny", "login-not-in-allow-list")
        );
    }

    #[test]
    fn whois_cache_calls_the_runner_once_for_two_lookups() {
        let calls = Arc::new(Mutex::new(0u32));
        let c = calls.clone();
        let cli: Arc<CliFn> = Arc::new(move |args: &[&str], _| {
            assert_eq!(args[0], "whois");
            *c.lock().unwrap() += 1;
            Ok(WHOIS_USER.to_string())
        });
        let w = WhoIs::new(cli);
        let ip: IpAddr = "100.64.0.9".parse().unwrap();
        assert!(w.lookup(ip).is_some());
        assert!(w.lookup(ip).is_some());
        assert_eq!(*calls.lock().unwrap(), 1);
    }

    #[test]
    fn whois_failures_are_not_cached() {
        let calls = Arc::new(Mutex::new(0u32));
        let c = calls.clone();
        let cli: Arc<CliFn> = Arc::new(move |_: &[&str], _| {
            *c.lock().unwrap() += 1;
            Err("boom".to_string())
        });
        let w = WhoIs::new(cli);
        let ip: IpAddr = "100.64.0.9".parse().unwrap();
        assert!(w.lookup(ip).is_none());
        assert!(w.lookup(ip).is_none());
        assert_eq!(*calls.lock().unwrap(), 2);
    }

    #[test]
    fn audit_line_names_identity_and_decision_without_enforcing() {
        let id = parse_whois(WHOIS_USER).unwrap();
        let allow = vec!["user@example.com".to_string()];
        let peer: SocketAddr = "100.64.0.9:5555".parse().unwrap();
        let (line, record) = audit_record(peer, Some(&id), &allow, false, 1_700);
        assert_eq!(
            line,
            "direct-bind audit: peer=100.64.0.9:5555 node=node user=user@example.com tags=tag:example would=allow reason=matched served=deny enforced=false"
        );
        assert_eq!(record["event"], "direct_bind_whois");
        assert_eq!(record["enforced"], false);
        assert_eq!(record["would"], "allow");
    }

    #[test]
    fn issued_files_are_private_and_renewal_reports_no_change() {
        let dir = tmp("issue").join("direct-bind");
        let bytes = self_signed_pem("node.example.ts.net");
        let cli: Arc<CliFn> = {
            let bytes = bytes.clone();
            Arc::new(move |args: &[&str], _| {
                let crt = args[args.iter().position(|a| *a == "--cert-file").unwrap() + 1];
                let key = args[args.iter().position(|a| *a == "--key-file").unwrap() + 1];
                fs::write(crt, &bytes.0).unwrap();
                fs::write(key, &bytes.1).unwrap();
                Ok(String::new())
            })
        };
        let fqdn = "node.example.ts.net";
        assert_eq!(issue_or_renew(&*cli, &dir, fqdn), Ok(true));
        let (crt, key) = cert_paths(&dir, fqdn);
        assert_eq!(
            fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
            0o700
        );
        assert_eq!(
            fs::metadata(&crt).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(
            fs::metadata(&key).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(issue_or_renew(&*cli, &dir, fqdn), Ok(false));
        let _ = load_server_config(&dir, fqdn).expect("server config loads");
        let _ = fs::remove_dir_all(dir.parent().unwrap());
    }

    #[test]
    fn a_failed_issue_leaves_the_live_files_alone() {
        let dir = tmp("fail");
        let bytes = self_signed_pem("node.example.ts.net");
        let good: Arc<CliFn> = {
            let bytes = bytes.clone();
            Arc::new(move |args: &[&str], _| {
                let crt = args[args.iter().position(|a| *a == "--cert-file").unwrap() + 1];
                let key = args[args.iter().position(|a| *a == "--key-file").unwrap() + 1];
                fs::write(crt, &bytes.0).unwrap();
                fs::write(key, &bytes.1).unwrap();
                Ok(String::new())
            })
        };
        let fqdn = "node.example.ts.net";
        issue_or_renew(&*good, &dir, fqdn).unwrap();
        let (crt, _) = cert_paths(&dir, fqdn);
        let before = fs::read(&crt).unwrap();
        let bad: Arc<CliFn> = Arc::new(|_: &[&str], _| Err("no certificate".to_string()));
        assert!(issue_or_renew(&*bad, &dir, fqdn).is_err());
        assert_eq!(fs::read(&crt).unwrap(), before);
        assert!(!dir.join(".staging").join(format!("{fqdn}.crt")).exists());
        let _ = fs::remove_dir_all(&dir);
    }
}
