//! Reverse-attach grants: registry, Connect `MacGrant` shape, session/URL validation and the §9.2 disposition table.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

pub mod client;
#[cfg(test)]
mod grant_secrecy_tests;
pub mod owner_auth;
#[cfg(test)]
mod owner_auth_tests;
pub(crate) mod owner_table;
#[cfg(test)]
mod owner_table_tests;
pub mod store;

// Shared grant registry
// ---------------------------------------------------------------------------

#[derive(Clone)]
pub(crate) struct GrantInfo {
    pub(crate) id: String,
    pub(crate) runtime: String,
    pub(crate) session: String,
    /// The effective profile (`owner` | `observe`).
    pub(crate) profile: String,
    /// The name the granter asked for; `desktop` when it was mapped (#59).
    pub(crate) requested_profile: String,
    /// Set when `requested_profile` was mapped; shown in `grant_json`.
    pub(crate) warning: Option<String>,
    pub(crate) principal: String,
    pub(crate) state: String,
    pub(crate) ended: Option<String>,
    pub(crate) expires_at_epoch_secs: u64,
    pub(crate) cancelled: Arc<AtomicBool>,
    /// Number of reconnect attempts since the last healthy attach.
    pub(crate) reconnect_attempts: u32,
    /// Epoch seconds when the grant last attached, if ever.
    pub(crate) last_connected_at: Option<u64>,
    /// Delay until the next scheduled redial while in `redialing`, if any.
    pub(crate) redial_in_secs: Option<u64>,
    /// The attach secret this grant dials with. Held so the grant can be
    /// persisted and resumed after a restart (#12); never in `grant_json`.
    pub(crate) secret: String,
}

pub(crate) type Registry = Arc<Mutex<HashMap<String, GrantInfo>>>;

pub(crate) static GRANT_COUNTER: AtomicU64 = AtomicU64::new(1);

/// Seconds since the epoch. A clock before the epoch fails closed: `u64::MAX` makes every expiry check
/// read "expired" and every bind refuse, where 0 would keep every row alive.
pub(crate) fn now_epoch_secs() -> u64 {
    epoch_secs_or_expired(SystemTime::now().duration_since(UNIX_EPOCH))
}

fn epoch_secs_or_expired<E>(since_epoch: Result<std::time::Duration, E>) -> u64 {
    since_epoch.map(|d| d.as_secs()).unwrap_or(u64::MAX)
}

pub(crate) fn new_grant_id() -> String {
    let n = GRANT_COUNTER.fetch_add(1, Ordering::SeqCst);
    format!("grant-{}-{}", now_epoch_secs(), n)
}

pub(crate) fn set_state(registry: &Registry, grant_id: &str, state: &str) {
    if let Ok(mut map) = registry.lock() {
        if let Some(g) = map.get_mut(grant_id) {
            g.state = state.to_string();
            g.ended = None;
            if state != "redialing" {
                g.redial_in_secs = None;
            }
        }
    }
}

pub(crate) fn set_attached(registry: &Registry, grant_id: &str, at_epoch_secs: u64) {
    if let Ok(mut map) = registry.lock() {
        if let Some(g) = map.get_mut(grant_id) {
            g.state = "attached".to_string();
            g.ended = None;
            g.reconnect_attempts = 0;
            g.last_connected_at = Some(at_epoch_secs);
            g.redial_in_secs = None;
        }
    }
}

pub(crate) fn set_reconnecting(
    registry: &Registry,
    grant_id: &str,
    attempts: u32,
    redial_in_secs: u64,
) {
    if let Ok(mut map) = registry.lock() {
        if let Some(g) = map.get_mut(grant_id) {
            g.state = "redialing".to_string();
            g.ended = None;
            g.reconnect_attempts = attempts;
            g.redial_in_secs = Some(redial_in_secs);
        }
    }
}

