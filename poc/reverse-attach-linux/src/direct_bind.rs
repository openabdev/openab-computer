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
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock};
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
/// How often the address thread reads the tailnet address. It runs apart from certificate renewal, so a
/// changed address is noticed within this period. `http.rs` uses it as the bind loop's receive timeout.
pub(crate) const ADDRESS_RETRY_EVERY: Duration = Duration::from_secs(30);
const CLI_TIMEOUT: Duration = Duration::from_secs(60);
const WHOIS_TIMEOUT: Duration = Duration::from_secs(2);
const WHOIS_TTL: Duration = Duration::from_secs(60);
/// A failed lookup is remembered this long, so repeated failing requests do not each start a CLI process.
const WHOIS_FAILURE_TTL: Duration = Duration::from_secs(5);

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

/// `<fqdn>.pem` inside `dir`: the certificate chain and the private key in one PEM file. One file
/// means one rename installs the pair, so no reader can see a new certificate with an old key.
pub(crate) fn bundle_path(dir: &Path, fqdn: &str) -> PathBuf {
    dir.join(format!("{fqdn}.pem"))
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

/// Writes `bytes` into a new file with mode 0600 from the start, replacing any old file at `p`.
fn write_private(p: &Path, bytes: &[u8]) -> Result<(), String> {
    use std::os::unix::fs::OpenOptionsExt;
    let _ = fs::remove_file(p);
    let mut f = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(p)
        .map_err(|e| format!("create {}: {e}", p.display()))?;
    f.write_all(bytes)
        .map_err(|e| format!("write {}: {e}", p.display()))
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

/// Runs `tailscale cert` into `.staging/` and installs the resulting bundle over the live one with a
/// single rename. Returns `true` when the bytes differ from the live bundle (or there is none). On any
/// error the live bundle is untouched, and the staging files are removed.
pub(crate) fn issue_or_renew(cli: &CliFn, dir: &Path, fqdn: &str) -> Result<bool, String> {
    if !valid_fqdn(fqdn) {
        return Err("invalid FQDN for certificate".to_string());
    }
    ensure_private_dir(dir)?;
    let staging = dir.join(".staging");
    ensure_private_dir(&staging)?;
    let stage_crt = staging.join(format!("{fqdn}.crt"));
    let stage_key = staging.join(format!("{fqdn}.key"));
    let stage_pem = staging.join(format!("{fqdn}.pem"));
    let live = bundle_path(dir, fqdn);

    let outcome = stage_bundle(cli, &stage_crt, &stage_key, &stage_pem, fqdn).and_then(|bundle| {
        let changed = fs::read(&live).ok().as_deref() != Some(&bundle[..]);
        fs::rename(&stage_pem, &live).map_err(|e| format!("install certificate bundle: {e}"))?;
        Ok(changed)
    });
    for p in [&stage_crt, &stage_key, &stage_pem] {
        let _ = fs::remove_file(p);
    }
    outcome
}

/// Issues into the staging paths and writes the bundle (chain, then key) to `stage_pem`. The bundle
/// is validated before it is written: it must parse, and the key must match the leaf certificate.
fn stage_bundle(
    cli: &CliFn,
    crt: &Path,
    key: &Path,
    pem: &Path,
    fqdn: &str,
) -> Result<Vec<u8>, String> {
    for p in [crt, key, pem] {
        let _ = fs::remove_file(p);
    }
    cli(
        &[
            "cert",
            "--cert-file",
            path_str(crt)?,
            "--key-file",
            path_str(key)?,
            fqdn,
        ],
        CLI_TIMEOUT,
    )
    .map_err(|e| format!("tailscale cert: {e}"))?;
    set_private(crt)?;
    set_private(key)?;
    let mut bundle = fs::read(crt).map_err(|e| format!("read certificate: {e}"))?;
    if !bundle.ends_with(b"\n") {
        bundle.push(b'\n');
    }
    bundle.extend_from_slice(&fs::read(key).map_err(|e| format!("read key: {e}"))?);
    server_config(&bundle)?;
    write_private(pem, &bundle)?;
    Ok(bundle)
}

/// The TLS server config from a PEM bundle. `with_single_cert` rejects a key that does not match
/// the certificate. Errors never include key bytes.
fn server_config(pem: &[u8]) -> Result<Arc<ServerConfig>, String> {
    let (certs, key) = load_pem(pem, pem)?;
    let cfg = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .map_err(|e| format!("certificate and key do not match: {e}"))?;
    Ok(Arc::new(cfg))
}

/// `"old -> new"` when the node name changed since the last step, for the log line.
pub(crate) fn name_change(prev: &Option<String>, now: &str) -> Option<String> {
    match prev {
        Some(p) if p != now => Some(format!("{p} -> {now}")),
        _ => None,
    }
}

/// One renewal step: read the FQDN, issue or renew, then load the live bundle when its bytes differ
/// from the bytes last loaded. Comparing with the loaded bytes, not with this run's `changed`, means a
/// load that failed after the bundle was renamed into place is retried on the next run. The FQDN is
/// read on every step, so a renamed node gets a certificate for its new name.
pub(crate) fn renew_once(
    cli: &CliFn,
    dir: &Path,
    last_name: &mut Option<String>,
    loaded: &mut Option<Vec<u8>>,
    holder: &Holder,
    load: impl Fn(&[u8]) -> Result<Arc<ServerConfig>, String>,
) -> Result<bool, String> {
    let name = fqdn(cli)?;
    let prev = last_name.clone();
    if let Some(change) = name_change(&prev, &name) {
        eprintln!("direct-bind: certificate name changed {change}");
    }
    let changed = issue_or_renew(cli, dir, &name)?;
    let bundle = fs::read(bundle_path(dir, &name)).map_err(|e| format!("read certificate: {e}"))?;
    if loaded.as_deref() != Some(&bundle[..]) {
        let cfg = load(&bundle)?;
        *holder.write().unwrap_or_else(|p| p.into_inner()) = Some(cfg);
        *loaded = Some(bundle);
    }
    // The listener holds the live identity in memory now, so bundles of retired names can go. A failed step
    // returns above, so an old bundle stays until the new one is serving. A restart can leave a retired name's
    // bundle behind, which the in-process removal never sees, so the sweep covers the directory.
    sweep_retired_bundles(dir, &bundle_path(dir, &name));
    *last_name = Some(name);
    Ok(changed)
}

/// Removes every `*.pem` in `dir` except `live`. Errors are ignored: a bundle that stays is retried on the next run.
fn sweep_retired_bundles(dir: &Path, live: &Path) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().is_some_and(|ext| ext == "pem") && path != live {
            let _ = fs::remove_file(path);
        }
    }
}

