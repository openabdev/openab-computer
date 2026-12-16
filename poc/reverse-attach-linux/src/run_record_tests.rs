use super::*;
use crate::state::tests::TempDir;
use crate::state::{create_dir_at, write_new_file, MARKER_TEXT};
use std::os::unix::fs::symlink;
use std::process::{Command, Stdio};

/// A root whose `run/` exists with its marker.
pub(crate) fn root_with_run(t: &TempDir) -> Root {
    let root = t.root();
    let run = create_dir_at(root.fd(), "run").unwrap();
    write_new_file(&run, OWNED_DATA, MARKER_TEXT, 0o600).unwrap();
    root
}

fn sleeper() -> std::process::Child {
    Command::new("sleep")
        .arg("30")
        .stdout(Stdio::null())
        .spawn()
        .unwrap()
}

fn run_dir(t: &TempDir) -> std::path::PathBuf {
    t.base().join("oab-computer/playwright/run")
}

#[test]
fn a_record_names_a_live_process_and_goes_with_its_handle() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    let mut c = sleeper();
    let h = write(&root, "managed", c.id(), Some("oab-browser-ab.service")).unwrap();
    let live = live(&root);
    assert_eq!(live.len(), 1);
    assert_eq!(live[0].pid, c.id());
    assert_eq!(live[0].kind, "managed");
    assert_eq!(live[0].unit.as_deref(), Some("oab-browser-ab.service"));
    assert_eq!(
        crate::state::live_run_records(&root),
        1,
        "state.rs reads it too"
    );
    let name = h.name().to_string();
    drop(h);
    assert!(!run_dir(&t).join(name).exists());
    assert!(live_after(&root).is_empty());
    c.kill().unwrap();
    c.wait().unwrap();
}

fn live_after(root: &Root) -> Vec<Record> {
    live(root)
}

#[test]
fn a_record_holds_no_text_but_pid_start_kind_and_unit() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    let mut c = sleeper();
    let h = write(&root, "cli", c.id(), None).unwrap();
    let text = std::fs::read_to_string(run_dir(&t).join(h.name())).unwrap();
    let v: Value = serde_json::from_str(&text).unwrap();
    let mut keys: Vec<&String> = v.as_object().unwrap().keys().collect();
    keys.sort();
    assert_eq!(keys, ["kind", "pid", "start", "unit"]);
    assert!(text.len() < 200);
    use std::os::unix::fs::PermissionsExt;
    let mode = std::fs::metadata(run_dir(&t).join(h.name()))
        .unwrap()
        .permissions()
        .mode();
    assert_eq!(mode & 0o777, 0o600);
    drop(h);
    c.kill().unwrap();
    c.wait().unwrap();
}

#[test]
fn dead_records_are_pruned_on_the_next_write_and_report_their_unit() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    let mut c = sleeper();
    let h = write(&root, "managed", c.id(), Some("oab-browser-dead.service")).unwrap();
    std::mem::forget(h); // the record outlives its handle, as after a SIGKILL
    c.kill().unwrap();
    c.wait().unwrap();
    assert!(live(&root).is_empty());
    let gone = prune_dead(&root);
    assert_eq!(gone.len(), 1);
    assert_eq!(gone[0].1.as_deref(), Some("oab-browser-dead.service"));
    assert!(std::fs::read_dir(run_dir(&t))
        .unwrap()
        .flatten()
        .all(|e| !e.file_name().to_string_lossy().ends_with(".json")));
}

#[test]
fn the_number_of_records_is_bounded() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    let me = std::process::id();
    let start = crate::state::proc_start_time(me).unwrap();
    // 64 live-looking records (they name this process under different file names).
    for i in 0..MAX_RECORDS {
        std::fs::write(
            run_dir(&t).join(format!("cli-{}.json", 1000 + i)),
            json!({"pid": me, "start": start, "kind": "cli", "unit": null}).to_string(),
        )
        .unwrap();
    }
    let mut c = sleeper();
    assert_eq!(
        write(&root, "cli", c.id(), None).err(),
        Some(Fail("run_records_full"))
    );
    c.kill().unwrap();
    c.wait().unwrap();
}

#[test]
fn an_oversize_or_garbage_record_is_not_read() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    let me = std::process::id();
    let start = crate::state::proc_start_time(me).unwrap();
    let big = format!(
        "{{\"pid\":{me},\"start\":{start},\"pad\":\"{}\"}}",
        "x".repeat(5000)
    );
    std::fs::write(run_dir(&t).join("cli-1.json"), big).unwrap();
    std::fs::write(run_dir(&t).join("cli-2.json"), "garbage").unwrap();
    std::fs::write(run_dir(&t).join("cli-3.json"), r#"{"pid":0,"start":1}"#).unwrap();
    assert!(live(&root).is_empty());
}