pub(crate) fn set_ended(registry: &Registry, grant_id: &str, reason: &str) {
    if let Ok(mut map) = registry.lock() {
        if let Some(g) = map.get_mut(grant_id) {
            g.state = "ended".to_string();
            g.ended = Some(reason.to_string());
            g.redial_in_secs = None;
        }
    }
    // A terminal grant must not be resumed after a restart.
    store::save(registry);
}

/// Exact Swift `MacGrant` shape consumed by OpenAB Connect/Remote. Fields not
/// present in the early PoC (`runtime`, `principal`, standard `id`/state) made a
/// successful POST decode as a generic client parse failure.
pub(crate) fn grant_json(g: &GrantInfo) -> Value {
    let mut out = json!({
        "id": g.id,
        "runtime": g.runtime,
        "session": g.session,
        "profile": g.profile,
        "requested_profile": g.requested_profile,
        "principal": g.principal,
        "state": g.state,
        "expires_in_secs": g.expires_at_epoch_secs.saturating_sub(now_epoch_secs()),
    });
    if let Some(warning) = &g.warning {
        out["warning"] = Value::String(warning.clone());
    }
    if let Some(ended) = &g.ended {
        out["ended"] = Value::String(ended.clone());
    }
    if g.reconnect_attempts > 0 {
        out["reconnect_attempts"] = Value::Number(g.reconnect_attempts.into());
    }
    if let Some(last) = g.last_connected_at {
        out["last_connected_at"] = Value::Number(last.into());
    }
    if let Some(delay) = g.redial_in_secs {
        out["redial_in_secs"] = Value::Number(delay.into());
    }
    out
}

// ---------------------------------------------------------------------------
// Validation helpers
// ---------------------------------------------------------------------------

pub(crate) fn valid_session(s: &str) -> bool {
    // ^[a-z0-9-]{1,32}$
    let len = s.len();
    if !(1..=32).contains(&len) {
        return false;
    }
    s.bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
}

pub(crate) fn strip_trailing_slashes(s: &str) -> &str {
    s.trim_end_matches('/')
}

pub(crate) fn attach_url(runtime: &str, session: &str) -> String {
    format!(
        "{}/tools/attach/{}",
        strip_trailing_slashes(runtime),
        session
    )
}

// ---------------------------------------------------------------------------
// Disposition state machine
// ---------------------------------------------------------------------------

pub(crate) enum Disposition {
    Stop(String),
    Redial,
}

pub(crate) fn disposition_close(code: u16) -> Disposition {
    match code {
        4001 => Disposition::Stop("grant_expired".to_string()),
        4002 => Disposition::Stop("replaced".to_string()),
        4004 => Disposition::Stop("session_ended".to_string()),
        4010 => Disposition::Stop("revoked".to_string()),
        // Liveness: we were silent past the runtime's ping budget
        // (openab-pty CLIENT-CONTRACT §9). Spelled out so it is not lost in `_`.
        4011 => Disposition::Redial,
        _ => Disposition::Redial,
    }
}

pub(crate) fn disposition_handshake(status: u16) -> Disposition {
    match status {
        101 => Disposition::Redial,
        200..=299 => Disposition::Redial,
        429 => Disposition::Redial,
        500..=599 => Disposition::Redial,
        _ => Disposition::Stop(format!("handshake_rejected_{status}")),
    }
}

// ---------------------------------------------------------------------------

#[cfg(test)]
mod conformance {
    //! `conformance/reverse_attach_vectors.json` — Swift `ReverseAttachClient`
    //! (`disposition(closeCode:)`, `disposition(handshakeStatus:)`, `attachURL`)
    //! is the oracle; the Swift test target reads the same file.
    use super::*;
    use serde_json::Value;

    const VECTORS: &str = include_str!("../../../../conformance/reverse_attach_vectors.json");

