//! Runtime allow-list and audit line for owner grants.
//!
//! `owner_runtime_allowed` is the literal-only runtime rule for owner grants. Its vectors are shared
//! with Swift in `conformance/owner_runtime_vectors.json`.
//!
//! Owner grants are not created over `/attach` (403). The node CLI creates them through the owner
//! socket (`owner_socket.rs`), and the allow-list, tailnet peer verification, and audit helpers here
//! are called from there.

use std::io::Read;
use std::net::{IpAddr, Ipv4Addr};
use std::process::{Command, Stdio};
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
