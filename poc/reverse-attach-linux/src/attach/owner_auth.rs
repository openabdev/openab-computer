//! Runtime allow-list and audit line for owner grants.
//!
//! `owner_runtime_allowed` is the literal-only runtime rule for owner grants. Its vectors are shared
//! with Swift in `conformance/owner_runtime_vectors.json`.
//!
//! Owner grants are not created over `/attach` (403). The node CLI creates them through the owner
//! socket (`owner_socket.rs`), and the allow-list, tailnet peer verification, and audit helpers here
//! are called from there.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::fs::File;
use std::io::Read;
use std::net::{IpAddr, Ipv4Addr};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

use serde_json::Value;

/// The 403 body for an owner grant asked for over `/attach`. Byte-identical to Swift
/// `AttachManager.ownerLocalOnlyMessage`, pinned by `owner_local_only_message` in `conformance/profile_vectors.json`.
pub(crate) const OWNER_LOCAL_ONLY_MESSAGE: &str =
    "owner grants without a pairing code are not created over /attach; use Create owner grant… on the machine it will control";

/// Byte-identical to Swift `OwnerRuntimePolicy.refusalMessage`, pinned by `refusal_message` in `conformance/owner_runtime_vectors.json`.
pub(crate) const RUNTIME_REFUSED: &str =
    "owner grants need a wss:// runtime on localhost, 127.0.0.0/8, ::1, 100.64.0.0/10, or a verified tailnet peer";

/// Longest lifetime of an owner grant, in seconds. Shared with Swift `AttachManager.ownerGrantMaxSeconds`
/// and pinned by the `owner_ttl_cap` table in `conformance/owner_runtime_vectors.json`.
pub(crate) const OWNER_GRANT_MAX_SECONDS: u64 = 365 * 24 * 3600;

/// Default lifetime of a one-time owner pairing code, in seconds.
/// Shared with Swift `AttachManager.defaultPairingCodeTTL` (`600`).
pub(crate) const DEFAULT_PAIRING_CODE_TTL_SECS: u64 = 600;

/// Prefix and entropy size for one-time owner pairing codes (`oabp_` + 16 random bytes as hex).
pub(crate) const PAIRING_CODE_PREFIX: &str = "oabp_";
pub(crate) const PAIRING_CODE_RANDOM_BYTES: usize = 16;

/// Error messages shared with Swift `AttachManager.Failure` / `MCPHTTPEndpoint` and pinned in
/// `conformance/pairing_code_vectors.json`.
pub(crate) const PAIRING_CODE_INVALID_MESSAGE: &str =
    "pairing code is invalid, expired, or already used";
pub(crate) const PAIRING_DIRECT_REQUIRED_MESSAGE: &str =
    "pairing code redemption requires a verified direct tailnet connection";
pub(crate) const PAIRING_SESSION_MISMATCH_MESSAGE: &str = "session does not match pairing code";

const TAILSCALE_STATUS_TIMEOUT: Duration = Duration::from_secs(3);

/// True when `ttl_secs` is a positive lifetime no longer than [`OWNER_GRANT_MAX_SECONDS`].
pub(crate) fn owner_ttl_allowed(ttl_secs: u64) -> bool {
    (1..=OWNER_GRANT_MAX_SECONDS).contains(&ttl_secs)
}

pub(crate) struct ParsedWssRuntime<'a> {
    pub(crate) host: &'a str,
    pub(crate) is_literal_allowed: bool,
    pub(crate) bracketed: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum OwnerRuntimeTarget {
    /// Literal `localhost`, `127.0.0.0/8`, `::1`, or `100.64.0.0/10`.
    Literal,
    /// A non-literal `*.ts.net` hostname verified against `tailscale status --json` (`Self` or `Peer[*]`),
    /// pinned to its verified `100.64.0.0/10` IPv4 address(es) at grant creation.
    /// Redials reuse these pinned IPs for the grant lifetime; TLS SNI/certificate verification
    /// against the `*.ts.net` hostname prevents an IP reassignment from impersonating the peer.
    VerifiedTailnetPeer { pinned_ips: Vec<IpAddr> },
}

