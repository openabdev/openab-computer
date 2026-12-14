//! `sys_info`: what this node is. `host` / `displays` / `permissions` / `agent` are the
//! fields OpenAB Connect's Screens pane reads; the rest is ours.

use serde_json::{json, Value};

use crate::platform;

pub const SCHEMA_VERSION: u64 = 1;
pub const AGENT_NAME: &str = "oab-computer-rpi";
/// The release version this binary reports (`sys_info.agent.version`, MCP `serverInfo`).
/// The release workflow sets `OAB_RELEASE_VERSION` from the tag, which it requires to equal
/// `let version` in `Sources/oab-computer/main.swift`, so the tag is the only source.
/// A build without it (local, `cargo test`) reports `<crate version>-dev`, never a release
/// number; the crate version in Cargo.toml is not bumped per release (#74).
pub const AGENT_VERSION: &str = match option_env!("OAB_RELEASE_VERSION") {
    Some(v) => v,
    None => concat!(env!("CARGO_PKG_VERSION"), "-dev"),
};

fn read_file_trim(path: &str) -> Option<String> {
    std::fs::read_to_string(path)
        .ok()
        .map(|s| s.trim().to_string())
}

fn capability(status: &str, probed: bool, evidence: &str) -> Value {
    json!({
        "status": status,
        "probed": probed,
        "evidence": evidence,
    })
}

fn read_load_averages() -> Option<(f64, f64, f64)> {
    let raw = std::fs::read_to_string("/proc/loadavg").ok()?;
    let mut parts = raw.split_whitespace();
    let load1: f64 = parts.next()?.parse().ok()?;
    let load5: f64 = parts.next()?.parse().ok()?;
    let load15: f64 = parts.next()?.parse().ok()?;
    Some((load1, load5, load15))
}

fn is_bash_executable() -> bool {
    if std::path::Path::new("/bin/bash").is_file() {
        return true;
    }
    std::env::var_os("PATH")
        .map(|paths| std::env::split_paths(&paths).any(|dir| dir.join("bash").is_file()))
        .unwrap_or(false)
}

fn browser_capability(browser_field: &Value) -> Value {
    let backend = browser_field
        .get("backend")
        .and_then(|v| v.as_str())
        .unwrap_or("unavailable");
    let reason = browser_field
        .get("reason")
        .and_then(|v| v.as_str())
        .unwrap_or("unknown");

    match (backend, reason) {
        ("managed" | "external", "ok" | "not_started") => {
            capability("ok", true, &format!("browser_backend_{backend}"))
        }
        ("unavailable", "not_started") => {
            capability("unknown", false, "browser_router_not_started")
        }
        ("unavailable", "containment_pending") => {
            capability("unknown", false, "browser_containment_pending")
        }
        ("off", _) => capability("no", true, "browser_backend_off"),
        (_, other) => capability("no", true, &format!("browser_unavailable:{other}")),
    }
}

