//! Run records: one small file per live child under `run/` (ADR linux-browser-tier "Data layout and
//! ownership", R3.3 `browser_running`; L2). `remove` refuses to delete while one names a live
//! process, and the start-time sweep leaves alone what a live record claims.
//!
//! - `run/<kind>-<pid>.json` holds `{"pid":N,"start":T,"kind":"managed"|"cli","unit":"<name>.service"}`.
//!   `T` is field 22 of `/proc/<pid>/stat`, so a reused PID is not mistaken for the recorded process.
//!   `state::live_run_records` reads only `pid` and `start`; the other fields are ours.
//! - Bounded: a record is at most `RUN_RECORD_CAP` (4 KiB), at most `MAX_RECORDS` are read, dead
//!   ones and `.json` files that are not a record at all (junk) are pruned on every write, and a
//!   `run/` with more than `MAX_RECORDS` record files or more than `SCAN_LIMIT` entries is
//!   `saturated`: the sweep refuses (fail closed), because a name past the cap is not read. A write
//!   is refused (`run_records_full`) once `MAX_RECORDS` files remain after pruning. `run/` must
//!   carry its marker; without it nothing is written.
//! - Reached only through directory fds with `O_NOFOLLOW` (`state.rs`), created 0600.
//! - A record names no profile path, URL, token or stderr text: a PID, a start time and two fixed
//!   strings.

use std::os::fd::OwnedFd;

use rustix::fs::Stat;
use serde_json::{json, Value};

use crate::state::{self, Fail, Root, IO, OWNED_DATA, R, RUN_RECORD_CAP};

