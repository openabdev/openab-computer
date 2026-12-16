//! Owner-grant runtime allow-list. The socket-level owner checks live in
//! `http.rs` (`owner_grant_socket_tests`), next to `handle_conn`.

use std::net::{IpAddr, Ipv4Addr};
use std::sync::atomic::{AtomicBool, Ordering};

use super::owner_auth::*;
use serde_json::Value;

const VECTORS: &str = include_str!("../../../../conformance/owner_runtime_vectors.json");

const FAKE_STATUS: &str = r#"{
  "Self": {
    "DNSName": "self-node.tail1234.ts.net.",
    "TailscaleIPs": ["100.64.0.1", "fd7a:115c:a1e0::10"]
  },
  "Peer": {
    "nodekey:1": {
      "DNSName": "peer.tail1234.ts.net.",
      "TailscaleIPs": ["100.64.0.2", "fd7a:115c:a1e0::67"]
    },
    "nodekey:2": {
      "DNSName": "no-cgnat.tail1234.ts.net.",
      "TailscaleIPs": ["192.0.2.50", "100.128.0.1"]
    },
    "nodekey:3": {
      "DNSName": "empty-ips.tail1234.ts.net.",
      "TailscaleIPs": []
    }
  }
}"#;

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
fn owner_runtime_identity_cases_match_the_shared_vectors() {
    let doc: Value = serde_json::from_str(VECTORS).unwrap();
    let cases = doc["identity_cases"].as_array().unwrap();
    assert!(cases.len() >= 8, "identity_cases shrank: {}", cases.len());
    let mut failures = Vec::new();
    for c in cases {
        let runtime = c["runtime"].as_str().unwrap();
        let verified = c["tailnet_verified"].as_bool().unwrap();
        let want = c["expect"].as_str().unwrap() == "allow";
        if owner_runtime_allowed_with_verified(runtime, verified) != want {
            failures.push(format!(
                "{runtime} (verified={verified}): want {}",
                if want { "allow" } else { "deny" }
            ));
        }
    }
    assert!(
        failures.is_empty(),
        "drift from the owner runtime identity_cases:\n{}",
        failures.join("\n")
    );
}

#[test]
fn runtime_refused_message_matches_macos_policy() {
    let doc: Value = serde_json::from_str(VECTORS).unwrap();
    assert_eq!(doc["refusal_message"].as_str(), Some(RUNTIME_REFUSED));
}

#[test]
fn verify_owner_runtime_accepts_verified_tailnet_peer_and_pins_cgnat_ip() {
    for url in [
        "wss://peer.tail1234.ts.net",
        "wss://peer.tail1234.ts.net:8443/tools/attach",
        "WSS://PEER.tail1234.TS.NET.",
    ] {
        assert_eq!(
            verify_owner_runtime_with(url, || Some(FAKE_STATUS.to_string())),
            Some(OwnerRuntimeTarget::VerifiedTailnetPeer {
                pinned_ips: vec![IpAddr::V4(Ipv4Addr::new(100, 64, 0, 2))],
            }),
            "{url}"
        );
    }

    assert_eq!(
        verify_owner_runtime_with("wss://self-node.tail1234.ts.net", || Some(
            FAKE_STATUS.to_string()
        )),
        Some(OwnerRuntimeTarget::VerifiedTailnetPeer {
            pinned_ips: vec![IpAddr::V4(Ipv4Addr::new(100, 64, 0, 1))],
        })
    );
}

#[test]
fn verify_owner_runtime_rejects_unverified_or_non_cgnat_peers_fail_closed() {
    for url in [
        "wss://unknown-pod.tail1234.ts.net",
        "wss://no-cgnat.tail1234.ts.net",
        "wss://empty-ips.tail1234.ts.net",
        "wss://pod.example.test/tools/attach",
        "ws://peer.tail1234.ts.net",
        "https://peer.tail1234.ts.net",
        "wss://user@example.com",
        "wss://peer.tail1234.ts.net?x=1",
        "wss://peer.tail1234.ts.net#frag",
    ] {
        assert_eq!(
            verify_owner_runtime_with(url, || Some(FAKE_STATUS.to_string())),
            None,
            "{url} must be rejected"
        );
    }

    // Fail-closed when tailscale status is unavailable or malformed.
    assert_eq!(
        verify_owner_runtime_with("wss://peer.tail1234.ts.net", || None),
        None
    );
    assert_eq!(
        verify_owner_runtime_with("wss://peer.tail1234.ts.net", || Some(
            "not-json".to_string()
        )),
        None
    );
}

#[test]
fn verify_owner_runtime_rejects_non_tailnet_ip_without_consulting_tailscale_status() {
    for url in ["wss://192.0.2.5", "wss://100.128.0.1", "wss://[::2]:8090"] {
        let called = AtomicBool::new(false);
        let got = verify_owner_runtime_with(url, || {
            called.store(true, Ordering::SeqCst);
            Some(FAKE_STATUS.to_string())
        });
        assert_eq!(got, None, "{url}");
        assert!(!called.load(Ordering::SeqCst), "{url} called status");
    }
}

#[test]
fn verify_owner_runtime_keeps_literal_hosts_unchanged_without_tailscale_status() {
    for url in [
        "wss://localhost:8090",
        "wss://127.0.0.1:8090",
        "wss://[::1]:8090",
        "wss://100.64.0.1:8090",
    ] {
        assert_eq!(
            verify_owner_runtime_with(url, || None),
            Some(OwnerRuntimeTarget::Literal),
            "{url}"
        );
    }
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

#[test]
fn verify_owner_runtime_rejects_non_ts_net_hostname_even_if_present_in_status() {
    let status = r#"{
        "Self": {"DNSName": "host.example.com.", "TailscaleIPs": ["100.64.0.1"]},
        "Peer": {}
    }"#;
    assert_eq!(
        verify_owner_runtime_with("wss://host.example.com", || Some(status.to_string())),
        None
    );
}