/// How long the renewal thread sleeps after a certificate step: twelve hours after a renewal, ten minutes after
/// a failed step. The tailnet address is read on its own schedule (`address_tick`), so this wait depends only on
/// the certificate result.
pub(crate) fn renewal_wait(renewed: bool) -> Duration {
    if renewed {
        RENEW_EVERY
    } else {
        RETRY_EVERY
    }
}

/// One certificate step. Returns how long to sleep before the next one.
pub(crate) fn renewal_tick(
    cli: &CliFn,
    dir: &Path,
    last_name: &mut Option<String>,
    loaded: &mut Option<Vec<u8>>,
    holder: &Holder,
    load: impl Fn(&[u8]) -> Result<Arc<ServerConfig>, String>,
) -> Duration {
    let step = renew_once(cli, dir, last_name, loaded, holder, load);
    match &step {
        Ok(changed) => {
            if *changed {
                eprintln!("direct-bind: certificate installed or renewed");
            }
        }
        Err(e) => eprintln!("direct-bind: certificate not updated: {e}"),
    }
    renewal_wait(step.is_ok())
}

/// One address read: sends the tailnet address on `addr_tx` when it reads. A failed read sends nothing, so the
/// bind loop keeps the last good address. `false` when the bind loop has stopped.
pub(crate) fn address_tick(cli: &CliFn, addr_tx: &std::sync::mpsc::Sender<Ipv4Addr>) -> bool {
    match tailnet_ipv4(cli) {
        Ok(ip) => addr_tx.send(ip).is_ok(),
        Err(e) => {
            eprintln!("direct-bind: tailnet address not read: {e}");
            true
        }
    }
}

/// Starts two threads. The certificate thread runs at once, then every 12 hours, or every 10 minutes after a
/// failed step. A failed step keeps the installed identity. The address thread reads the tailnet IPv4 every
/// `ADDRESS_RETRY_EVERY` and sends it on `addr_tx`, and it stops when the bind loop does. Neither waits on the
/// other, so a slow or failing certificate step does not delay an address change.
/// Stops both renewal threads when dropped.
#[must_use]
pub(crate) struct RenewalGuard {
    stop: Arc<(Mutex<bool>, Condvar)>,
}

impl Drop for RenewalGuard {
    fn drop(&mut self) {
        let (lock, cv) = &*self.stop;
        if let Ok(mut stopped) = lock.lock() {
            *stopped = true;
            cv.notify_all();
        }
    }
}

/// Sleeps for `dur`, returning `true` if a stop was requested before `dur` elapsed.
fn wait_or_stop(stop: &(Mutex<bool>, Condvar), dur: Duration) -> bool {
    let (lock, cv) = stop;
    let Ok(guard) = lock.lock() else {
        return true;
    };
    if *guard {
        return true;
    }
    let (guard, _) = cv
        .wait_timeout_while(guard, dur, |stopped| !*stopped)
        .unwrap_or_else(|p| p.into_inner());
    *guard
}

pub(crate) fn spawn_renewal(
    holder: Holder,
    cli: Arc<CliFn>,
    dir: PathBuf,
    addr_tx: std::sync::mpsc::Sender<Ipv4Addr>,
) -> RenewalGuard {
    let stop = Arc::new((Mutex::new(false), Condvar::new()));
    let address_cli = cli.clone();
    let install_tx = addr_tx.clone();
    let addr_stop = stop.clone();
    thread::spawn(move || loop {
        if !address_tick(&*address_cli, &addr_tx) {
            return;
        }
        if wait_or_stop(&addr_stop, ADDRESS_RETRY_EVERY) {
            return;
        }
    });
    let cert_stop = stop.clone();
    thread::spawn(move || {
        let mut last_name: Option<String> = None;
        let mut loaded: Option<Vec<u8>> = None;
        loop {
            if wait_or_stop(&cert_stop, Duration::ZERO) {
                return;
            }
            let first_identity = loaded.is_none();
            let wait = renewal_tick(
                &*cli,
                &dir,
                &mut last_name,
                &mut loaded,
                &holder,
                server_config,
            );
            // The bind loop ignores an address until an identity is installed, so an address read before the first
            // install would wait for the next address tick (30 s). Reading it again now wakes the bind loop at once.
            if first_identity && loaded.is_some() && !address_tick(&*cli, &install_tx) {
                return;
            }
            if wait_or_stop(&cert_stop, wait) {
                return;
            }
        }
    });
    RenewalGuard { stop }
}

/// What the bind loop does with the address the renewal thread reported.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum BindAction {
    /// The listener already serves this address.
    Keep,
    /// Bind (or rebind) to the reported address.
    Bind,
}

pub(crate) fn bind_action(bound: Option<Ipv4Addr>, reported: Ipv4Addr) -> BindAction {
    if bound == Some(reported) {
        BindAction::Keep
    } else {
        BindAction::Bind
    }
}