#[test]
fn without_the_marker_nothing_is_written_or_read() {
    let t = TempDir::new();
    let root = t.root();
    create_dir_at(root.fd(), "run").unwrap();
    let mut c = sleeper();
    assert_eq!(
        write(&root, "managed", c.id(), None).err(),
        Some(Fail("run_dir_unmarked"))
    );
    assert!(std::fs::read_dir(run_dir(&t)).unwrap().next().is_none());
    c.kill().unwrap();
    c.wait().unwrap();
}

#[test]
fn a_symlinked_run_directory_stops_the_write() {
    let t = TempDir::new();
    let root = t.root();
    let (outside, sentinel) = t.sentinel();
    symlink(&outside, run_dir(&t)).unwrap();
    let mut c = sleeper();
    assert!(write(&root, "managed", c.id(), None).is_err());
    assert_eq!(std::fs::read_dir(&outside).unwrap().count(), 1);
    crate::state::tests::assert_sentinel(&sentinel);
    c.kill().unwrap();
    c.wait().unwrap();
}

#[test]
fn bad_kinds_pids_and_unit_names_are_refused() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    let me = std::process::id();
    for (kind, pid, unit) in [
        ("other", me, None),
        ("managed", 0, None),
        ("managed", me, Some("-x.service")),
        ("managed", me, Some("a b.service")),
        ("managed", me, Some("x.socket")),
        ("managed", me, Some("../x.service")),
    ] {
        assert_eq!(
            write(&root, kind, pid, unit).err(),
            Some(Fail("run_record_invalid")),
            "{kind} {pid} {unit:?}"
        );
    }
    assert!(is_unit_name("oab-browser-0a1b.service"));
    assert!(!is_unit_name("x"));
}

#[test]
fn the_latch_is_a_file_that_another_process_can_clear() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    assert!(!latch_is_set(&root));
    latch_set(&root).unwrap();
    latch_set(&root).unwrap();
    assert!(latch_is_set(&root));
    assert!(live(&root).is_empty(), "the latch is not a run record");
    assert!(latch_clear(&root));
    assert!(!latch_is_set(&root));
    assert!(!latch_clear(&root));
}

#[test]
fn a_refusal_is_one_of_two_classes_and_is_not_a_run_record() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    assert_eq!(refusal_get(&root), None);
    assert_eq!(
        refusal_set(&root, "anything else").err(),
        Some(Fail("run_record_invalid"))
    );
    refusal_set(&root, "launch_refused").unwrap();
    assert_eq!(refusal_get(&root).as_deref(), Some("launch_refused"));
    refusal_set(&root, "sandbox_unavailable").unwrap();
    assert_eq!(refusal_get(&root).as_deref(), Some("sandbox_unavailable"));
    assert_eq!(
        refusal_set(&root, "daemon_not_unit_main").err(),
        Some(Fail("run_record_invalid"))
    );
    assert_eq!(
        refusal_set(&root, "containment_unverified").err(),
        Some(Fail("run_record_invalid"))
    );
    assert!(live(&root).is_empty());
    assert_eq!(crate::state::live_run_records(&root), 0);
    let text = std::fs::read_to_string(run_dir(&t).join(REFUSAL_NAME)).unwrap();
    assert!(text.len() < 100, "{text}");

    // Daemon status slot is isolated from D17 refusal.json.
    assert_eq!(daemon_status_get(&root), SlotStatus::Absent);
    assert_eq!(
        daemon_status_set(&root, "launch_refused").err(),
        Some(Fail("run_record_invalid"))
    );
    daemon_status_set(&root, "daemon_not_unit_main").unwrap();
    assert_eq!(
        daemon_status_get(&root),
        SlotStatus::Class("daemon_not_unit_main".into())
    );
    let (_, old_id) = daemon_status_read_id(&root).unwrap();
    daemon_status_set(&root, "containment_unverified").unwrap();
    // CAS clear with stale Stat preserves the newer daemon_status record.
    assert!(!daemon_status_clear_if(&root, &old_id).unwrap());
    assert_eq!(
        daemon_status_get(&root),
        SlotStatus::Class("containment_unverified".into())
    );
    // Corrupt/oversized regular files, symlinks (target untouched), and FIFOs surface as
    // Unreadable and do not wedge set/clear (directories are not unlinked as files).
    let slot_path = run_dir(&t).join(DAEMON_STATUS_NAME);
    let outside_target = t.path.join("outside-target.txt");
    std::fs::write(&outside_target, b"keep-me").unwrap();
    for kind in ["corrupt_regular", "oversized_regular", "symlink", "fifo"] {
        match kind {
            "corrupt_regular" => std::fs::write(&slot_path, b"{corrupt").unwrap(),
            "oversized_regular" => {
                std::fs::write(&slot_path, vec![b'x'; (RUN_RECORD_CAP as usize) + 64]).unwrap();
            }
            "symlink" => symlink(&outside_target, &slot_path).unwrap(),
            "fifo" => {
                rustix::fs::mkfifoat(rustix::fs::CWD, &slot_path, rustix::fs::Mode::RUSR).unwrap();
            }
            _ => unreachable!(),
        }
        assert_eq!(daemon_status_get(&root), SlotStatus::Unreadable, "{kind}");
        daemon_status_set(&root, "daemon_not_unit_main").unwrap();
        assert_eq!(
            daemon_status_get(&root),
            SlotStatus::Class("daemon_not_unit_main".into()),
            "{kind}"
        );
        if kind == "symlink" {
            assert_eq!(std::fs::read(&outside_target).unwrap(), b"keep-me");
        }
        assert!(daemon_status_clear(&root).unwrap(), "{kind}");
        assert_eq!(daemon_status_get(&root), SlotStatus::Absent, "{kind}");
    }
    std::fs::create_dir(&slot_path).unwrap();
    assert_eq!(daemon_status_get(&root), SlotStatus::Unreadable);
    std::fs::remove_dir(&slot_path).unwrap();
    assert!(!daemon_status_clear(&root).unwrap());
}

