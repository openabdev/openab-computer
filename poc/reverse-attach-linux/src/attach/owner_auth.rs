//! Runtime allow-list and audit line for owner grants.
//!
//! `owner_runtime_allowed` is the runtime rule for owner grants. Its vectors are shared
//! with Swift in `conformance/owner_runtime_vectors.json`.
//!
//! Owner grants are not created over `/attach` (403). The node CLI creates them through the owner
//! socket (`owner_socket.rs`), and the allow-list and audit helpers here are called from there.

use std::net::Ipv4Addr;

/// The 403 body for an owner grant asked for over `/attach`. Byte-identical to Swift
/// `AttachManager.ownerLocalOnlyMessage`, pinned by `owner_local_only_message` in `conformance/profile_vectors.json`.
pub(crate) const OWNER_LOCAL_ONLY_MESSAGE: &str =
    "owner grants without a pairing code are not created over /attach; use Create owner grant… on the machine it will control";

pub(crate) const RUNTIME_REFUSED: &str =
    "owner grants need a wss:// runtime on localhost, 127.0.0.0/8, ::1 or 100.64.0.0/10";

/// Longest lifetime of an owner grant, in seconds. Shared with Swift `AttachManager.ownerGrantMaxSeconds`
/// and pinned by the `owner_ttl_cap` table in `conformance/owner_runtime_vectors.json`.
pub(crate) const OWNER_GRANT_MAX_SECONDS: u64 = 365 * 24 * 3600;

/// True when `ttl_secs` is a positive lifetime no longer than [`OWNER_GRANT_MAX_SECONDS`].
pub(crate) fn owner_ttl_allowed(ttl_secs: u64) -> bool {
    (1..=OWNER_GRANT_MAX_SECONDS).contains(&ttl_secs)
}

/// The runtime rule for owner grants. Only `wss://` is accepted, and only for `localhost`,
/// an IPv4 address in 127.0.0.0/8, the IPv6 literal `::1`, or an IPv4 address in 100.64.0.0/10.
/// Every `ws://` URL is refused, as is any other host, any userinfo, any query or fragment, and any other scheme.
/// Observe grants are not checked.
pub(crate) fn owner_runtime_allowed(runtime: &str) -> bool {
    if runtime.contains(['?', '#']) {
        return false;
    }
    let Some((scheme, rest)) = runtime.split_once("://") else {
        return false;
    };
    if !scheme.eq_ignore_ascii_case("wss") {
        return false;
    }
    let authority = rest.split('/').next().unwrap_or("");
    if authority.contains('@') {
        return false;
    }
    let Some((host, port, bracketed)) = split_authority(authority) else {
        return false;
    };
    if !port.is_empty()
        && !(port.len() <= 5
            && port.bytes().all(|b| b.is_ascii_digit())
            && port.parse::<u16>().is_ok())
    {
        return false;
    }
    if bracketed {
        return host == "::1";
    }
    if host.eq_ignore_ascii_case("localhost") {
        return true;
    }
    match host.parse::<Ipv4Addr>() {
        Ok(ip) => {
            let [a, b, ..] = ip.octets();
            a == 127 || (a == 100 && (64..=127).contains(&b))
        }
        Err(_) => false,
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