/// Parses `runtime` for the structural `wss://` rules (no query/fragment, no userinfo,
/// valid optional port). `is_literal_allowed` is true for `localhost`, `127.0.0.0/8`,
/// `[::1]`, or `100.64.0.0/10`.
pub(crate) fn parse_wss_runtime(runtime: &str) -> Option<ParsedWssRuntime<'_>> {
    if runtime.contains(['?', '#']) {
        return None;
    }
    let (scheme, rest) = runtime.split_once("://")?;
    if !scheme.eq_ignore_ascii_case("wss") {
        return None;
    }
    let authority = rest.split('/').next().unwrap_or("");
    if authority.contains('@') {
        return None;
    }
    let (host, port, bracketed) = split_authority(authority)?;
    if host.is_empty() {
        return None;
    }
    if !port.is_empty()
        && !(port.len() <= 5
            && port.bytes().all(|b| b.is_ascii_digit())
            && port.parse::<u16>().is_ok())
    {
        return None;
    }
    let is_literal_allowed = if bracketed {
        host == "::1"
    } else if host.eq_ignore_ascii_case("localhost") {
        true
    } else if let Ok(ip) = host.parse::<Ipv4Addr>() {
        let [a, b, ..] = ip.octets();
        a == 127 || (a == 100 && (64..=127).contains(&b))
    } else {
        false
    };
    Some(ParsedWssRuntime {
        host,
        is_literal_allowed,
        bracketed,
    })
}

/// The literal-only runtime rule for owner grants. Only `wss://` is accepted, and only for `localhost`,
/// an IPv4 address in 127.0.0.0/8, the IPv6 literal `::1`, or an IPv4 address in 100.64.0.0/10.
/// Every `ws://` URL is refused, as is any other host, any userinfo, any query or fragment, and any other scheme.
/// Observe grants are not checked.
#[cfg(test)]
pub(crate) fn owner_runtime_allowed(runtime: &str) -> bool {
    parse_wss_runtime(runtime).is_some_and(|p| p.is_literal_allowed)
}

/// Swift `OwnerRuntimePolicy.allowed(_:tailnetHostVerified:)` parity helper, pinned by
/// `identity_cases` in `conformance/owner_runtime_vectors.json`.
#[cfg(test)]
pub(crate) fn owner_runtime_allowed_with_verified(
    runtime: &str,
    tailnet_host_verified: bool,
) -> bool {
    parse_wss_runtime(runtime).is_some_and(|p| p.is_literal_allowed || tailnet_host_verified)
}

/// Verify an owner runtime URL, failing closed for any non-literal host that is not a verified
/// tailnet peer in `tailscale status --json` with at least one `100.64.0.0/10` address.
pub(crate) fn verify_owner_runtime_with<F>(
    runtime: &str,
    status_json: F,
) -> Option<OwnerRuntimeTarget>
where
    F: FnOnce() -> Option<String>,
{
    let parsed = parse_wss_runtime(runtime)?;
    if parsed.is_literal_allowed {
        return Some(OwnerRuntimeTarget::Literal);
    }
    if parsed.bracketed || parsed.host.parse::<Ipv4Addr>().is_ok() {
        return None;
    }
    let normalized = parsed.host.trim_end_matches('.').to_ascii_lowercase();
    if !normalized.ends_with(".ts.net") || !crate::direct_bind::valid_fqdn(&normalized) {
        return None;
    }
    let raw = status_json()?;
    let root: Value = serde_json::from_str(&raw).ok()?;
    if let Some(pinned_ips) = peer_tailnet_ips(&root["Self"], &normalized) {
        return Some(OwnerRuntimeTarget::VerifiedTailnetPeer { pinned_ips });
    }
    if let Some(peers) = root.get("Peer").and_then(Value::as_object) {
        for peer in peers.values() {
            if let Some(pinned_ips) = peer_tailnet_ips(peer, &normalized) {
                return Some(OwnerRuntimeTarget::VerifiedTailnetPeer { pinned_ips });
            }
        }
    }
    None
}

