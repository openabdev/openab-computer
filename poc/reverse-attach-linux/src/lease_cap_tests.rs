//! The `MCP_MAX_LEASE` grammar and startup config. The parser cases are in
//! `conformance/lease_cap_vectors.json`, shared with the macOS daemon
//! (`LeaseCapTests.testParseMatchesTheSharedVectors`) and with `scripts/test-packaging.sh`.

use super::*;

const VECTORS: &str = include_str!("../../../conformance/lease_cap_vectors.json");

#[test]
fn parse_matches_the_shared_vectors() {
    let doc: serde_json::Value = serde_json::from_str(VECTORS).unwrap();
    assert_eq!(doc["default_secs"], DEFAULT_SECS);
    assert_eq!(doc["min_secs"], MIN_SECS);
    assert_eq!(doc["max_secs"], MAX_SECS);
    let cases = doc["cases"].as_array().unwrap();
    assert!(cases.len() >= 27, "{}", cases.len());
    for c in cases {
        let text = c["text"].as_str().unwrap();
        assert_eq!(parse(text), c["secs"].as_u64(), "{text:?}");
    }
}

#[test]
fn only_a_lease_longer_than_the_default_is_audited() {
    assert!(!exceeds_default(DEFAULT_SECS));
    assert!(exceeds_default(DEFAULT_SECS + 1));
}

#[test]
fn profile_ceilings_match_the_shared_cases() {
    let doc: serde_json::Value = serde_json::from_str(VECTORS).unwrap();
    assert_eq!(doc["owner_max_secs"], OWNER_MAX_SECS);
    let cases = doc["profile_cases"].as_array().unwrap();
    assert!(cases.len() >= 8, "{}", cases.len());
    for c in cases {
        let (profile, daemon) = (
            c["profile"].as_str().unwrap(),
            c["daemon_secs"].as_u64().unwrap(),
        );
        assert_eq!(
            ceiling(profile, daemon),
            c["effective_max_secs"].as_u64().unwrap(),
            "{profile} on a {daemon}s daemon"
        );
    }
}

#[test]
fn config_from_env_omitted_valid_and_invalid() {
    let none = |_: &str| None;
    assert_eq!(Config::from_env_with(none), Ok(Config::DEFAULT));
    assert_eq!(Config::DEFAULT.max_lease_secs, 86_400);
    let seven = |k: &str| (k == "MCP_MAX_LEASE").then(|| "7d".to_string());
    assert_eq!(
        Config::from_env_with(seven),
        Ok(Config {
            max_lease_secs: 604_800
        })
    );
    // Another variable never sets it.
    let other = |k: &str| (k == "MCP_OTHER").then(|| "7d".to_string());
    assert_eq!(Config::from_env_with(other), Ok(Config::DEFAULT));
    for bad in ["59m", "366d", "7", "", " 7d", "7D"] {
        let get = |k: &str| (k == "MCP_MAX_LEASE").then(|| bad.to_string());
        assert_eq!(
            Config::from_env_with(get),
            Err(format!("MCP_MAX_LEASE {bad}: must be 1h..365d")),
            "{bad:?}"
        );
    }
}

#[cfg(unix)]
#[test]
fn a_non_utf8_value_is_a_startup_error_not_the_default() {
    use std::os::unix::ffi::OsStringExt;
    let bad = std::ffi::OsString::from_vec(vec![0x37, 0xff, 0x64]);
    assert!(Config::from_os_value(Some(bad)).is_err());
    assert_eq!(Config::from_os_value(None), Ok(Config::DEFAULT));
    assert_eq!(
        Config::from_os_value(Some("7d".into())),
        Ok(Config {
            max_lease_secs: 604_800
        })
    );
}
