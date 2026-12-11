//! The audit trail for retired profile names (#59).
//!
//! When an attach request or a stored grant names the retired `desktop` and the
//! node serves `observe` instead, it appends one JSON line here as well as logging
//! it. The file is append-only and separate from the journal, so the record
//! survives log rotation. Same record shape as the macOS daemon.
//!
//! Path: `MCP_AUDIT_FILE`, else `$XDG_STATE_HOME/oab-computer/audit.jsonl`,
//! else `~/.local/state/oab-computer/audit.jsonl`. `MCP_AUDIT_FILE=off`
//! disables it. Mode 600 in a 0700 directory. Writing is best-effort: a failure
//! is logged and never blocks the grant.

use std::fs;
use std::io::Write;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use serde_json::{json, Value};

static AUDIT: OnceLock<Option<PathBuf>> = OnceLock::new();
static WRITE: Mutex<()> = Mutex::new(());

/// Configure the audit file once at startup. Returns the path in use, if any.
/// Until this runs (unit tests), recording is a no-op.
pub(crate) fn init_from_env() -> Option<PathBuf> {
    AUDIT.get_or_init(default_path).clone()
}

fn default_path() -> Option<PathBuf> {
    match std::env::var("MCP_AUDIT_FILE") {
        Ok(v) if v == "off" => return None,
        Ok(v) if !v.is_empty() => return Some(PathBuf::from(v)),
        _ => {}
    }
    let base = std::env::var_os("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/state")))?;
    Some(base.join("oab-computer/audit.jsonl"))
}

/// One `profile_mapped` record. `source` is `attach` or `resume`.
pub(crate) fn profile_mapped_record(
    source: &str,
    grant: &str,
    session: &str,
    principal: &str,
    requested: &str,
    profile: &str,
    now_epoch_secs: u64,
) -> Value {
    json!({
        "event": "profile_mapped",
        "source": source,
        "grant": grant,
        "session": session,
        "principal": principal,
        "requested_profile": requested,
        "profile": profile,
        "ts_epoch_secs": now_epoch_secs,
    })
}

/// Append a `profile_mapped` record to the configured audit file, if any.
pub(crate) fn profile_mapped(
    source: &str,
    grant: &str,
    session: &str,
    principal: &str,
    requested: &str,
    profile: &str,
) {
    let Some(Some(path)) = AUDIT.get() else {
        return;
    };
    let record = profile_mapped_record(
        source,
        grant,
        session,
        principal,
        requested,
        profile,
        crate::attach::now_epoch_secs(),
    );
    if let Err(e) = append_bounded(path, &record, 0) {
        eprintln!("audit: could not append to {}: {e}", path.display());
    }
}

/// One `lease_over_default` record: a new grant whose stored lease is longer than the 24 h default. It
/// carries the profile, its effective ceiling and the deadline stored, so a long grant can be reviewed.
pub(crate) fn lease_over_default_record(
    grant: &str,
    session: &str,
    principal: &str,
    profile: &str,
    cap_secs: u64,
    expires_at_epoch_secs: u64,
    now_epoch_secs: u64,
) -> Value {
    json!({
        "event": "lease_over_default",
        "source": "attach",
        "grant": grant,
        "session": session,
        "principal": principal,
        "profile": profile,
        "cap_secs": cap_secs,
        "expires_at_epoch_secs": expires_at_epoch_secs,
        "ts_epoch_secs": now_epoch_secs,
    })
}

/// Append a `lease_over_default` record to the configured audit file, if any.
pub(crate) fn lease_over_default(
    grant: &str,
    session: &str,
    principal: &str,
    profile: &str,
    cap_secs: u64,
    expires_at_epoch_secs: u64,
) {
    let record = lease_over_default_record(
        grant,
        session,
        principal,
        profile,
        cap_secs,
        expires_at_epoch_secs,
        crate::attach::now_epoch_secs(),
    );
    capture(&record);
    let Some(Some(path)) = AUDIT.get() else {
        return;
    };
    if let Err(e) = append_bounded(path, &record, 0) {
        eprintln!("audit: could not append to {}: {e}", path.display());
    }
}

/// Test seam: every `lease_over_default` record the process has built, so a handler test can see what
/// `handle_attach` wrote. The audit file itself is a process-wide `OnceLock` that unit tests never set.
#[cfg(test)]
static CAPTURED_LEASE_OVER_DEFAULT: Mutex<Vec<Value>> = Mutex::new(Vec::new());

#[cfg(test)]
fn capture(record: &Value) {
    CAPTURED_LEASE_OVER_DEFAULT
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .push(record.clone());
}

#[cfg(test)]
pub(crate) fn captured_lease_over_default() -> Vec<Value> {
    CAPTURED_LEASE_OVER_DEFAULT
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .clone()
}

#[cfg(not(test))]
fn capture(_record: &Value) {}

