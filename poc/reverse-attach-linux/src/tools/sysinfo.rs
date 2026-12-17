//! `sys_info`: what this node is. `host` / `displays` / `permissions` / `agent` are the
//! fields OpenAB Connect's Screens pane reads; the rest is ours.

use std::ffi::OsStr;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};

use serde_json::{json, Value};

use crate::platform;
use crate::platform::desktop::DisplayProbe;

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

fn is_executable_file(path: &Path) -> bool {
    std::fs::metadata(path)
        .map(|m| m.is_file() && (m.permissions().mode() & 0o111 != 0))
        .unwrap_or(false)
}

fn resolve_bash_in_path(path_env: Option<&OsStr>) -> Option<PathBuf> {
    let dirs: Vec<PathBuf> = match path_env {
        Some(p) => std::env::split_paths(p).collect(),
        None => vec![PathBuf::from("/bin"), PathBuf::from("/usr/bin")],
    };
    dirs.into_iter()
        .map(|dir| dir.join("bash"))
        .find(|candidate| is_executable_file(candidate))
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
        ("managed" | "external", "ok") => {
            capability("ok", true, &format!("browser_backend_{backend}"))
        }
        ("managed", "not_started") => capability("unknown", false, "browser_not_started"),
        ("external", "unprobed") => capability("unknown", false, "browser_external_unprobed"),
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

fn display_capabilities(probe: DisplayProbe) -> (Value, Value, bool) {
    match probe {
        DisplayProbe::Ok(ev) => (
            capability("ok", true, ev),
            capability("ok", true, "wayland_compositor_reachable"),
            true,
        ),
        DisplayProbe::No(ev) => (
            capability("no", true, ev),
            capability("unknown", false, "no_gui_session_probe"),
            false,
        ),
        DisplayProbe::Unknown(ev) => (
            capability("unknown", false, ev),
            capability("unknown", false, "no_gui_session_probe"),
            false,
        ),
    }
}

fn wayland_displays(layout: Option<platform::desktop::Rect>) -> Value {
    match layout {
        Some(r) => json!([{
            "id": 0,
            "index": 0,
            "kind": "wayland",
            "main": true,
            "origin": { "x": r.x, "y": r.y },
            "points": { "width": r.width, "height": r.height },
            "pixels": { "width": r.width, "height": r.height },
        }]),
        None => json!([]),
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

    let (screen_cap, gui_cap, display_ok) =
        display_capabilities(platform::desktop().display_probe());
    let display_layout = if display_ok {
        platform::desktop().layout().ok()
    } else {
        None
    };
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
    let bash_ok = resolve_bash_in_path(std::env::var_os("PATH").as_deref()).is_some();

    let capabilities = json!({
        "screen": screen_cap,
        "input": capability("unknown", false, "no_input_probe"),
        "shell": if bash_ok {
            capability("ok", true, "bash_executable")
        } else {
            capability("no", true, "bash_missing")
        },
        "gui": gui_cap,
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
        "displays": wayland_displays(display_layout),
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
        let expected_fields: BTreeSet<String> = spec["capability_fields"]
            .as_array()
            .expect("capability_fields")
            .iter()
            .map(|v| v.as_str().expect("field").to_string())
            .collect();

        for (name, entry) in caps {
            let entry_obj = entry
                .as_object()
                .ok_or_else(|| format!("capability {name} must be an object"))?;
            let actual_fields: BTreeSet<String> = entry_obj.keys().cloned().collect();
            if actual_fields != expected_fields {
                return Err(format!(
                    "capability {name} key set mismatch: got {actual_fields:?}, expected {expected_fields:?}"
                ));
            }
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

    #[test]
    fn cold_managed_and_external_browser_report_unknown_not_probed() {
        use crate::backend::Upstream;
        use crate::external::External;

        // Cold managed (`not_started`) must be unknown / probed: false.
        let managed_cold = json!({
            "backend": "managed",
            "reason": "not_started",
        });
        assert_eq!(
            browser_capability(&managed_cold),
            capability("unknown", false, "browser_not_started")
        );

        // Cold external (`last_logged` empty -> `unprobed`) must be unknown / probed: false.
        let ext = External::for_test("browser", "http://127.0.0.1:9/mcp");
        let st = Upstream::status(&ext);
        assert_eq!(st.backend, "external");
        assert_eq!(st.reason, "unprobed");
        let ext_cold = json!({
            "backend": st.backend,
            "reason": st.reason,
        });
        assert_eq!(
            browser_capability(&ext_cold),
            capability("unknown", false, "browser_external_unprobed")
        );

        // Only actual `ok` reports ok / probed: true.
        let managed_ok = json!({ "backend": "managed", "reason": "ok" });
        assert_eq!(
            browser_capability(&managed_ok),
            capability("ok", true, "browser_backend_managed")
        );
    }

    struct TempDir(PathBuf);
    impl TempDir {
        fn new(tag: &str) -> Self {
            static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
            let n = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            let p =
                std::env::temp_dir().join(format!("oab-sysinfo-{tag}-{}-{n}", std::process::id()));
            let _ = std::fs::remove_dir_all(&p);
            std::fs::create_dir_all(&p).expect("create tempdir");
            Self(p)
        }
        fn path(&self) -> &Path {
            &self.0
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn display_probe_maps_missing_tool_and_socket_to_unknown_not_no() {
        use crate::platform::linux::wlroots::probe_wayland_display;
        use std::os::unix::process::ExitStatusExt;

        let dir = TempDir::new("display");
        let sock = dir.path().join("wayland-test");

        // Missing socket -> Unknown / probed: false
        let missing_sock =
            probe_wayland_display("wayland-test", dir.path().to_str().unwrap(), || {
                unreachable!("should not spawn grim when socket is missing")
            });
        assert_eq!(
            missing_sock,
            DisplayProbe::Unknown("wayland_socket_missing")
        );
        let (screen, gui, ok) = display_capabilities(missing_sock);
        assert_eq!(screen["status"], "unknown");
        assert_eq!(screen["probed"], false);
        assert_eq!(gui["status"], "unknown");
        assert_eq!(gui["probed"], false);
        assert!(!ok);

        // Create socket file so grim is invoked.
        std::fs::write(&sock, b"").expect("create socket placeholder");

        // Missing grim binary -> Unknown / probed: false
        let missing_grim =
            probe_wayland_display("wayland-test", dir.path().to_str().unwrap(), || {
                Err(std::io::Error::new(
                    std::io::ErrorKind::NotFound,
                    "not found",
                ))
            });
        assert_eq!(missing_grim, DisplayProbe::Unknown("grim_not_found"));

        // Explicit compositor denial -> No / probed: true (while gui stays unknown)
        let denied = probe_wayland_display("wayland-test", dir.path().to_str().unwrap(), || {
            Ok(std::process::Output {
                status: std::process::ExitStatus::from_raw(1 << 8),
                stdout: vec![],
                stderr: b"compositor doesn't support wlr-screencopy-unstable-v1\n".to_vec(),
            })
        });
        assert_eq!(denied, DisplayProbe::No("grim_capture_denied"));
        let (screen_no, gui_unknown, ok_no) = display_capabilities(denied);
        assert_eq!(screen_no["status"], "no");
        assert_eq!(screen_no["probed"], true);
        assert_eq!(gui_unknown["status"], "unknown");
        assert_eq!(gui_unknown["probed"], false);
        assert!(!ok_no);

        // Capture succeeded -> Ok / probed: true
        let ok_probe = probe_wayland_display("wayland-test", dir.path().to_str().unwrap(), || {
            Ok(std::process::Output {
                status: std::process::ExitStatus::from_raw(0),
                stdout: b"png".to_vec(),
                stderr: vec![],
            })
        });
        assert_eq!(ok_probe, DisplayProbe::Ok("grim_capture_ok"));
        let (screen_ok, gui_ok, ok_yes) = display_capabilities(ok_probe);
        assert_eq!(screen_ok["status"], "ok");
        assert_eq!(screen_ok["probed"], true);
        assert_eq!(gui_ok["status"], "ok");
        assert_eq!(gui_ok["probed"], true);
        assert!(ok_yes);
    }

    #[test]
    fn non_executable_bash_is_not_reported_ok() {
        let dir = TempDir::new("bash");
        let bash_path = dir.path().join("bash");
        std::fs::write(&bash_path, b"#!/bin/sh\n").expect("write bash");

        // Mode 0o644: regular file without X_OK -> must not resolve.
        std::fs::set_permissions(&bash_path, std::fs::Permissions::from_mode(0o644))
            .expect("chmod 644");
        assert_eq!(resolve_bash_in_path(Some(dir.path().as_os_str())), None);

        // Mode 0o755: executable -> resolves to the exact path.
        std::fs::set_permissions(&bash_path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod 755");
        assert_eq!(
            resolve_bash_in_path(Some(dir.path().as_os_str())),
            Some(bash_path)
        );
    }

    #[test]
    fn displays_match_switchboard_shape() {
        assert_eq!(wayland_displays(None), json!([]));
        let rect = platform::desktop::Rect {
            x: 100,
            y: 20,
            width: 1920,
            height: 1080,
        };
        let list = wayland_displays(Some(rect));
        let arr = list.as_array().expect("displays array");
        assert_eq!(arr.len(), 1);
        let d = &arr[0];
        assert_eq!(d.get("id").and_then(Value::as_u64), Some(0));
        assert_eq!(d.get("main").and_then(Value::as_bool), Some(true));
        assert_eq!(d["origin"]["x"].as_i64(), Some(100));
        assert_eq!(d["origin"]["y"].as_i64(), Some(20));
        assert_eq!(d["points"]["width"].as_u64(), Some(1920));
        assert_eq!(d["points"]["height"].as_u64(), Some(1080));
        assert_eq!(d["pixels"]["width"].as_u64(), Some(1920));
        assert_eq!(d["pixels"]["height"].as_u64(), Some(1080));
    }
}