    /// The oracle names terminals in Swift case style; this crate reports the
    /// snake_case `ended` reasons of the Connect `MacGrant` contract.
    fn stop_reason(swift: &str) -> &'static str {
        match swift {
            "grantExpired" => "grant_expired",
            "replaced" => "replaced",
            "sessionEnded" => "session_ended",
            "revoked" => "revoked",
            other => panic!("unknown terminal in vectors: {other}"),
        }
    }

    fn describe(d: &Disposition) -> String {
        match d {
            Disposition::Stop(r) => format!("stop({r})"),
            Disposition::Redial => "redial".into(),
        }
    }

    #[test]
    fn disposition_and_attach_url_match_the_swift_oracle_vectors() {
        let doc: Value = serde_json::from_str(VECTORS).unwrap();
        let mut failures = Vec::new();
        let mut n = 0;

        for c in doc["close_code"].as_array().unwrap() {
            n += 1;
            let code = c["code"].as_u64().unwrap() as u16;
            let got = describe(&disposition_close(code));
            let want = match c["expect"]["stop"].as_str() {
                Some(s) => format!("stop({})", stop_reason(s)),
                None => "redial".into(),
            };
            if got != want {
                failures.push(format!("close {code}: got {got}, want {want}"));
            }
        }
        for c in doc["handshake_status"].as_array().unwrap() {
            n += 1;
            let status = c["status"].as_u64().unwrap() as u16;
            let got = describe(&disposition_handshake(status));
            let want = match c["expect"]["stop_rejected"].as_u64() {
                Some(s) => format!("stop(handshake_rejected_{s})"),
                None => "redial".into(),
            };
            if got != want {
                failures.push(format!("handshake {status}: got {got}, want {want}"));
            }
        }
        for c in doc["attach_url"].as_array().unwrap() {
            n += 1;
            let got = attach_url(
                c["runtime"].as_str().unwrap(),
                c["session"].as_str().unwrap(),
            );
            let want = c["expect"].as_str().unwrap();
            if got != want {
                failures.push(format!("attach_url: got {got}, want {want}"));
            }
        }
        for c in doc["mint_validation"].as_array().unwrap() {
            n += 1;
            let name = c["name"].as_str().unwrap_or("?");
            let got = super::client::validate_mint_inputs(
                c["runtime"].as_str().unwrap(),
                c["session"].as_str().unwrap(),
                c["credential"].as_str().unwrap(),
            );
            match (c["expect"].as_str(), got) {
                (Some("accept"), Ok(())) | (Some("reject"), Err(_)) => {}
                (Some("accept"), Err(e)) => {
                    failures.push(format!("{name}: expected accept, got {e}"));
                }
                (Some("reject"), Ok(())) => {
                    failures.push(format!("{name}: expected reject, got accept"));
                }
                (other, _) => failures.push(format!("{name}: bad expectation {other:?}")),
            }
        }
        assert!(n >= 45, "vector file shrank: {n}");
        assert!(
            failures.is_empty(),
            "drift from Swift oracle:\n{}",
            failures.join("\n")
        );
    }
}

#[cfg(test)]
mod pre_epoch_clock_tests {
    use super::epoch_secs_or_expired;
    use crate::attach::owner_table::{OwnerRow, OwnerTable};
    use std::time::Duration;

    #[test]
    fn pre_epoch_clock_fails_closed() {
        let now = epoch_secs_or_expired(Err::<Duration, ()>(()));
        assert_eq!(now, u64::MAX);
        assert_eq!(
            epoch_secs_or_expired(Ok::<_, ()>(Duration::from_secs(7))),
            7
        );
        let table = OwnerTable::default();
        assert!(table.insert(OwnerRow {
            id: "r".into(),
            session: "s1".into(),
            secret: "fake-secret".into(),
            expires_at_epoch_secs: 4_000_000_000,
        }));
        assert!(table.bind("r", "fake-secret", now).is_none());
        assert!(table.lookup("r", now).is_none());
        assert_eq!(table.sweep(now), vec!["r".to_string()]);
    }
}
