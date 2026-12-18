//! Reverse-attach grants: registry, Connect `MacGrant` shape, session/URL validation and the §9.2 disposition table.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

pub mod client;
pub mod computer_id;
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
    pub(crate) computer_id: Option<String>,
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
    /// In-memory session/capability store to revoke capability tokens immediately when the grant ends.
    pub(crate) capability_store: Option<Arc<crate::auth::SessionTokenStore>>,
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

/// Formats UNIX epoch seconds as `YYYY-MM-DDTHH:MM:SSZ`, matching Swift's `ISO8601DateFormatter`.
pub(crate) fn format_iso8601_utc(epoch_secs: u64) -> String {
    let secs = epoch_secs % 86_400;
    let days = (epoch_secs / 86_400) as i64;
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(m <= 2);
    format!(
        "{year:04}-{m:02}-{d:02}T{:02}:{:02}:{:02}Z",
        secs / 3_600,
        (secs % 3_600) / 60,
        secs % 60
    )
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
    let capability_store = {
        if let Ok(mut map) = registry.lock() {
            if let Some(g) = map.get_mut(grant_id) {
                g.state = "ended".to_string();
                g.ended = Some(reason.to_string());
                g.redial_in_secs = None;
                g.capability_store.take()
            } else {
                None
            }
        } else {
            None
        }
    };
    if let Some(store) = capability_store {
        store.revoke_grant(grant_id);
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
    if let Some(cid) = &g.computer_id {
        out["computer_id"] = Value::String(cid.clone());
    }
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
        out["last_connected_at"] = Value::String(format_iso8601_utc(last));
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

pub(crate) fn attach_url(runtime: &str, session: &str, computer_id: Option<&str>) -> String {
    let base = strip_trailing_slashes(runtime);
    match computer_id {
        Some(cid) if !cid.is_empty() => format!("{base}/tools/attach/{session}/{cid}"),
        _ => format!("{base}/tools/attach/{session}"),
    }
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
                c["computer_id"].as_str(),
            );
            let want = c["expect"].as_str().unwrap();
            if got != want {
                failures.push(format!("attach_url: got {got}, want {want}"));
            }
        }
        for c in doc["computer_id_derive"].as_array().unwrap() {
            n += 1;
            let got = computer_id::derive(
                c["hostname"].as_str().unwrap(),
                c["machine_id"].as_str().unwrap(),
            );
            let want = c["expect"].as_str().unwrap();
            if got != want {
                failures.push(format!("computer_id_derive: got {got}, want {want}"));
            }
            if !computer_id::is_valid(&got) {
                failures.push(format!("computer_id_derive: invalid id {got}"));
            }
        }
        for c in doc["computer_id_validation"].as_array().unwrap() {
            n += 1;
            let id = c["id"].as_str().unwrap();
            let want = c["valid"].as_bool().unwrap();
            let got = computer_id::is_valid(id);
            if got != want {
                failures.push(format!(
                    "computer_id_validation {id:?}: got {got}, want {want}"
                ));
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
        for c in doc["grant_status_timestamps"].as_array().unwrap() {
            n += 1;
            let epoch = c["epoch_secs"].as_u64().unwrap();
            let want_iso = c["iso8601"].as_str().unwrap();
            let grant = GrantInfo {
                id: "grant-test".into(),
                runtime: "wss://127.0.0.1:9".into(),
                session: "s1".into(),
                computer_id: Some("test-comp".into()),
                profile: "observe".into(),
                requested_profile: "observe".into(),
                warning: None,
                principal: "a@b".into(),
                state: "redialing".into(),
                ended: None,
                expires_at_epoch_secs: u64::MAX,
                cancelled: Arc::new(AtomicBool::new(false)),
                reconnect_attempts: 2,
                last_connected_at: Some(epoch),
                redial_in_secs: Some(5),
                secret: "s".into(),
                capability_store: None,
            };
            let v = grant_json(&grant);
            if v["last_connected_at"] != Value::String(want_iso.to_string()) {
                failures.push(format!(
                    "grant_status_timestamps {epoch}: got {}, want {want_iso}",
                    v["last_connected_at"]
                ));
            }
            if v["reconnect_attempts"] != json!(2) || v["redial_in_secs"] != json!(5) {
                failures.push(format!("grant_status_timestamps {epoch}: bad metrics {v}"));
            }
        }
        for c in doc["mint_error_hints"].as_array().unwrap() {
            n += 1;
            let status = c["status"].as_u64().unwrap() as u16;
            let want = c["hint"].as_str().unwrap();
            let got = super::client::mint_error_hint(status);
            if got != want {
                failures.push(format!(
                    "mint_error_hints {status}: got {got:?}, want {want:?}"
                ));
            }
        }
        for c in doc["mint_response"].as_array().unwrap() {
            n += 1;
            let name = c["name"].as_str().unwrap_or("?");
            let status = c["status"].as_u64().unwrap() as u16;
            let body = c["body"].as_str().unwrap().as_bytes();
            let credential = c["credential"].as_str().unwrap();
            let requested_ttl = c["requested_ttl"].as_u64().unwrap();
            let expect = &c["expect"];
            let got = super::client::parse_mint_response(status, body, credential, requested_ttl);
            if expect["reject"].as_bool() == Some(true) {
                if let Ok((s, ttl)) = got {
                    failures.push(format!(
                        "mint_response {name}: expected reject, got ({s:?}, {ttl})"
                    ));
                }
            } else {
                let want_secret = expect["secret"].as_str().unwrap();
                let want_ttl = expect["expires_in_secs"].as_u64().unwrap();
                match got {
                    Ok((s, ttl)) if s == want_secret && ttl == want_ttl => {}
                    Ok((s, ttl)) => failures.push(format!(
                        "mint_response {name}: got ({s:?}, {ttl}), want ({want_secret:?}, {want_ttl})"
                    )),
                    Err(e) => failures.push(format!("mint_response {name}: unexpected err {e}")),
                }
            }
        }
        assert!(n >= 65, "vector file shrank: {n}");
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
            target: super::owner_auth::OwnerRuntimeTarget::Literal,
        }));
        assert!(table.bind("r", "fake-secret", now).is_none());
        assert!(table.lookup("r", now).is_none());
        assert_eq!(table.sweep(now), vec!["r".to_string()]);
    }
}