fn peer_tailnet_ips(entry: &Value, normalized_host: &str) -> Option<Vec<IpAddr>> {
    let dns = entry.get("DNSName")?.as_str()?;
    if dns.trim_end_matches('.').to_ascii_lowercase() != normalized_host {
        return None;
    }
    let ips = entry.get("TailscaleIPs")?.as_array()?;
    let pinned: Vec<IpAddr> = ips
        .iter()
        .filter_map(Value::as_str)
        .filter_map(|s| s.parse::<Ipv4Addr>().ok())
        .filter(|ip| crate::direct_bind::is_tailnet_ipv4(*ip))
        .map(IpAddr::V4)
        .collect();
    if pinned.is_empty() {
        None
    } else {
        Some(pinned)
    }
}

pub(crate) fn default_tailscale_status() -> Option<String> {
    let mut child = Command::new("tailscale")
        .args(["status", "--json"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let mut out = child.stdout.take()?;
    let reader = thread::spawn(move || {
        let mut text = String::new();
        let _ = out.read_to_string(&mut text);
        text
    });
    let deadline = Instant::now() + TAILSCALE_STATUS_TIMEOUT;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let text = reader.join().ok()?;
                return status.success().then_some(text);
            }
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            Ok(None) | Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    }
}

/// Split `host[:port]` or `[host][:port]` into (host, port text, bracketed).
fn split_authority(authority: &str) -> Option<(&str, &str, bool)> {
    if let Some(rest) = authority.strip_prefix('[') {
        let (host, after) = rest.split_once(']')?;
        let port = match after {
            "" => "",
            p => p.strip_prefix(':')?,
        };
        Some((host, port, true))
    } else {
        match authority.split_once(':') {
            Some((host, port)) => Some((host, port, false)),
            None => Some((authority, "", false)),
        }
    }
}

/// The audit line for an owner grant event. The principal is the value of a request header,
/// so the line says it is claimed, not verified.
pub(crate) fn owner_event_line(
    kind: &str,
    grant_id: &str,
    session: &str,
    runtime: &str,
    principal: &str,
) -> String {
    format!(
        "Owner grant {kind}: owner → {session}@{runtime} (grant {grant_id}). Claimed by request header: {principal}."
    )
}

pub(crate) fn notify(kind: &str, grant_id: &str, session: &str, runtime: &str, principal: &str) {
    eprintln!(
        "{}",
        owner_event_line(kind, grant_id, session, runtime, principal)
    );
}

/// A memory-only, single-use pairing code for creating an owner grant over direct `/attach`.
#[derive(Clone, PartialEq, Eq)]
pub(crate) struct PairingCode {
    pub(crate) code: String,
    pub(crate) ttl_secs: u64,
    pub(crate) session_hint: Option<String>,
    pub(crate) expires_at_epoch_secs: u64,
}

impl fmt::Debug for PairingCode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PairingCode")
            .field("code", &"<redacted>")
            .field("ttl_secs", &self.ttl_secs)
            .field("session_hint", &self.session_hint)
            .field("expires_at_epoch_secs", &self.expires_at_epoch_secs)
            .finish()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RedeemError {
    /// Missing, unknown, expired, already redeemed, or currently in-flight.
    Invalid,
    /// The code is valid and bound to a different session; caller may retry with the matching session.
    SessionMismatch,
}

#[derive(Default)]
struct PairingState {
    codes: HashMap<String, PairingCode>,
    in_flight: HashSet<String>,
}

/// Memory-only store for single-use owner pairing codes with an in-flight redemption guard (#429).
#[derive(Default)]
pub(crate) struct PairingCodeTable {
    state: Mutex<PairingState>,
}