/// Append a JSON line, rotating `path` to `<path>.1` once it reaches `max_bytes` (`0` = unbounded).
pub(crate) fn append_bounded(path: &Path, record: &Value, max_bytes: u64) -> std::io::Result<()> {
    let _guard = WRITE.lock().unwrap_or_else(|p| p.into_inner());
    if let Some(dir) = path.parent() {
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(dir)?;
    }
    if max_bytes > 0 {
        if let Ok(meta) = fs::metadata(path) {
            if meta.len() >= max_bytes {
                let mut bak = path.as_os_str().to_os_string();
                bak.push(".1");
                fs::rename(path, PathBuf::from(bak))?;
            }
        }
    }
    let mut f = fs::OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .open(path)?;
    if f.metadata()?.permissions().mode() & 0o077 != 0 {
        f.set_permissions(fs::Permissions::from_mode(0o600))?;
    }
    let mut line = record.to_string();
    line.push('\n');
    f.write_all(line.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lease_over_default_record_carries_the_cap_and_the_stored_deadline() {
        let r = lease_over_default_record(
            "g1",
            "s",
            "p",
            "owner",
            2_592_000,
            1_700_604_800,
            1_700_000_000,
        );
        assert_eq!(r["event"], "lease_over_default");
        assert_eq!(r["source"], "attach");
        assert_eq!(r["profile"], "owner");
        assert_eq!(r["cap_secs"], 2_592_000);
        assert_eq!(r["expires_at_epoch_secs"], 1_700_604_800);
        assert_eq!(r["ts_epoch_secs"], 1_700_000_000);
    }

    #[test]
    fn records_are_private_appended_json_lines() {
        let dir = std::env::temp_dir().join(format!("audit-{}", std::process::id()));
        let path = dir.join("sub/audit.jsonl");
        let a = profile_mapped_record("attach", "g1", "s", "p", "desktop", "observe", 1_700);
        let b = profile_mapped_record("resume", "g1", "s", "p", "desktop", "observe", 1_701);
        append_bounded(&path, &a, 0).unwrap();
        append_bounded(&path, &b, 0).unwrap();
        let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        let dir_mode = fs::metadata(path.parent().unwrap())
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(dir_mode, 0o700);
        let text = fs::read_to_string(&path).unwrap();
        let lines: Vec<Value> = text
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();
        assert_eq!(lines, vec![a, b]);
        assert_eq!(lines[0]["event"], "profile_mapped");
        assert_eq!(lines[1]["source"], "resume");
        assert_eq!(lines[1]["ts_epoch_secs"], 1_701);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn append_bounded_rotates_and_caps_disk_usage() {
        let dir = std::env::temp_dir().join(format!("audit-bounded-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let path = dir.join("direct-whois.jsonl");
        let rec = profile_mapped_record("attach", "g1", "s", "p", "desktop", "observe", 1_700);
        let max_bytes = 256;
        for _ in 0..40 {
            append_bounded(&path, &rec, max_bytes).unwrap();
        }
        let bak = PathBuf::from(format!("{}.1", path.display()));
        let active_len = fs::metadata(&path).unwrap().len();
        let bak_len = fs::metadata(&bak).unwrap().len();
        assert!(active_len <= max_bytes + 256, "active_len={active_len}");
        assert!(bak_len <= max_bytes + 256, "bak_len={bak_len}");
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(
            fs::metadata(&bak).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    #[ignore = "writes >20 MiB to exercise default 10 MiB rotation"]
    fn direct_audit_default_10mib_rotation_and_tail_follow() {
        use std::io::{BufRead, BufReader};
        use std::process::{Command, Stdio};

        let dir = std::env::temp_dir().join(format!("audit-rot-10m-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&dir)
            .unwrap();
        let path = dir.join("direct-whois.jsonl");
        let bak = PathBuf::from(format!("{}.1", path.display()));
        let max_bytes = crate::direct_bind::DIRECT_AUDIT_MAX_BYTES;
        assert_eq!(max_bytes, 10 * 1024 * 1024);

        let cfg = crate::direct_bind::Config {
            port: crate::direct_bind::DEFAULT_PORT,
            mode: crate::direct_bind::WhoIsMode::Audit,
            require_users: vec!["user@example.com".to_string()],
            require_tags: vec![],
        };
        let id = crate::direct_bind::Identity {
            node: "node-example".to_string(),
            node_id: Some("n1".to_string()),
            user: Some("user@example.com".to_string()),
            tags: vec![],
        };

        let mut total_written: u64 = 0;
        let mut max_rec_len: u64 = 0;
        // Write until the 1st rotation has occurred (~10.5 MiB), so `.1` holds gen1 and `path` is active.
        while !bak.exists() || fs::metadata(&path).map(|m| m.len()).unwrap_or(0) < 64 * 1024 {
            total_written += 1;
            let (_, rec) = crate::direct_bind::audit_record(
                "198.51.100.10:4444",
                Some(&id),
                &cfg,
                true,
                "allow",
                1_700_000_000 + total_written,
            );
            let line_len = (rec.to_string().len() + 1) as u64;
            max_rec_len = max_rec_len.max(line_len);
            append_bounded(&path, &rec, max_bytes).unwrap();
        }
        let gen1_bak_size = fs::metadata(&bak).unwrap().len();

        // Spawn real `tail -F` before the 2nd rotation to verify it follows across rename.
        let mut tail_child = Command::new("tail")
            .args(["-F", "-n", "0", path.to_str().unwrap()])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let tail_out = tail_child.stdout.take().unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let reader_handle = std::thread::spawn(move || {
            let reader = BufReader::new(tail_out);
            for line in reader.lines().map_while(Result::ok) {
                if tx.send(line).is_err() {
                    break;
                }
            }
        });
        std::thread::sleep(std::time::Duration::from_millis(200));

        // Drive past the 2nd rotation (~11 MiB more -> active ~1 MiB, `.1` overwritten by gen2).
        let mut rotated_twice = false;
        let pre_rot2_inode = {
            use std::os::unix::fs::MetadataExt;
            fs::metadata(&path).unwrap().ino()
        };
        let mut target_after_rot2 = 0u64;
        while !rotated_twice || target_after_rot2 < 100 {
            total_written += 1;
            let (_, rec) = crate::direct_bind::audit_record(
                "198.51.100.10:4444",
                Some(&id),
                &cfg,
                true,
                "allow",
                1_700_000_000 + total_written,
            );
            let line_len = (rec.to_string().len() + 1) as u64;
            max_rec_len = max_rec_len.max(line_len);
            append_bounded(&path, &rec, max_bytes).unwrap();
            if !rotated_twice {
                use std::os::unix::fs::MetadataExt;
                if fs::metadata(&path).unwrap().ino() != pre_rot2_inode {
                    rotated_twice = true;
                }
            } else {
                target_after_rot2 += 1;
            }
        }
        std::thread::sleep(std::time::Duration::from_millis(400));
        let _ = tail_child.kill();
        let _ = tail_child.wait();
        let tailed: Vec<String> = rx.try_iter().collect();
        let _ = reader_handle.join();

        let entries: Vec<String> = fs::read_dir(&dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(entries.len(), 2, "unexpected files in {dir:?}: {entries:?}");

        let active_meta = fs::metadata(&path).unwrap();
        let bak_meta = fs::metadata(&bak).unwrap();
        assert_eq!(active_meta.permissions().mode() & 0o777, 0o600);
        assert_eq!(bak_meta.permissions().mode() & 0o777, 0o600);
        assert!(active_meta.len() <= max_bytes + max_rec_len);
        assert!(bak_meta.len() >= max_bytes);
        assert!(bak_meta.len() <= max_bytes + max_rec_len);

        let mut active_count = 0u64;
        for line in fs::read_to_string(&path).unwrap().lines() {
            let v: Value = serde_json::from_str(line).unwrap();
            assert_eq!(v["event"], "direct_bind_whois");
            active_count += 1;
        }
        let mut bak_count = 0u64;
        for line in fs::read_to_string(&bak).unwrap().lines() {
            let v: Value = serde_json::from_str(line).unwrap();
            assert_eq!(v["event"], "direct_bind_whois");
            bak_count += 1;
        }
        assert!(
            !tailed.is_empty(),
            "tail -F did not emit lines across rotation"
        );
        let last_ts = serde_json::from_str::<Value>(tailed.last().unwrap()).unwrap()
            ["ts_epoch_secs"]
            .as_u64()
            .unwrap();
        assert!(
            last_ts > 1_700_000_000 + total_written - target_after_rot2,
            "tail -F stopped before post-rotation lines: last_ts={last_ts}"
        );
        if let Ok(out) = Command::new("ls")
            .args(["-la", dir.to_str().unwrap()])
            .output()
        {
            eprintln!("LS_LA:\n{}", String::from_utf8_lossy(&out.stdout));
        }
        if let Ok(out) = Command::new("stat")
            .args([
                "-c",
                "%n size=%s mode=%a inode=%i",
                path.to_str().unwrap(),
                bak.to_str().unwrap(),
            ])
            .output()
        {
            if out.status.success() {
                eprintln!("STAT:\n{}", String::from_utf8_lossy(&out.stdout));
            }
        }
        if let Ok(st_active) = Command::new("jq")
            .args([
                "-e",
                ".event == \"direct_bind_whois\"",
                path.to_str().unwrap(),
            ])
            .stdout(Stdio::null())
            .status()
        {
            assert!(st_active.success(), "jq failed on active audit file");
            let st_bak = Command::new("jq")
                .args([
                    "-e",
                    ".event == \"direct_bind_whois\"",
                    bak.to_str().unwrap(),
                ])
                .stdout(Stdio::null())
                .status()
                .unwrap();
            assert!(st_bak.success(), "jq failed on .1 audit file");
            eprintln!("JQ_CHECK active_exit=0 bak_exit=0");
        }
        eprintln!(
            "ROTATION_SUMMARY total_written={total_written} max_rec_len={max_rec_len} gen1_bak_size={gen1_bak_size} active_size={} active_lines={active_count} bak_size={} bak_lines={bak_count} tail_F_lines={}",
            active_meta.len(),
            bak_meta.len(),
            tailed.len()
        );
        let _ = fs::remove_dir_all(&dir);
    }
}