pub fn tool_sys_info() -> Value {
    let pretty_name = std::fs::read_to_string("/etc/os-release")
        .ok()
        .and_then(|content| {
            content.lines().find_map(|line| {
                line.strip_prefix("PRETTY_NAME=")
                    .map(|v| v.trim().trim_matches('"').to_string())
            })
        })
        .unwrap_or_else(|| "unknown".to_string());

    let cpu_count = std::fs::read_to_string("/proc/cpuinfo")
        .map(|c| c.lines().filter(|l| l.starts_with("processor")).count())
        .unwrap_or(0);

    let mem_total = std::fs::read_to_string("/proc/meminfo")
        .ok()
        .and_then(|content| {
            content
                .lines()
                .find_map(|line| line.strip_prefix("MemTotal:").map(|v| v.trim().to_string()))
        })
        .unwrap_or_else(|| "unknown".to_string());

    let hostname =
        read_file_trim("/proc/sys/kernel/hostname").unwrap_or_else(|| "unknown".to_string());

    let display_ok = platform::desktop().display_ok();
    let load_averages = read_load_averages();
    let load_value = match load_averages {
        Some((load1, load5, load15)) => json!({
            "load1": load1,
            "load5": load5,
            "load15": load15,
        }),
        None => Value::Null,
    };
    let browser_field = crate::backend::sys_info_field();
    let bash_ok = is_bash_executable();

    let capabilities = json!({
        "screen": if display_ok {
            capability("ok", true, "desktop_display_ok")
        } else {
            capability("no", true, "desktop_display_unavailable")
        },
        "input": capability("unknown", false, "no_input_probe"),
        "shell": if bash_ok {
            capability("ok", true, "bash_executable")
        } else {
            capability("no", true, "bash_missing")
        },
        "gui": if display_ok {
            capability("ok", true, "desktop_display_ok")
        } else {
            capability("no", true, "desktop_display_unavailable")
        },
        "browser": browser_capability(&browser_field),
        "load": if load_averages.is_some() {
            capability("ok", true, "proc_loadavg")
        } else {
            capability("unknown", true, "proc_loadavg_unavailable")
        },
    });

    json!({
        "schema_version": SCHEMA_VERSION,
        "host": hostname,
        "hostname": hostname,
        "os": pretty_name,
        "cpu_count": cpu_count,
        "mem_total": mem_total,
        "arch": std::env::consts::ARCH,
        "load": load_value,
        "capabilities": capabilities,
        "displays": if display_ok { json!([{ "index": 0, "kind": "wayland" }]) } else { json!([]) },
        "permissions": { "screen_recording": display_ok, "accessibility": false },
        "agent": { "name": AGENT_NAME, "version": AGENT_VERSION, "platform": "linux" },
        // Which Playwright serves `browser_*` and whether it may start: fixed fields only (R4.1).
        "browser": browser_field
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeSet;

    const VECTORS: &str = include_str!("../../../../conformance/sys_info_vectors.json");

    fn validate_sys_info(payload: &Value, spec: &Value) -> Result<(), String> {
        let obj = payload
            .as_object()
            .ok_or_else(|| "payload is not an object".to_string())?;

        let expected_schema = spec["schema_version"]
            .as_u64()
            .ok_or_else(|| "spec missing schema_version".to_string())?;
        if obj.get("schema_version").and_then(|v| v.as_u64()) != Some(expected_schema) {
            return Err("schema_version mismatch".to_string());
        }

        for key in spec["required_top_level_keys"]
            .as_array()
            .expect("required_top_level_keys")
        {
            let k = key.as_str().expect("string key");
            if !obj.contains_key(k) {
                return Err(format!("missing top-level key: {k}"));
            }
        }

        if let Some(load) = obj.get("load") {
            if !load.is_null() {
                let load_obj = load
                    .as_object()
                    .ok_or_else(|| "load must be null or object".to_string())?;
                for lf in spec["load_fields"].as_array().expect("load_fields") {
                    let f = lf.as_str().expect("string field");
                    if !load_obj.get(f).is_some_and(|v| v.is_number()) {
                        return Err(format!("load missing numeric field: {f}"));
                    }
                }
            }
        }

        let caps = obj
            .get("capabilities")
            .and_then(|v| v.as_object())
            .ok_or_else(|| "capabilities must be an object".to_string())?;

        let req_caps: BTreeSet<String> = spec["required_capability_keys"]
            .as_array()
            .expect("required_capability_keys")
            .iter()
            .map(|v| v.as_str().expect("cap key").to_string())
            .collect();
        let actual_caps: BTreeSet<String> = caps.keys().cloned().collect();
        if actual_caps != req_caps {
            return Err(format!(
                "capabilities key set mismatch: got {actual_caps:?}, expected {req_caps:?}"
            ));
        }

        let valid_statuses: BTreeSet<&str> = spec["valid_statuses"]
            .as_array()
            .expect("valid_statuses")
            .iter()
            .map(|v| v.as_str().expect("status"))
            .collect();

        for (name, entry) in caps {
            let entry_obj = entry
                .as_object()
                .ok_or_else(|| format!("capability {name} must be an object"))?;
            let status = entry_obj
                .get("status")
                .and_then(|v| v.as_str())
                .ok_or_else(|| format!("capability {name} missing string status"))?;
            if !valid_statuses.contains(status) {
                return Err(format!("capability {name} has invalid status: {status}"));
            }
            if !entry_obj.get("probed").is_some_and(|v| v.is_boolean()) {
                return Err(format!("capability {name} missing boolean probed"));
            }
            let evidence = entry_obj
                .get("evidence")
                .and_then(|v| v.as_str())
                .ok_or_else(|| format!("capability {name} missing string evidence"))?;
            if evidence.trim().is_empty() {
                return Err(format!("capability {name} has empty evidence"));
            }
        }

        Ok(())
    }

    #[test]
    fn conformance_vectors_and_live_output() {
        let spec: Value = serde_json::from_str(VECTORS).expect("sys_info_vectors.json is JSON");
        let cases = spec["validation_cases"]
            .as_array()
            .expect("validation_cases");
        assert!(!cases.is_empty());

        for case in cases {
            let name = case["name"].as_str().expect("case name");
            let expect_valid = case["expect_valid"].as_bool().expect("expect_valid");
            let res = validate_sys_info(&case["payload"], &spec);
            assert_eq!(
                res.is_ok(),
                expect_valid,
                "case {name}: result={res:?}, expect_valid={expect_valid}"
            );
        }

        let live = tool_sys_info();
        validate_sys_info(&live, &spec).expect("live tool_sys_info() must satisfy L1 contract");
    }
}