/// RAII guard for an in-flight pairing code redemption.
///
/// Dropping the guard without calling [`RedeemGuard::consume`] releases the in-flight lock while
/// keeping the pairing code available for retry (e.g. when pre-grant validation or minting fails).
pub(crate) struct RedeemGuard<'a> {
    table: &'a PairingCodeTable,
    code: String,
    entry_ttl_secs: u64,
    consumed: bool,
}

impl RedeemGuard<'_> {
    pub(crate) fn entry_ttl_secs(&self) -> u64 {
        self.entry_ttl_secs
    }

    pub(crate) fn consume(mut self) {
        let mut state = self.table.state.lock().unwrap_or_else(|p| p.into_inner());
        state.codes.remove(&self.code);
        state.in_flight.remove(&self.code);
        self.consumed = true;
    }
}

impl Drop for RedeemGuard<'_> {
    fn drop(&mut self) {
        if !self.consumed {
            let mut state = self.table.state.lock().unwrap_or_else(|p| p.into_inner());
            state.in_flight.remove(&self.code);
        }
    }
}

impl PairingCodeTable {
    /// Create and store a memory-only, single-use pairing code.
    pub(crate) fn create(
        &self,
        ttl_secs: u64,
        session_hint: Option<&str>,
        code_ttl_secs: u64,
        now: u64,
    ) -> Result<PairingCode, String> {
        if !owner_ttl_allowed(ttl_secs) {
            return Err(format!("ttl_secs must be in 1..={OWNER_GRANT_MAX_SECONDS}"));
        }
        if code_ttl_secs == 0 {
            return Err("pairing code ttl must be positive".into());
        }
        let normalized_hint = session_hint
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        if let Some(ref hint) = normalized_hint {
            if !crate::attach::valid_session(hint) {
                return Err("session must match ^[a-z0-9-]{1,32}$".into());
            }
        }
        let token = generate_pairing_code()?;
        let entry = PairingCode {
            code: token.clone(),
            ttl_secs,
            session_hint: normalized_hint,
            expires_at_epoch_secs: now.saturating_add(code_ttl_secs),
        };
        let mut state = self.state.lock().unwrap_or_else(|p| p.into_inner());
        state.codes.retain(|_, c| now < c.expires_at_epoch_secs);
        state.codes.insert(token, entry.clone());
        Ok(entry)
    }

    /// Begin redeeming `code` for `session` at `now`, acquiring an in-flight guard so concurrent
    /// redemptions of the same code cannot both succeed.
    pub(crate) fn begin_redeem(
        &self,
        code: &str,
        session: &str,
        now: u64,
    ) -> Result<RedeemGuard<'_>, RedeemError> {
        let mut state = self.state.lock().unwrap_or_else(|p| p.into_inner());
        state.codes.retain(|_, c| now < c.expires_at_epoch_secs);
        if code.is_empty() || state.in_flight.contains(code) {
            return Err(RedeemError::Invalid);
        }
        let Some(entry) = state.codes.get(code) else {
            return Err(RedeemError::Invalid);
        };
        if now >= entry.expires_at_epoch_secs {
            return Err(RedeemError::Invalid);
        }
        if let Some(ref hint) = entry.session_hint {
            if session != hint {
                return Err(RedeemError::SessionMismatch);
            }
        }
        let entry_ttl_secs = entry.ttl_secs;
        state.in_flight.insert(code.to_string());
        Ok(RedeemGuard {
            table: self,
            code: code.to_string(),
            entry_ttl_secs,
            consumed: false,
        })
    }
}

fn generate_pairing_code() -> Result<String, String> {
    let mut bytes = [0u8; PAIRING_CODE_RANDOM_BYTES];
    File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .map_err(|_| "failed to generate pairing code".to_string())?;
    let mut out = String::with_capacity(PAIRING_CODE_PREFIX.len() + PAIRING_CODE_RANDOM_BYTES * 2);
    out.push_str(PAIRING_CODE_PREFIX);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(out, "{b:02x}");
    }
    Ok(out)
}