/// The most run records that may exist at once, live or not yet pruned.
pub const MAX_RECORDS: usize = 64;
/// The most directory entries listed when reading `run/`; more than this is `saturated`.
const SCAN_LIMIT: usize = 4096;
/// The marker of the five-failure latch (`child.rs`). Not a run record; it holds no PID.
pub const LATCH_NAME: &str = "latch.json";
/// The recorded refusal that D17 needs before `--use-system-chromium` may be offered (a later PR reads it; `--use-system-chromium` is not available in this build).
pub const REFUSAL_NAME: &str = "refusal.json";
/// The only classes a D17 refusal record may hold.
pub const REFUSALS: [&str; 2] = ["launch_refused", "sandbox_unavailable"];
/// Daemon-owned containment status record, isolated from D17 `refusal.json`.
pub const DAEMON_STATUS_NAME: &str = "daemon_status.json";
/// The only classes a daemon status record may hold.
pub const DAEMON_STATUSES: [&str; 2] = ["daemon_not_unit_main", "containment_unverified"];

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SlotStatus {
    Absent,
    Class(String),
    Unreadable,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Record {
    pub name: String,
    pub pid: u32,
    pub start: u64,
    pub kind: String,
    pub unit: Option<String>,
}

impl Record {
    /// The recorded process still exists with the recorded start time.
    pub fn is_live(&self) -> bool {
        self.pid > 0 && state::proc_start_time(self.pid) == Some(self.start)
    }
}

/// A unit name that is safe to hand to `systemctl` as an argument.
pub fn is_unit_name(s: &str) -> bool {
    s.len() <= 96
        && s.ends_with(".service")
        && !s.starts_with(['-', '.'])
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-' | b'@' | b':'))
}

fn kind_ok(k: &str) -> bool {
    matches!(k, "managed" | "cli")
}

/// Opens `run/`, refusing a missing marker.
pub fn open_run(root: &Root) -> R<OwnedFd> {
    let run = state::open_dir_at(root.fd(), "run")?;
    if !state::marker_present(&run, OWNED_DATA) {
        return Err(Fail("run_dir_unmarked"));
    }
    Ok(run)
}

fn parse(name: &str, bytes: &[u8]) -> Option<Record> {
    let v: Value = serde_json::from_slice(bytes).ok()?;
    let pid = v.get("pid")?.as_u64()?;
    let start = v.get("start")?.as_u64()?;
    if pid == 0 || pid > u32::MAX as u64 {
        return None;
    }
    let kind = v.get("kind").and_then(Value::as_str).unwrap_or("");
    let unit = v
        .get("unit")
        .and_then(Value::as_str)
        .filter(|u| is_unit_name(u))
        .map(str::to_string);
    Some(Record {
        name: name.to_string(),
        pid: pid as u32,
        start,
        kind: if kind_ok(kind) { kind } else { "" }.to_string(),
        unit,
    })
}

/// What a look at `run/` found.
struct Scan {
    /// Every parsable record, with the identity of the file that was read.
    records: Vec<(Record, Stat)>,
    /// `.json` names that are neither the latch, the refusal, nor the daemon status, with the
    /// identity of each one that could not be read or is not a record: junk, which `prune_in`
    /// removes.
    junk: Vec<(String, Stat)>,
    /// `.json` names that are neither the latch, the refusal, nor the daemon status: parsable or
    /// not.
    candidates: usize,
    /// More than `SCAN_LIMIT` directory entries: the listing is incomplete.
    overflow: bool,
    /// The directory could not be listed at all.
    unreadable: bool,
}

impl Scan {
    /// Too large to be sure nothing is hidden: a name past `MAX_RECORDS` is counted, not read, and
    /// an unreadable directory cannot be shown to be empty. The sweep fails closed on it. Exactly
    /// `MAX_RECORDS` files are all read, so they are not saturated (#132).
    fn saturated(&self) -> bool {
        self.overflow || self.candidates > MAX_RECORDS
    }

    /// Whether one more record would exceed the cap, counting only what a prune would leave.
    fn full_after_prune(&self) -> bool {
        let dead = self.records.iter().filter(|(r, _)| !r.is_live()).count();
        let removable = dead + self.junk.len();
        self.overflow || self.candidates.saturating_sub(removable) >= MAX_RECORDS
    }
}

fn scan(run: &OwnedFd) -> Scan {
    let mut s = Scan {
        records: Vec::new(),
        junk: Vec::new(),
        candidates: 0,
        overflow: false,
        unreadable: false,
    };
    let Ok(dir) = rustix::fs::Dir::read_from(run) else {
        // An unreadable directory cannot be shown to be empty.
        s.overflow = true;
        s.unreadable = true;
        return s;
    };
    let mut names = Vec::new();
    let mut seen = 0usize;
    for e in dir.flatten() {
        seen += 1;
        if seen > SCAN_LIMIT {
            s.overflow = true;
            break;
        }
        let n = e.file_name().to_bytes();
        if n.ends_with(b".json")
            && n != LATCH_NAME.as_bytes()
            && n != REFUSAL_NAME.as_bytes()
            && n != DAEMON_STATUS_NAME.as_bytes()
        {
            s.candidates += 1;
            // Past the cap the names are counted but not read: reads stay bounded.
            if names.len() < MAX_RECORDS {
                if let Ok(t) = std::str::from_utf8(n) {
                    names.push(t.to_string());
                }
            }
        }
    }
    for n in names {
        match state::read_file_id(run, &n, RUN_RECORD_CAP) {
            Ok((bytes, id)) => match parse(&n, &bytes) {
                Some(r) => s.records.push((r, id)),
                None => s.junk.push((n, id)),
            },
            // Not a small regular file: junk too, if it can be identified to remove exactly it.
            Err(_) => {
                // A directory cannot be unlinked as a file, so it is not removable junk: it keeps
                // counting toward the cap, and the status says `full` rather than promising a prune.
                if let Ok(Some(id)) = state::lstat_at(run, &n) {
                    if !state::is_dir(&id) {
                        s.junk.push((n, id));
                    }
                }
            }
        }
    }
    s
}

/// Every parsable record in `run/` with the identity of the file that was read.
fn read_all(run: &OwnedFd) -> Vec<(Record, Stat)> {
    scan(run).records
}

/// True when `run/` holds `MAX_RECORDS` or more record files (parsable or not) or is too large to
/// list. A caller that must not miss a live record (the sweep) refuses to act then; `write`
/// refuses to add one.
pub fn saturated(root: &Root) -> bool {
    open_run(root).is_ok_and(|run| scan(&run).saturated())
}

/// The records whose process is alive. A missing or unmarked `run/` gives none.
pub fn live(root: &Root) -> Vec<Record> {
    let Ok(run) = open_run(root) else {
        return Vec::new();
    };
    read_all(&run)
        .into_iter()
        .map(|(r, _)| r)
        .filter(Record::is_live)
        .collect()
}

/// Whether the run records can take one more, for `browser status`: `Ok`, `Full` (a managed start
/// would refuse with `run_records_full` even after pruning) or `Unavailable` (`run/` missing,
/// unmarked or unreadable). Reads only; nothing is pruned.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RunRecords {
    Ok,
    Full,
    Unavailable,
}

