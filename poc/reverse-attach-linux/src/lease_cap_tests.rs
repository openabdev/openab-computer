//! The `MCP_MAX_LEASE` grammar and startup config. The case matrix is shared with the macOS daemon
//! (`LeaseCapTests.testParseMatrix`) and with `scripts/test-packaging.sh`.

use super::*;

#[test]
fn parse_matrix() {
    let cases: &[(&str, Option<u64>)] = &[
        ("1h", Some(3600)),
        ("01h", Some(3600)),
        ("0h", None),
        ("59m", None),
        ("60m", Some(3600)),
        ("3600s", Some(3600)),
        ("3599s", None),
        ("8760h", Some(31_536_000)),
        ("365d", Some(31_536_000)),
        ("366d", None),
        ("8761h", None),
        ("7d", Some(604_800)),
        ("30d", Some(2_592_000)),
        ("24h", Some(86_400)),
        (" 7d", None),
        ("7d ", None),
        ("7D", None),
        ("7", None),
        ("", None),
        ("d", None),
        ("7w", None),
        ("-7d", None),
        ("+7d", None),
        ("7.5d", None),
        ("99999999999d", None),
        ("\u{661}d", None),
    ];
    for (text, want) in cases {
        assert_eq!(parse(text), *want, "{text:?}");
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
