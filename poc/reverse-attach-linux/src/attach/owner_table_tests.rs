//! Owner table with a fake clock. No test sleeps.

use super::owner_table::{revoke_owner, revoke_owner_with, OwnerRow, OwnerTable};
use std::sync::atomic::{AtomicBool, Ordering};

const DAY: u64 = 24 * 3600;
const T0: u64 = 1_800_000_000;
const SECRET: &str = "fake-secret-owner-grant-0001";

fn row(id: &str, expires_at: u64) -> OwnerRow {
    OwnerRow {
        id: id.into(),
        session: "s1".into(),
        secret: SECRET.into(),
        expires_at_epoch_secs: expires_at,
        target: super::owner_auth::OwnerRuntimeTarget::Literal,
    }
}

#[test]
fn created_owner_row_is_refused_at_its_expiry_and_swept() {
    let table = OwnerTable::default();
    assert!(table.insert(row("g1", T0 + 60)));
    assert!(table.lookup("g1", T0 + 59).is_some());
    assert!(
        table.lookup("g1", T0 + 60).is_none(),
        "expired row must be refused"
    );
    assert_eq!(table.sweep(T0 + 60), vec!["g1".to_string()]);
    assert!(table.lookup("g1", T0 + 59).is_none(), "swept row is gone");
}

#[test]
fn a_one_year_grant_is_still_present_at_364_days() {
    let table = OwnerTable::default();
    let year = 365 * DAY;
    assert!(table.insert(row("year", T0 + year)));
    assert!(table.sweep(T0 + 364 * DAY).is_empty());
    assert!(table.lookup("year", T0 + 364 * DAY).is_some());
    assert!(table.lookup("year", T0 + year).is_none());
}

#[test]
fn sweep_removes_only_the_expired_rows() {
    let table = OwnerTable::default();
    table.insert(row("short", T0 + DAY));
    table.insert(row("long", T0 + 365 * DAY));
    assert_eq!(table.sweep(T0 + 2 * DAY), vec!["short".to_string()]);
    assert!(table.lookup("long", T0 + 2 * DAY).is_some());
}

#[test]
fn insert_refuses_a_duplicate_id_and_keeps_the_first_row() {
    let table = OwnerTable::default();
    assert!(table.insert(row("dup", T0 + DAY)));
    assert!(!table.insert(row("dup", T0 + 2 * DAY)));
    assert_eq!(
        table.lookup("dup", T0).unwrap().expires_at_epoch_secs,
        T0 + DAY
    );
}

#[test]
fn remove_returns_the_row_and_the_id_is_then_unknown() {
    let table = OwnerTable::default();
    table.insert(row("r", T0 + DAY));
    assert_eq!(table.remove("r").map(|r| r.id), Some("r".to_string()));
    assert!(table.lookup("r", T0).is_none());
    assert!(table.remove("r").is_none());
}

#[test]
fn a_process_restart_starts_with_an_empty_owner_table() {
    // Restart clearing: the table is memory only, so a new process
    // knows no row from the old one and refuses its secret.
    let before = OwnerTable::default();
    assert!(before.insert(row("r", T0 + DAY)));
    drop(before);
    let after = OwnerTable::default();
    assert!(after.lookup("r", T0).is_none());
    assert!(after.bind("r", SECRET, T0).is_none());
    assert!(after.remove("r").is_none());
}

#[test]
fn reconnect_with_the_right_secret_while_unexpired_is_accepted() {
    let table = OwnerTable::default();
    table.insert(row("g1", T0 + 60));
    let b = table
        .bind("g1", SECRET, T0 + 59)
        .expect("right secret, unexpired");
    assert_eq!(b.generation, 1);
    assert!(table.is_current(&b, T0 + 59));
}

#[test]
fn a_wrong_or_empty_or_prefix_secret_is_refused_and_changes_nothing() {
    let table = OwnerTable::default();
    table.insert(row("g1", T0 + DAY));
    let wrong = "fake-secret-owner-grant-0002";
    assert!(table.bind("g1", wrong, T0).is_none(), "one byte off");
    assert!(table.bind("g1", "", T0).is_none(), "empty secret");
    assert!(
        table.bind("g1", &SECRET[..SECRET.len() - 1], T0).is_none(),
        "prefix"
    );
    assert!(table.bind("no-such", SECRET, T0).is_none(), "unknown id");
    // None of the refusals bumped the generation: the first good bind is generation 1.
    assert_eq!(table.bind("g1", SECRET, T0).unwrap().generation, 1);
}

#[test]
fn an_expired_row_refuses_even_the_right_secret() {
    let table = OwnerTable::default();
    table.insert(row("g1", T0 + 60));
    assert!(table.bind("g1", SECRET, T0 + 60).is_none());
    assert!(table.bind("g1", SECRET, T0 + 61).is_none());
}

#[test]
fn a_second_bind_closes_the_older_generation_and_the_newer_stays() {
    let table = OwnerTable::default();
    table.insert(row("g1", T0 + DAY));
    let older = table.bind("g1", SECRET, T0).unwrap();
    let newer = table.bind("g1", SECRET, T0 + 1).unwrap();
    assert_eq!((older.generation, newer.generation), (1, 2));
    assert!(
        !table.is_current(&older, T0 + 1),
        "older generation must be closed"
    );
    assert!(table.is_current(&newer, T0 + 1), "newer generation stays");
}

#[test]
fn a_row_removed_after_bind_is_no_longer_current() {
    let table = OwnerTable::default();
    table.insert(row("g1", T0 + DAY));
    let b = table.bind("g1", SECRET, T0).unwrap();
    table.remove("g1");
    assert!(!table.is_current(&b, T0));
}

#[test]
fn a_bound_generation_stops_being_current_at_the_row_expiry() {
    let table = OwnerTable::default();
    table.insert(row("g1", T0 + 60));
    let b = table.bind("g1", SECRET, T0).unwrap();
    assert!(table.is_current(&b, T0 + 59));
    assert!(!table.is_current(&b, T0 + 60));
}

/// Revoke order (step 6): the row is removed under the lock before the grant is marked cancelled. A reconnect
/// that runs inside that window, after the removal and before the flag, is refused.
#[test]
fn reconnect_is_refused_when_revoke_removes_the_row_before_it_cancels() {
    let table = OwnerTable::default();
    table.insert(row("g1", T0 + DAY));
    let cancelled = AtomicBool::new(false);
    let removed = revoke_owner_with(&table, "g1", &cancelled, || {
        assert!(
            table.bind("g1", SECRET, T0).is_none(),
            "a reconnect inside the revoke window was accepted"
        );
        assert!(
            !cancelled.load(Ordering::Acquire),
            "the grant was cancelled before its row was removed"
        );
    });
    assert!(removed);
    assert!(cancelled.load(Ordering::Acquire));
    assert!(table.bind("g1", SECRET, T0).is_none());
}

/// A binding taken before the revoke is not current after it.
#[test]
fn a_bind_before_revoke_is_stale_after_it() {
    let table = OwnerTable::default();
    table.insert(row("g1", T0 + DAY));
    let b = table.bind("g1", SECRET, T0).unwrap();
    let cancelled = AtomicBool::new(false);
    assert!(revoke_owner(&table, "g1", &cancelled));
    assert!(!table.is_current(&b, T0));
    assert!(cancelled.load(Ordering::Acquire));
}

#[test]
fn debug_output_never_prints_the_secret() {
    let text = format!("{:?}", row("g1", T0));
    assert!(!text.contains(SECRET), "{text}");
    assert!(text.contains("<redacted>"), "{text}");
}