/// A caller identity from `tailscale whois --json`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Identity {
    /// The first DNS label of the node name.
    pub(crate) node: String,
    /// `UserProfile.LoginName`, lowercased. Absent for a tagged node, whatever its profile says.
    pub(crate) user: Option<String>,
    pub(crate) tags: Vec<String>,
}

pub(crate) fn parse_whois(json: &str) -> Option<Identity> {
    let v: Value = serde_json::from_str(json).ok()?;
    let full = v.pointer("/Node/Name")?.as_str()?.trim_matches('.');
    let node = full
        .split('.')
        .next()
        .filter(|s| !s.is_empty())?
        .to_string();
    let tags: Vec<String> = v
        .pointer("/Node/Tags")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|t| t.as_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();
    // A tagged node reports the shared `tagged-devices` profile, which is not a person, so only an
    // untagged node has a user.
    let user = if tags.is_empty() {
        v.pointer("/UserProfile/LoginName")
            .and_then(Value::as_str)
            .map(|s| s.trim().to_lowercase())
            .filter(|s| !s.is_empty())
    } else {
        None
    };
    Some(Identity { node, user, tags })
}

/// The decision the login allow list would give this identity: `(decision, reason)`. Only
/// audit: nothing reads this to block a request.
pub(crate) fn would_decide(
    id: Option<&Identity>,
    allow: &[String],
) -> (&'static str, &'static str) {
    // An empty allow list means the policy does not check identity, so nothing would be denied.
    if allow.is_empty() {
        return ("allow", "identity-not-required");
    }
    let Some(id) = id else {
        return ("deny", "no-whois");
    };
    let Some(user) = &id.user else {
        return ("deny", "tagged-node-no-user");
    };
    if allow.iter().any(|a| a == user) {
        ("allow", "matched")
    } else {
        ("deny", "login-not-in-allow-list")
    }
}

/// One cached lookup: when it was stored, how long it stays fresh, and the identity (None for a failure).
type WhoIsEntry = (Instant, Duration, Option<Identity>);

/// Caches `tailscale whois` results per peer address. Successes live for 60 seconds, failures for 5.
/// Lookups are serialised per address: concurrent misses for one address wait and then read the cache,
/// while lookups for different addresses run at the same time. Callers run this off the response path.
///
/// Step 3 contract (openabdev/openab-computer#257): step 3 must fail closed on every non-success result (no identity,
/// a failed or timed-out CLI call, or no CLI). It must not reuse this positive cache without node-key-based
/// invalidation or a much shorter TTL. It must pass the verified identity into the shared `AuthPolicy` decision rather
/// than enforcing `would_decide` directly.
pub(crate) struct WhoIs {
    cli: Arc<CliFn>,
    runs: Mutex<HashMap<IpAddr, Arc<Mutex<()>>>>,
    cache: Mutex<HashMap<IpAddr, WhoIsEntry>>,
    pub(crate) audit: Arc<SlotQueue>,
}

/// Audit threads that may run at once. The Swift side (`DirectBindAuditQueue`) uses the same cap.
pub(crate) const AUDIT_CAP: usize = 32;

/// Bounds the work that direct requests start: audit threads (cap `AUDIT_CAP`) and connection
/// threads (cap `http::DIRECT_CONN_CAP`). A caller takes a slot before it spawns its thread, and the
/// slot is freed when that thread ends. When no slot is free the work is refused and counted: an audit
/// record is dropped, or a connection is closed.
pub(crate) struct SlotQueue {
    cap: usize,
    running: AtomicUsize,
    dropped: AtomicU64,
}

/// One running audit. Dropping it frees the slot.
pub(crate) struct Slot(Arc<SlotQueue>);

impl SlotQueue {
    pub(crate) fn new(cap: usize) -> Arc<SlotQueue> {
        Arc::new(SlotQueue {
            cap,
            running: AtomicUsize::new(0),
            dropped: AtomicU64::new(0),
        })
    }

    /// Takes a slot, or refuses and counts the refusal. A refusal returns the running total, from the same
    /// atomic update that counted it, so concurrent refusals each see a distinct number.
    pub(crate) fn try_acquire(self: &Arc<Self>) -> Result<Slot, u64> {
        // The check and the increment are one compare-and-swap, so a refused caller never raises `running`.
        let mut held = self.running.load(Ordering::SeqCst);
        loop {
            if held >= self.cap {
                return Err(self.dropped.fetch_add(1, Ordering::SeqCst) + 1);
            }
            match self.running.compare_exchange_weak(
                held,
                held + 1,
                Ordering::SeqCst,
                Ordering::SeqCst,
            ) {
                Ok(_) => return Ok(Slot(self.clone())),
                Err(now) => held = now,
            }
        }
    }

    /// Audit records dropped because the queue was full. Only the tests read it.
    #[cfg(test)]
    pub(crate) fn dropped(&self) -> u64 {
        self.dropped.load(Ordering::SeqCst)
    }

    /// Slots held right now.
    #[cfg(test)]
    pub(crate) fn running(&self) -> usize {
        self.running.load(Ordering::SeqCst)
    }
}

/// Whether a drop with running total `n` is logged: the 1st, 2nd, 4th, 8th, ... drop. A flood
/// leaves a bounded trail. The audit record for the same total holds the same count.
pub(crate) fn logs_drop_at(n: u64) -> bool {
    n.is_power_of_two()
}

/// The audit-log record for a drop that brought the running total to `dropped`.
pub(crate) fn drop_record(dropped: u64, ts_epoch_secs: u64) -> Value {
    json!({
        "event": "direct_bind_audit_dropped",
        "dropped": dropped,
        "ts_epoch_secs": ts_epoch_secs,
    })
}

impl Drop for Slot {
    fn drop(&mut self) {
        self.0.running.fetch_sub(1, Ordering::SeqCst);
    }
}