fn put_junk(t: &TempDir, n: usize) {
    for i in 0..n {
        std::fs::write(run_dir(t).join(format!("a-{i}.json")), b"not json").unwrap();
    }
}

fn put_live_records(t: &TempDir, n: usize) {
    let me = std::process::id();
    let start = crate::state::proc_start_time(me).unwrap();
    for i in 0..n {
        std::fs::write(
            run_dir(t).join(format!("cli-{}.json", 1000 + i)),
            json!({"pid": me, "start": start, "kind": "cli", "unit": null}).to_string(),
        )
        .unwrap();
    }
}

#[test]
fn junk_json_files_are_pruned_on_write_and_no_longer_block_a_start() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    // Garbage that comes first in any listing cannot push real records out of view, and it is
    // no longer a permanent block (#132): the write prunes it.
    put_junk(&t, MAX_RECORDS);
    assert!(!saturated(&root), "exactly the cap, all of it read");
    assert_eq!(state(&root), RunRecords::Ok, "everything here is prunable");
    let mut c = sleeper();
    let h = write(&root, "cli", c.id(), None).expect("the junk was pruned first");
    let left: Vec<String> = std::fs::read_dir(run_dir(&t))
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .filter(|n| n.starts_with("a-"))
        .collect();
    assert!(left.is_empty(), "{left:?}");
    assert_eq!(live(&root).len(), 1);
    drop(h);
    c.kill().unwrap();
    c.wait().unwrap();
}

#[test]
fn a_flood_of_junk_fails_closed_and_is_cleared_a_pass_at_a_time() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    put_junk(&t, 3 * MAX_RECORDS);
    assert!(saturated(&root), "names past the cap are not read");
    let mut c = sleeper();
    assert_eq!(
        write(&root, "cli", c.id(), None).err(),
        Some(Fail("run_records_full"))
    );
    // Each write prunes what it read (at most the cap), so the flood does not stay forever.
    let mut done = None;
    for _ in 0..5 {
        if let Ok(h) = write(&root, "cli", c.id(), None) {
            done = Some(h);
            break;
        }
    }
    assert!(done.is_some(), "the junk was never cleared");
    c.kill().unwrap();
    c.wait().unwrap();
}

#[test]
fn exactly_the_cap_of_live_records_is_not_saturated_and_one_more_is() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    put_live_records(&t, MAX_RECORDS);
    assert!(!saturated(&root), "64 live records are all read");
    assert_eq!(live(&root).len(), MAX_RECORDS);
    // The sweep may act on a full table; a write may not add to it.
    assert_eq!(state(&root), RunRecords::Full);
    let mut c = sleeper();
    assert_eq!(
        write(&root, "cli", c.id(), None).err(),
        Some(Fail("run_records_full"))
    );
    put_live_records(&t, MAX_RECORDS + 1);
    assert!(saturated(&root), "a 65th name is counted but not read");
    c.kill().unwrap();
    c.wait().unwrap();
}

