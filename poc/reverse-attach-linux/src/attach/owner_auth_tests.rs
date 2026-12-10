//! Owner-grant runtime allow-list. The socket-level owner checks live in
//! `http.rs` (`owner_grant_socket_tests`), next to `handle_conn`.

use super::owner_auth::*;
use serde_json::Value;

const VECTORS: &str = include_str!("../../../../conformance/owner_runtime_vectors.json");

#[test]
fn owner_runtime_allow_list_matches_the_shared_vectors() {
    let doc: Value = serde_json::from_str(VECTORS).unwrap();
    let cases = doc["cases"].as_array().unwrap();
    assert!(cases.len() >= 24, "vector file shrank: {}", cases.len());
    let mut failures = Vec::new();
    for c in cases {
        let runtime = c["runtime"].as_str().unwrap();
        let want = c["expect"].as_str().unwrap() == "allow";
        if owner_runtime_allowed(runtime) != want {
            failures.push(format!(
                "{runtime}: want {}",
                if want { "allow" } else { "deny" }
            ));
        }
    }
    assert!(
        failures.is_empty(),
        "drift from the owner runtime vectors:\n{}",
        failures.join("\n")
    );
}

#[test]
fn owner_ttl_cap_matches_the_shared_vector() {
    let doc: Value = serde_json::from_str(VECTORS).unwrap();
    let cap = &doc["owner_ttl_cap"];
    assert_eq!(cap["max_seconds"].as_u64(), Some(OWNER_GRANT_MAX_SECONDS));
    assert_eq!(OWNER_GRANT_MAX_SECONDS, 31_536_000);
    let cases = cap["cases"].as_array().unwrap();
    assert!(cases.len() >= 5, "ttl cap vectors shrank: {}", cases.len());
    let mut failures = Vec::new();
    for c in cases {
        let ttl = c["ttl_secs"].as_u64().unwrap();
        let want = c["expect"].as_str().unwrap() == "allow";
        if owner_ttl_allowed(ttl) != want {
            failures.push(format!(
                "{ttl}: want {}",
                if want { "allow" } else { "deny" }
            ));
        }
    }
    assert!(
        failures.is_empty(),
        "drift from the owner ttl cap vectors:\n{}",
        failures.join("\n")
    );
}

#[test]
fn owner_event_line_names_the_kind_session_and_claimed_principal() {
    let line = owner_event_line("create", "grant-1-1", "s1", "wss://127.0.0.1:8090", "a@b");
    assert!(
        line.starts_with("Owner grant create: owner → s1@wss://127.0.0.1:8090"),
        "{line}"
    );
    assert!(line.contains("Claimed by request header: a@b."), "{line}");
}