impl WhoIs {
    pub(crate) fn new(cli: Arc<CliFn>) -> WhoIs {
        WhoIs {
            cli,
            runs: Mutex::new(HashMap::new()),
            cache: Mutex::new(HashMap::new()),
            audit: SlotQueue::new(AUDIT_CAP),
        }
    }

    /// A cached answer that is still fresh: `Some(None)` is a cached failure.
    fn fresh(&self, ip: IpAddr) -> Option<Option<Identity>> {
        let cache = self.cache.lock().unwrap_or_else(|p| p.into_inner());
        cache
            .get(&ip)
            .filter(|(at, ttl, _)| at.elapsed() < *ttl)
            .map(|(_, _, id)| id.clone())
    }

    pub(crate) fn lookup(&self, ip: IpAddr) -> Option<Identity> {
        if let Some(hit) = self.fresh(ip) {
            return hit;
        }
        // The clone is taken under the `runs` lock, so `release_gate` sees every waiter that holds it.
        let gate = {
            let mut runs = self.runs.lock().unwrap_or_else(|p| p.into_inner());
            runs.entry(ip)
                .or_insert_with(|| Arc::new(Mutex::new(())))
                .clone()
        };
        let id = {
            let _run = gate.lock().unwrap_or_else(|p| p.into_inner());
            match self.fresh(ip) {
                Some(hit) => hit,
                None => self.query(ip),
            }
        };
        self.release_gate(ip, gate);
        id
    }

    /// Runs `tailscale whois` for `ip` and caches the answer, success or failure.
    fn query(&self, ip: IpAddr) -> Option<Identity> {
        let ip_s = ip.to_string();
        let (ttl, id) = match (*self.cli)(&["whois", "--json", ip_s.as_str()], WHOIS_TIMEOUT)
            .ok()
            .and_then(|out| parse_whois(&out))
        {
            Some(id) => (WHOIS_TTL, Some(id)),
            None => (WHOIS_FAILURE_TTL, None),
        };
        let mut cache = self.cache.lock().unwrap_or_else(|p| p.into_inner());
        // Drop entries past their TTL, so the map holds only peers seen within the last minute.
        cache.retain(|_, (at, ttl, _)| at.elapsed() < *ttl);
        cache.insert(ip, (Instant::now(), ttl, id.clone()));
        id
    }

    /// Removes the gate for `ip` when no other caller needs it. The map and this caller's `gate`
    /// are the only strong references at count 2. Any waiter cloned the gate before this point, so
    /// its count is above 2 and the gate stays. A removed gate has no waiter and no later clone.
    ///
    /// `gate` is dropped while the `runs` lock is still held. If it were dropped after the lock, two
    /// callers could each see a count of 3 under the lock, both keep the entry, and then drop their
    /// clones with nothing left to remove it.
    fn release_gate(&self, ip: IpAddr, gate: Arc<Mutex<()>>) {
        let mut runs = self.runs.lock().unwrap_or_else(|p| p.into_inner());
        if Arc::strong_count(&gate) == 2 {
            runs.remove(&ip);
        }
        drop(gate);
    }
}