#[test]
fn the_latch_and_the_refusal_are_never_pruned_or_counted() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    latch_set(&root).unwrap();
    refusal_set(&root, "launch_refused").unwrap();
    put_junk(&t, 10);
    let mut c = sleeper();
    let h = write(&root, "cli", c.id(), None).unwrap();
    assert!(latch_is_set(&root));
    assert_eq!(refusal_get(&root).as_deref(), Some("launch_refused"));
    drop(h);
    c.kill().unwrap();
    c.wait().unwrap();
}

#[test]
fn a_symlink_or_directory_named_like_a_record_is_junk_and_only_it_is_removed() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    let outside = t.path.join("outside.txt");
    std::fs::write(&outside, b"keep").unwrap();
    symlink(&outside, run_dir(&t).join("link.json")).unwrap();
    std::fs::create_dir(run_dir(&t).join("dir.json")).unwrap();
    let mut c = sleeper();
    let h = write(&root, "cli", c.id(), None).unwrap();
    assert!(
        !run_dir(&t).join("link.json").exists()
            && run_dir(&t).join("link.json").symlink_metadata().is_err()
    );
    assert_eq!(
        std::fs::read(&outside).unwrap(),
        b"keep",
        "the target is untouched"
    );
    drop(h);
    c.kill().unwrap();
    c.wait().unwrap();
}

#[test]
fn the_state_names_why_a_start_would_be_refused() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    assert_eq!(state(&root), RunRecords::Ok);
    assert_eq!(RunRecords::Ok.word(), "ok");
    // Dead records are prunable, so they do not make it full.
    let start = 12345u64;
    for i in 0..MAX_RECORDS {
        std::fs::write(
            run_dir(&t).join(format!("cli-{}.json", 4_000_000 + i)),
            json!({"pid": 4_000_000 + i, "start": start, "kind": "cli", "unit": null}).to_string(),
        )
        .unwrap();
    }
    assert_eq!(state(&root), RunRecords::Ok);
    // Read-only: nothing was pruned by looking.
    assert_eq!(
        std::fs::read_dir(run_dir(&t)).unwrap().count() - 1,
        MAX_RECORDS
    );
    put_live_records(&t, MAX_RECORDS);
    assert_eq!(state(&root), RunRecords::Full);
    assert_eq!(RunRecords::Full.word(), "full");
    // No marker, or no `run/` at all: unavailable.
    let t2 = TempDir::new();
    let bare = t2.root();
    assert_eq!(state(&bare), RunRecords::Unavailable);
    std::fs::remove_file(run_dir(&t).join(OWNED_DATA)).unwrap();
    assert_eq!(state(&root), RunRecords::Unavailable);
    assert_eq!(RunRecords::Unavailable.word(), "unavailable");
}

#[test]
fn more_entries_than_the_scan_limit_is_saturated_even_without_json_names() {
    let t = TempDir::new();
    let root = root_with_run(&t);
    assert!(!saturated(&root));
    for i in 0..(SCAN_LIMIT + 8) {
        std::fs::write(run_dir(&t).join(format!("x{i}")), b"").unwrap();
    }
    assert!(saturated(&root));
}

#[test]
fn daemon_status_is_excluded_from_run_record_scan_cap_and_pruning() {
    let t = TempDir::new();
    let root = root_with_run(&t);

    // 1) daemon_status_set followed by write() preserves daemon_status.json.
    daemon_status_set(&root, "daemon_not_unit_main").unwrap();
    let mut c = sleeper();
    let h = write(&root, "cli", c.id(), None).unwrap();
    assert_eq!(
        daemon_status_get(&root),
        SlotStatus::Class("daemon_not_unit_main".into())
    );
    drop(h);
    c.kill().unwrap();
    c.wait().unwrap();

    // 2) At-cap live records + daemon_status.json must not count daemon_status.json toward saturated().
    put_live_records(&t, MAX_RECORDS);
    assert!(!saturated(&root));
    assert_eq!(state(&root), RunRecords::Full);

    // 3) sweep_before_start preserves daemon_status.json.
    let t2 = TempDir::new();
    let root2 = root_with_run(&t2);
    daemon_status_set(&root2, "containment_unverified").unwrap();
    crate::sweep::sweep_before_start(&root2, &|_| {}).unwrap();
    assert_eq!(
        daemon_status_get(&root2),
        SlotStatus::Class("containment_unverified".into())
    );
}