impl RunRecords {
    pub fn word(self) -> &'static str {
        match self {
            RunRecords::Ok => "ok",
            RunRecords::Full => "full",
            RunRecords::Unavailable => "unavailable",
        }
    }
}

pub fn state(root: &Root) -> RunRecords {
    let Ok(run) = open_run(root) else {
        return RunRecords::Unavailable;
    };
    let s = scan(&run);
    if s.unreadable {
        RunRecords::Unavailable
    } else if s.full_after_prune() {
        RunRecords::Full
    } else {
        RunRecords::Ok
    }
}

/// Dead records, as `(name, unit)`, removed. The unit is returned so the caller can stop it.
pub fn prune_dead(root: &Root) -> Vec<(String, Option<String>)> {
    let Ok(run) = open_run(root) else {
        return Vec::new();
    };
    prune_in(&run)
}

fn prune_in(run: &OwnedFd) -> Vec<(String, Option<String>)> {
    let mut gone = Vec::new();
    let s = scan(run);
    for (r, id) in s.records {
        if !r.is_live() && state::unlink_if_same(run, &r.name, &id).is_ok() {
            gone.push((r.name, r.unit));
        }
    }
    // A `.json` file in `run/` that is not a record (a crash that left a torn file, or a stray
    // one) counts against the cap but could never be pruned, so it blocked every managed start for
    // good. `run/` is marker-gated (`open_run`) and only the identity that was read is removed.
    for (name, id) in s.junk {
        let _ = state::unlink_if_same(run, &name, &id);
    }
    gone
}

/// A written record. Dropping it removes the file, only while it is still the file that was written.
pub struct Handle {
    run: OwnedFd,
    name: String,
    id: Stat,
}

impl Handle {
    #[cfg(test)]
    pub fn name(&self) -> &str {
        &self.name
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        let _ = state::unlink_if_same(&self.run, &self.name, &self.id);
    }
}

/// Writes the record of a child that was just started. Dead records are pruned first; with
/// `MAX_RECORDS` already present the write is refused.
pub fn write(root: &Root, kind: &str, pid: u32, unit: Option<&str>) -> R<Handle> {
    if !kind_ok(kind) || pid == 0 || unit.is_some_and(|u| !is_unit_name(u)) {
        return Err(Fail("run_record_invalid"));
    }
    let start = state::proc_start_time(pid).ok_or(Fail("run_record_invalid"))?;
    let run = open_run(root)?;
    prune_in(&run);
    // One more must fit: refuse when `MAX_RECORDS` files remain, and when the listing is
    // incomplete (fail closed).
    let s = scan(&run);
    if s.overflow || s.candidates >= MAX_RECORDS {
        return Err(Fail("run_records_full"));
    }
    let name = format!("{kind}-{pid}.json");
    let bytes = json!({"pid": pid, "start": start, "kind": kind, "unit": unit}).to_string();
    debug_assert!(bytes.len() as u64 <= RUN_RECORD_CAP);
    state::write_record(&run, &name, bytes.as_bytes())?;
    let id = match state::lstat_at(&run, &name) {
        Ok(Some(st)) => st,
        _ => return Err(IO),
    };
    Ok(Handle { run, name, id })
}