/// The daemon log line and the audit record for one direct request. The field is `auth`, the result of the
/// auth policy, with three values:
/// - `allow`: the request passed auth. The route then answers whatever it answers, including 400 for an
///   invalid attach body and 404 for an unknown route, and the record still says `allow`.
/// - `deny`: auth refused the request (401).
/// - `not-found`: the request passed auth but named an MCP session this daemon does not hold (404).
///
/// The status of the response is not part of this field. `enforced` is always false.
///
/// An unknown path differs from the Swift build. Swift labels it `not-found` before the auth check. Rust runs auth
/// first, so the label is `allow` or `deny`, and the unknown path then answers 404. The two builds therefore give
/// different `auth` values for the same unknown-path request. This is documented, not changed.
pub(crate) fn audit_record(
    peer: SocketAddr,
    id: Option<&Identity>,
    allow: &[String],
    auth: &str,
    ts_epoch_secs: u64,
) -> (String, Value) {
    let (would, reason) = would_decide(id, allow);
    let node = id.map(|i| i.node.as_str()).unwrap_or("-");
    let user = id.and_then(|i| i.user.as_deref()).unwrap_or("-");
    let tags = id
        .filter(|i| !i.tags.is_empty())
        .map(|i| i.tags.join(","))
        .unwrap_or_else(|| "-".to_string());
    let line = format!(
        "direct-bind audit: peer={peer} node={node} user={user} tags={tags} would={would} reason={reason} auth={auth} enforced=false"
    );
    let record = json!({
        "event": "direct_bind_whois",
        "peer": peer.to_string(),
        "node": id.map(|i| i.node.clone()),
        "user": id.and_then(|i| i.user.clone()),
        "tags": id.map(|i| i.tags.clone()).unwrap_or_default(),
        "would": would,
        "reason": reason,
        "auth": auth,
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
    const WHOIS_USER: &str = r#"{"Node":{"Name":"node.example.ts.net."},"UserProfile":{"LoginName":"User@Example.com"}}"#;
    const WHOIS_TAGGED: &str = r#"{"Node":{"Name":"box.example.ts.net.","Tags":["tag:example"]},"UserProfile":{"LoginName":"tagged-devices"}}"#;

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
            |_: &[&str], _: Duration| -> Result<String, String> { Ok("192.0.2.5\n".to_string()) };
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
        assert!(id.tags.is_empty());
        // The tagged profile is the shared `tagged-devices` login, not a user, even when it is listed.
        let tagged = parse_whois(WHOIS_TAGGED).expect("identity");
        assert_eq!(tagged.user, None);
        assert_eq!(tagged.tags, vec!["tag:example".to_string()]);
        assert!(parse_whois("not json").is_none());
        // Dots at both ends are trimmed, as the Swift parser does, so the audit names match.
        let dotted = parse_whois(r#"{"Node":{"Name":".a.b."}}"#).expect("identity");
        assert_eq!(dotted.node, "a");
        assert!(parse_whois(r#"{"Node":{"Name":"..."}}"#).is_none());

        let allow = vec!["user@example.com".to_string()];
        assert_eq!(would_decide(None, &allow), ("deny", "no-whois"));
        assert_eq!(
            would_decide(Some(&id), &[]),
            ("allow", "identity-not-required")
        );
        assert_eq!(would_decide(None, &[]), ("allow", "identity-not-required"));
        assert_eq!(
            would_decide(Some(&tagged), &allow),
            ("deny", "tagged-node-no-user")
        );
        let tagged_allowed = vec!["tagged-devices".to_string()];
        assert_eq!(
            would_decide(Some(&tagged), &tagged_allowed),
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
    fn whois_failures_are_cached_briefly() {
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
        assert_eq!(
            *calls.lock().unwrap(),
            1,
            "a failure is served from the cache"
        );
    }

    #[test]
    fn concurrent_misses_for_one_address_run_the_cli_once() {
        let calls = Arc::new(Mutex::new(0u32));
        let c = calls.clone();
        let cli: Arc<CliFn> = Arc::new(move |_: &[&str], _| {
            *c.lock().unwrap() += 1;
            thread::sleep(Duration::from_millis(50));
            Err("boom".to_string())
        });
        let w = Arc::new(WhoIs::new(cli));
        let ip: IpAddr = "100.64.0.9".parse().unwrap();
        let workers: Vec<_> = (0..8)
            .map(|_| {
                let w = w.clone();
                thread::spawn(move || w.lookup(ip))
            })
            .collect();
        for t in workers {
            assert!(t.join().unwrap().is_none());
        }
        assert_eq!(*calls.lock().unwrap(), 1);
        assert!(
            w.runs.lock().unwrap().is_empty(),
            "a gate outlived its lookups"
        );
    }

    #[test]
    fn a_slow_lookup_for_one_address_does_not_hold_up_another() {
        use std::sync::atomic::{AtomicBool, Ordering};
        let gate = Arc::new((Mutex::new(false), std::sync::Condvar::new()));
        let entered = Arc::new(AtomicBool::new(false));
        let (g, e) = (gate.clone(), entered.clone());
        let cli: Arc<CliFn> = Arc::new(move |args: &[&str], _| {
            if args[2] == "100.64.0.1" {
                e.store(true, Ordering::SeqCst);
                let (lock, cv) = &*g;
                let mut open = lock.lock().unwrap();
                while !*open {
                    open = cv.wait(open).unwrap();
                }
            }
            Err("boom".to_string())
        });
        let w = Arc::new(WhoIs::new(cli));
        let slow = {
            let w = w.clone();
            thread::spawn(move || w.lookup("100.64.0.1".parse().unwrap()))
        };
        while !entered.load(Ordering::SeqCst) {
            thread::sleep(Duration::from_millis(1));
        }
        let (tx, rx) = std::sync::mpsc::channel();
        let other = w.clone();
        thread::spawn(move || {
            let _ = tx.send(other.lookup("100.64.0.2".parse().unwrap()));
        });
        let fast = rx.recv_timeout(Duration::from_secs(5));
        {
            let (lock, cv) = &*gate;
            *lock.lock().unwrap() = true;
            cv.notify_all();
        }
        assert!(
            fast.is_ok(),
            "the lookup for another address waited behind the blocked one"
        );
        assert!(slow.join().unwrap().is_none());
    }

    #[test]
    fn gates_are_removed_once_lookups_finish() {
        let cli: Arc<CliFn> = Arc::new(|_: &[&str], _| Err("boom".to_string()));
        let w = WhoIs::new(cli);
        for ip in ["100.64.0.1", "100.64.0.2", "100.64.0.3"] {
            assert!(w.lookup(ip.parse().unwrap()).is_none());
        }
        assert!(
            w.runs.lock().unwrap().is_empty(),
            "a gate outlived its lookup"
        );
    }

    #[test]
    fn audit_queue_drops_and_counts_when_full() {
        let q = SlotQueue::new(2);
        let a = q.try_acquire().expect("first slot");
        let _b = q.try_acquire().expect("second slot");
        assert!(q.try_acquire().is_err(), "a full queue took a third slot");
        assert_eq!(q.dropped(), 1);
        drop(a);
        assert!(q.try_acquire().is_ok(), "a freed slot was not reused");
        assert_eq!(q.dropped(), 1);
    }

    #[test]
    fn expired_whois_entries_are_pruned_on_insert() {
        let cli: Arc<CliFn> = Arc::new(|_: &[&str], _| Err("boom".to_string()));
        let w = WhoIs::new(cli);
        let old: IpAddr = "100.64.0.1".parse().unwrap();
        let fresh: IpAddr = "100.64.0.2".parse().unwrap();
        // A zero TTL makes this entry expired as soon as it is stored.
        w.cache
            .lock()
            .unwrap()
            .insert(old, (Instant::now(), Duration::ZERO, None));
        assert!(w.lookup(fresh).is_none());
        let cache = w.cache.lock().unwrap();
        assert!(!cache.contains_key(&old), "an expired entry was kept");
        assert!(cache.contains_key(&fresh));
    }

    #[test]
    fn audit_line_names_identity_and_decision_without_enforcing() {
        let id = parse_whois(WHOIS_USER).unwrap();
        let allow = vec!["user@example.com".to_string()];
        let peer: SocketAddr = "100.64.0.9:5555".parse().unwrap();
        let (line, record) = audit_record(peer, Some(&id), &allow, "deny", 1_700);
        assert_eq!(
            line,
            "direct-bind audit: peer=100.64.0.9:5555 node=node user=user@example.com tags=- would=allow reason=matched auth=deny enforced=false"
        );
        assert_eq!(record["event"], "direct_bind_whois");
        assert_eq!(record["enforced"], false);
        assert_eq!(record["would"], "allow");
    }

    /// A runner that writes the given PEM pair to the `--cert-file` and `--key-file` paths.
    fn pair_runner(crt: Vec<u8>, key: Vec<u8>) -> Arc<CliFn> {
        Arc::new(move |args: &[&str], _| {
            if args[0] == "status" {
                return Ok(STATUS.to_string());
            }
            let at = |flag: &str| args[args.iter().position(|a| *a == flag).unwrap() + 1];
            fs::write(at("--cert-file"), &crt).unwrap();
            fs::write(at("--key-file"), &key).unwrap();
            Ok(String::new())
        })
    }

    #[test]
    fn issued_bundle_is_private_and_renewal_reports_no_change() {
        let dir = tmp("issue").join("direct-bind");
        let (crt, key) = self_signed_pem("node.example.ts.net");
        let cli = pair_runner(crt, key);
        let fqdn = "node.example.ts.net";
        assert_eq!(issue_or_renew(&*cli, &dir, fqdn), Ok(true));
        let live = bundle_path(&dir, fqdn);
        assert_eq!(
            fs::metadata(&dir).unwrap().permissions().mode() & 0o777,
            0o700
        );
        assert_eq!(
            fs::metadata(&live).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert!(!dir.join(format!("{fqdn}.crt")).exists());
        assert!(!dir.join(format!("{fqdn}.key")).exists());
        assert_eq!(issue_or_renew(&*cli, &dir, fqdn), Ok(false));
        let _ = server_config(&fs::read(&live).unwrap()).expect("server config loads");
        let _ = fs::remove_dir_all(dir.parent().unwrap());
    }

    #[test]
    fn a_failed_load_is_retried_until_it_succeeds() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let dir = tmp("retry");
        let fqdn = "node.example.ts.net";
        let (crt, key) = self_signed_pem(fqdn);
        let cli = pair_runner(crt, key);
        let holder: Holder = Arc::new(RwLock::new(None));
        let mut last_name = Some(fqdn.to_string());
        let mut loaded: Option<Vec<u8>> = None;
        let loads = AtomicUsize::new(0);
        // Fault injection: the first load fails after the bundle was renamed into place.
        let flaky = |pem: &[u8]| {
            if loads.fetch_add(1, Ordering::SeqCst) == 0 {
                return Err("load failed once".to_string());
            }
            server_config(pem)
        };
        assert!(renew_once(&*cli, &dir, &mut last_name, &mut loaded, &holder, &flaky).is_err());
        assert!(holder.read().unwrap().is_none());
        // The bytes on disk are unchanged on the retry, yet the bundle is still loaded.
        assert_eq!(
            renew_once(&*cli, &dir, &mut last_name, &mut loaded, &holder, &flaky),
            Ok(false)
        );
        assert!(holder.read().unwrap().is_some());
        assert_eq!(
            renew_once(&*cli, &dir, &mut last_name, &mut loaded, &holder, &flaky),
            Ok(false)
        );
        assert_eq!(
            loads.load(Ordering::SeqCst),
            2,
            "a loaded bundle is not loaded again"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_failed_issue_leaves_the_live_bundle_alone() {
        let dir = tmp("fail");
        let (crt, key) = self_signed_pem("node.example.ts.net");
        let fqdn = "node.example.ts.net";
        issue_or_renew(&*pair_runner(crt, key), &dir, fqdn).unwrap();
        let live = bundle_path(&dir, fqdn);
        let before = fs::read(&live).unwrap();
        // Fault injection: the CLI writes the certificate and then fails before the key is written.
        let (crt2, _) = self_signed_pem("node.example.ts.net");
        let partial: Arc<CliFn> = Arc::new(move |args: &[&str], _| {
            let at = args[args.iter().position(|a| *a == "--cert-file").unwrap() + 1];
            fs::write(at, &crt2).unwrap();
            Err("interrupted".to_string())
        });
        assert!(issue_or_renew(&*partial, &dir, fqdn).is_err());
        assert_eq!(fs::read(&live).unwrap(), before);
        assert!(!dir.join(".staging").join(format!("{fqdn}.pem")).exists());
        assert!(!dir.join(".staging").join(format!("{fqdn}.crt")).exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_key_that_does_not_match_the_certificate_is_refused() {
        let dir = tmp("mismatch");
        let fqdn = "node.example.ts.net";
        let (crt, key) = self_signed_pem(fqdn);
        issue_or_renew(&*pair_runner(crt, key), &dir, fqdn).unwrap();
        let live = bundle_path(&dir, fqdn);
        let before = fs::read(&live).unwrap();
        let (new_crt, _) = self_signed_pem(fqdn);
        let (_, other_key) = self_signed_pem(fqdn);
        let mismatched = pair_runner(new_crt, other_key);
        let err = issue_or_renew(&*mismatched, &dir, fqdn).unwrap_err();
        assert!(err.contains("do not match"), "{err}");
        assert_eq!(fs::read(&live).unwrap(), before);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn gate_stays_while_another_clone_is_held_in_either_order() {
        // Deterministic: the test holds both clones and releases them in each order. The entry must
        // stay while one clone is still held, and go when the last one is released.
        for first_is_a in [true, false] {
            let cli: Arc<CliFn> = Arc::new(|_: &[&str], _| Err("boom".to_string()));
            let w = WhoIs::new(cli);
            let ip: IpAddr = "100.64.0.5".parse().unwrap();
            let gate: Arc<Mutex<()>> = Arc::new(Mutex::new(()));
            w.runs.lock().unwrap().insert(ip, gate.clone());
            let (a, b) = (gate.clone(), gate.clone());
            drop(gate); // the map, `a` and `b` hold the gate: count 3
            let (first, second) = if first_is_a { (a, b) } else { (b, a) };
            w.release_gate(ip, first);
            assert!(
                w.runs.lock().unwrap().contains_key(&ip),
                "a clone is still held (first_is_a={first_is_a})"
            );
            w.release_gate(ip, second);
            assert!(
                w.runs.lock().unwrap().is_empty(),
                "the last clone left, so the gate map is empty (first_is_a={first_is_a})"
            );
        }
    }

    #[test]
    fn renewal_follows_a_changed_fqdn() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let dir = tmp("rename");
        let (crt, key) = self_signed_pem("b.example.ts.net");
        let statuses = AtomicUsize::new(0);
        // `status` answers name a on the first call and name b after that. `cert` writes the pair.
        let cli: Arc<CliFn> = Arc::new(move |args: &[&str], _| {
            if args[0] == "status" {
                let name = if statuses.fetch_add(1, Ordering::SeqCst) == 0 {
                    "a"
                } else {
                    "b"
                };
                return Ok(format!(
                    r#"{{"Self":{{"DNSName":"{name}.example.ts.net."}}}}"#
                ));
            }
            let at = |flag: &str| args[args.iter().position(|a| *a == flag).unwrap() + 1];
            fs::write(at("--cert-file"), &crt).unwrap();
            fs::write(at("--key-file"), &key).unwrap();
            Ok(String::new())
        });
        let holder: Holder = Arc::new(RwLock::new(None));
        let mut last_name: Option<String> = None;
        let mut loaded: Option<Vec<u8>> = None;
        renew_once(
            &*cli,
            &dir,
            &mut last_name,
            &mut loaded,
            &holder,
            server_config,
        )
        .unwrap();
        assert!(name_change(&last_name, "a.example.ts.net").is_none());
        renew_once(
            &*cli,
            &dir,
            &mut last_name,
            &mut loaded,
            &holder,
            server_config,
        )
        .unwrap();
        assert_eq!(
            name_change(&Some("a.example.ts.net".to_string()), "b.example.ts.net").as_deref(),
            Some("a.example.ts.net -> b.example.ts.net")
        );
        assert_eq!(last_name.as_deref(), Some("b.example.ts.net"));
        assert!(bundle_path(&dir, "b.example.ts.net").exists());
        assert!(
            !bundle_path(&dir, "a.example.ts.net").exists(),
            "the retired name bundle must be removed"
        );
        assert!(holder.read().unwrap().is_some());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn address_change_is_a_rebind() {
        let a: Ipv4Addr = "100.64.0.1".parse().unwrap();
        let b: Ipv4Addr = "100.64.0.2".parse().unwrap();
        assert_eq!(bind_action(None, a), BindAction::Bind);
        assert_eq!(bind_action(Some(a), a), BindAction::Keep);
        assert_eq!(bind_action(Some(a), b), BindAction::Bind);
    }

    #[test]
    fn refusals_are_numbered_once_each_under_concurrency() {
        let q = SlotQueue::new(0);
        let workers: Vec<_> = (0..8)
            .map(|_| {
                let q = q.clone();
                thread::spawn(move || q.try_acquire().err().expect("a queue with no room refuses"))
            })
            .collect();
        let mut totals: Vec<u64> = workers.into_iter().map(|t| t.join().unwrap()).collect();
        totals.sort();
        assert_eq!(totals, (1..=8).collect::<Vec<u64>>());
        assert_eq!(q.dropped(), 8);
    }

    #[test]
    fn drop_record_is_written_at_each_power_of_two() {
        let logged: Vec<u64> = (1..=9).filter(|n| logs_drop_at(*n)).collect();
        assert_eq!(logged, vec![1, 2, 4, 8]);
        let rec = drop_record(4, 1_700);
        assert_eq!(rec["event"], "direct_bind_audit_dropped");
        assert_eq!(rec["dropped"], 4);
        assert_eq!(rec["ts_epoch_secs"], 1_700);
    }

    #[test]
    fn the_renewal_wait_follows_the_certificate_step_only() {
        assert_eq!(renewal_wait(true), RENEW_EVERY);
        assert_eq!(renewal_wait(false), RETRY_EVERY);
    }

    #[test]
    fn a_failed_address_read_is_retried_and_a_later_read_is_sent() {
        let ip_reads = AtomicUsize::new(0);
        // The first `ip -4` fails. Every later one answers a tailnet address. Any other command fails the test,
        // so an address read that also ran `tailscale cert` would be caught.
        let cli: Arc<CliFn> = Arc::new(move |args: &[&str], _| {
            assert_eq!(args[0], "ip", "an address read runs only `tailscale ip`");
            if ip_reads.fetch_add(1, Ordering::SeqCst) == 0 {
                Err("no address yet".to_string())
            } else {
                Ok("100.64.0.7\n".to_string())
            }
        });
        let (tx, rx) = std::sync::mpsc::channel::<Ipv4Addr>();
        assert!(
            address_tick(&*cli, &tx),
            "a failed read keeps the thread running"
        );
        assert!(
            rx.try_recv().is_err(),
            "nothing is sent when the read failed"
        );
        assert!(address_tick(&*cli, &tx));
        assert_eq!(rx.try_recv(), Ok(Ipv4Addr::new(100, 64, 0, 7)));
        drop(rx);
        assert!(
            !address_tick(&*cli, &tx),
            "a stopped bind loop ends the address thread"
        );
    }

    #[test]
    fn a_failed_certificate_step_does_not_stop_address_reads() {
        let dir = tmp("cert-fails");
        // `cert` always fails, so the renewal step fails, while the address read keeps working.
        let cli: Arc<CliFn> = Arc::new(|args: &[&str], _| match args[0] {
            "status" => Ok(r#"{"Self":{"DNSName":"a.example.ts.net."}}"#.to_string()),
            "ip" => Ok("100.64.0.9\n".to_string()),
            _ => Err("certificate refused".to_string()),
        });
        let holder: Holder = Arc::new(RwLock::new(None));
        let (mut last_name, mut loaded) = (None, None);
        let wait = renewal_tick(
            &*cli,
            &dir,
            &mut last_name,
            &mut loaded,
            &holder,
            server_config,
        );
        assert_eq!(
            wait, RETRY_EVERY,
            "a failed certificate step retries in 10 minutes"
        );
        let (tx, rx) = std::sync::mpsc::channel::<Ipv4Addr>();
        assert!(address_tick(&*cli, &tx));
        assert_eq!(rx.try_recv(), Ok(Ipv4Addr::new(100, 64, 0, 9)));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn spawn_renewal_reads_the_address_while_the_certificate_step_fails() {
        let dir = tmp("spawn-cert-fails");
        let cert_calls = Arc::new(AtomicUsize::new(0));
        let counted = cert_calls.clone();
        // `cert` always fails and is counted, so the renewal thread runs its failing step on its own. The address
        // thread still delivers the address.
        let cli: Arc<CliFn> = Arc::new(move |args: &[&str], _| match args[0] {
            "status" => Ok(r#"{"Self":{"DNSName":"a.example.ts.net."}}"#.to_string()),
            "ip" => Ok("100.64.0.9\n".to_string()),
            _ => {
                counted.fetch_add(1, Ordering::SeqCst);
                Err("certificate refused".to_string())
            }
        });
        let holder: Holder = Arc::new(RwLock::new(None));
        let (tx, rx) = std::sync::mpsc::channel::<Ipv4Addr>();
        let _renewal = spawn_renewal(holder, cli, dir, tx);
        assert_eq!(
            rx.recv_timeout(Duration::from_secs(5)),
            Ok(Ipv4Addr::new(100, 64, 0, 9)),
            "the address is sent while the certificate step fails"
        );
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while cert_calls.load(Ordering::SeqCst) == 0 && std::time::Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        assert!(
            cert_calls.load(Ordering::SeqCst) >= 1,
            "the certificate step ran and failed"
        );
    }

    #[test]
    fn a_changed_address_reaches_the_bind_loop_in_order() {
        let reads = Arc::new(AtomicUsize::new(0));
        let counted = reads.clone();
        let cli: Arc<CliFn> = Arc::new(move |args: &[&str], _| match args[0] {
            "ip" => {
                let n = counted.fetch_add(1, Ordering::SeqCst);
                Ok(if n == 0 {
                    "100.64.0.7\n"
                } else {
                    "100.64.0.9\n"
                }
                .to_string())
            }
            _ => Err("only `tailscale ip -4` is expected".to_string()),
        });
        let (tx, rx) = std::sync::mpsc::channel::<Ipv4Addr>();
        assert!(address_tick(&*cli, &tx));
        assert!(address_tick(&*cli, &tx));
        assert_eq!(rx.try_recv(), Ok(Ipv4Addr::new(100, 64, 0, 7)));
        assert_eq!(rx.try_recv(), Ok(Ipv4Addr::new(100, 64, 0, 9)));
        assert!(rx.try_recv().is_err(), "no further address is sent");
    }

    #[test]
    fn a_retired_bundle_left_by_a_restart_is_swept() {
        let dir = tmp("sweep");
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("old.example.ts.net.pem"), b"stale").unwrap();
        let (crt, key) = self_signed_pem("node.example.ts.net");
        let cli = pair_runner(crt, key);
        let holder: Holder = Arc::new(RwLock::new(None));
        renew_once(&*cli, &dir, &mut None, &mut None, &holder, server_config).unwrap();
        assert!(
            !dir.join("old.example.ts.net.pem").exists(),
            "a bundle of a retired name is removed at the next step"
        );
        assert!(bundle_path(&dir, "node.example.ts.net").exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_address_is_sent_again_once_the_first_identity_is_installed() {
        let dir = tmp("first-install").join("direct-bind");
        let (crt, key) = self_signed_pem("node.example.ts.net");
        // The certificate step is slow, so the address thread's first read reaches the channel before any identity
        // exists. The second read must come from the install, well inside the 30 s address period.
        let cli: Arc<CliFn> = Arc::new(move |args: &[&str], _| match args[0] {
            "status" => {
                thread::sleep(Duration::from_millis(300));
                Ok(STATUS.to_string())
            }
            "ip" => Ok("100.64.0.9\n".to_string()),
            _ => {
                let at = |flag: &str| args[args.iter().position(|a| *a == flag).unwrap() + 1];
                fs::write(at("--cert-file"), &crt).unwrap();
                fs::write(at("--key-file"), &key).unwrap();
                Ok(String::new())
            }
        });
        let holder: Holder = Arc::new(RwLock::new(None));
        let (tx, rx) = std::sync::mpsc::channel::<Ipv4Addr>();
        let _renewal = spawn_renewal(holder.clone(), cli, dir.clone(), tx);
        assert_eq!(
            rx.recv_timeout(Duration::from_secs(5)),
            Ok(Ipv4Addr::new(100, 64, 0, 9))
        );
        assert_eq!(
            rx.recv_timeout(Duration::from_secs(5)),
            Ok(Ipv4Addr::new(100, 64, 0, 9)),
            "the install wakes the bind loop with the address"
        );
        assert!(
            holder.read().unwrap().is_some(),
            "the identity is installed"
        );
        let _ = fs::remove_dir_all(dir.parent().unwrap());
    }

    #[test]
    fn a_refused_caller_leaves_the_running_count_at_the_cap() {
        let q = SlotQueue::new(1);
        let held = q.try_acquire().expect("the first slot");
        assert!(q.try_acquire().is_err());
        assert_eq!(q.running(), 1);
        drop(held);
        assert_eq!(q.running(), 0);
    }
}