/// The latch of five failures in two minutes (R1.5), as a file so that `browser status --retry`,
/// a different process, can clear it.
pub fn latch_set(root: &Root) -> R<()> {
    let run = open_run(root)?;
    match state::write_record(&run, LATCH_NAME, br#"{"latched":true}"#) {
        Ok(()) => Ok(()),
        // Already latched.
        Err(_) if matches!(state::lstat_at(&run, LATCH_NAME), Ok(Some(_))) => Ok(()),
        Err(e) => Err(e),
    }
}

pub fn latch_is_set(root: &Root) -> bool {
    open_run(root).is_ok_and(|run| matches!(state::lstat_at(&run, LATCH_NAME), Ok(Some(_))))
}

/// Removes the latch. True when there was one.
pub fn latch_clear(root: &Root) -> bool {
    let Ok(run) = open_run(root) else {
        return false;
    };
    match state::read_file_id(&run, LATCH_NAME, 256) {
        Ok((_, id)) => state::unlink_if_same(&run, LATCH_NAME, &id).is_ok(),
        Err(_) => false,
    }
}

fn write_slot_atomic(root: &Root, name: &str, allowed: &[&str], class: &str) -> R<()> {
    if !allowed.contains(&class) {
        return Err(Fail("run_record_invalid"));
    }
    let run = open_run(root)?;
    let body = json!({"class": class, "at": state::now_iso8601()}).to_string();
    for _ in 0..2 {
        match state::lstat_at(&run, name)? {
            None => match state::write_record(&run, name, body.as_bytes()) {
                Ok(()) => return Ok(()),
                Err(_) if matches!(state::lstat_at(&run, name), Ok(Some(_))) => continue,
                Err(e) => return Err(e),
            },
            Some(st) => {
                let is_reg = rustix::fs::FileType::from_raw_mode(st.st_mode)
                    == rustix::fs::FileType::RegularFile;
                if is_reg && st.st_size >= 0 && (st.st_size as u64) <= RUN_RECORD_CAP {
                    match state::read_file_id(&run, name, RUN_RECORD_CAP) {
                        Ok((cur_bytes, _)) => {
                            match state::write_record_cas(&run, name, body.as_bytes(), &cur_bytes) {
                                Ok(()) => return Ok(()),
                                Err(Fail("record_changed")) => continue,
                                Err(e) => return Err(e),
                            }
                        }
                        Err(_) => continue,
                    }
                }
                // Oversized or non-regular file (e.g. symlink/FIFO): unlink it and write fresh.
                match state::unlink_if_same(&run, name, &st) {
                    Ok(()) => match state::write_record(&run, name, body.as_bytes()) {
                        Ok(()) => return Ok(()),
                        Err(_) if matches!(state::lstat_at(&run, name), Ok(Some(_))) => continue,
                        Err(e) => return Err(e),
                    },
                    Err(Fail("record_changed")) => continue,
                    Err(e) => return Err(e),
                }
            }
        }
    }
    Err(Fail("record_changed"))
}

fn slot_status(root: &Root, name: &str, allowed: &[&str]) -> SlotStatus {
    match state::lstat_at(root.fd(), "run") {
        Ok(None) => return SlotStatus::Absent,
        Err(_) => return SlotStatus::Unreadable,
        Ok(Some(_)) => {}
    }
    let Ok(run) = open_run(root) else {
        return SlotStatus::Unreadable;
    };
    match state::lstat_at(&run, name) {
        Ok(None) => SlotStatus::Absent,
        Err(_) => SlotStatus::Unreadable,
        Ok(Some(_)) => {
            let Ok((bytes, _)) = state::read_file_id(&run, name, RUN_RECORD_CAP) else {
                return SlotStatus::Unreadable;
            };
            let Ok(v) = serde_json::from_slice::<Value>(&bytes) else {
                return SlotStatus::Unreadable;
            };
            match v.get("class").and_then(Value::as_str) {
                Some(c) if allowed.contains(&c) => SlotStatus::Class(c.to_string()),
                _ => SlotStatus::Unreadable,
            }
        }
    }
}

/// Records that the pinned Chromium was refused on this host (`launch_refused`,
/// `sandbox_unavailable`), atomically replacing an earlier record. Holds the class and the time, nothing else.
pub fn refusal_set(root: &Root, class: &str) -> R<()> {
    write_slot_atomic(root, REFUSAL_NAME, &REFUSALS, class)
}

/// The recorded D17 refusal status (distinguishing absent from corrupt/unreadable).
pub fn refusal_status(root: &Root) -> SlotStatus {
    slot_status(root, REFUSAL_NAME, &REFUSALS)
}

/// The recorded refusal class, if one exists and is one of the two fixed D17 classes.
#[cfg(test)]
pub fn refusal_get(root: &Root) -> Option<String> {
    match refusal_status(root) {
        SlotStatus::Class(c) => Some(c),
        SlotStatus::Absent | SlotStatus::Unreadable => None,
    }
}

/// Records a daemon-owned containment status (`daemon_not_unit_main`, `containment_unverified`),
/// atomically replacing any earlier daemon status record.
pub fn daemon_status_set(root: &Root, class: &str) -> R<()> {
    write_slot_atomic(root, DAEMON_STATUS_NAME, &DAEMON_STATUSES, class)
}

/// The recorded daemon status (distinguishing absent from corrupt/unreadable).
pub fn daemon_status_get(root: &Root) -> SlotStatus {
    slot_status(root, DAEMON_STATUS_NAME, &DAEMON_STATUSES)
}

/// Returns the current `lstat` identity of `daemon_status.json` if any entry exists (valid or unreadable).
pub fn daemon_status_lstat(root: &Root) -> Option<rustix::fs::Stat> {
    let run = open_run(root).ok()?;
    state::lstat_at(&run, DAEMON_STATUS_NAME).ok().flatten()
}

/// Reads the daemon status along with its file identity (`Stat`) for CAS clearing.
#[cfg(test)]
pub fn daemon_status_read_id(root: &Root) -> Option<(String, rustix::fs::Stat)> {
    let run = open_run(root).ok()?;
    let (bytes, id) = state::read_file_id(&run, DAEMON_STATUS_NAME, RUN_RECORD_CAP).ok()?;
    let v: Value = serde_json::from_slice(&bytes).ok()?;
    let c = v.get("class")?.as_str()?;
    DAEMON_STATUSES.contains(&c).then(|| (c.to_string(), id))
}

/// Conditionally clears `daemon_status.json` only if it still has the exact `Stat` captured before verify.
pub fn daemon_status_clear_if(root: &Root, expected_id: &rustix::fs::Stat) -> R<bool> {
    let run = open_run(root)?;
    match state::unlink_if_same(&run, DAEMON_STATUS_NAME, expected_id) {
        Ok(()) => Ok(true),
        Err(Fail("record_changed")) => Ok(false),
        Err(e) => Err(e),
    }
}

/// Removes `daemon_status.json` if present (including corrupt/oversized regular files).
#[cfg(test)]
pub fn daemon_status_clear(root: &Root) -> R<bool> {
    let run = open_run(root)?;
    match state::lstat_at(&run, DAEMON_STATUS_NAME)? {
        None => Ok(false),
        Some(st) => {
            state::unlink_if_same(&run, DAEMON_STATUS_NAME, &st)?;
            Ok(true)
        }
    }
}

#[cfg(test)]
#[path = "run_record_tests.rs"]
pub(crate) mod tests;
