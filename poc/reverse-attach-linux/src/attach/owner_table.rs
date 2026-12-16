//! Owner grants, held in memory only.
//!
//! The table is never written to disk. `store::persistable` skips owner grants, and owner grants
//! are not in the shared registry, so `FileGrantStore` never receives one. A restart starts empty.
//!
//! Every method takes `now` (epoch seconds) from the caller, so tests pass a fake clock and never sleep.
//! A row is live while `now < expires_at_epoch_secs`. At that instant it is expired: `lookup` and `bind`
//! refuse it, and `sweep` removes it.
//!
//! Reconnect (step 5): `bind` looks the row up, checks the secret in constant time, checks expiry and
//! bumps the row's generation, all under one lock. A dial holds a [`Binding`]; a newer `bind` makes the
//! older binding stale, and `is_current` is how the dialer learns it must close.

use super::owner_auth::OwnerRuntimeTarget;
use std::collections::HashMap;
use std::fmt;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;

#[derive(Clone)]
pub(crate) struct OwnerRow {
    pub(crate) id: String,
    pub(crate) session: String,
    /// The attach secret from the mint. Memory only; `Debug` never prints it.
    pub(crate) secret: String,
    pub(crate) expires_at_epoch_secs: u64,
    /// Runtime target class and pinned `100.64.0.0/10` IP(s) captured at grant creation.
    /// `Literal` allows literal/DNS dialing; `VerifiedTailnetPeer` pins the peer IPs for
    /// the grant lifetime (redials rely on `*.ts.net` TLS cert verification if a peer IP changes).
    pub(crate) target: OwnerRuntimeTarget,
}

impl fmt::Debug for OwnerRow {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OwnerRow")
            .field("id", &self.id)
            .field("session", &self.session)
            .field("secret", &"<redacted>")
            .field("expires_at_epoch_secs", &self.expires_at_epoch_secs)
            .field("target", &self.target)
            .finish()
    }
}

/// One successful `bind`. It stays current until the same row is bound again or removed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Binding {
    pub(crate) id: String,
    pub(crate) generation: u64,
}

#[derive(Clone)]
struct Entry {
    row: OwnerRow,
    generation: u64,
}

// The owner socket route inserts rows (owner_socket.rs); the dial loop binds them and `DELETE /attach/{id}` revokes them.
#[derive(Default)]
pub(crate) struct OwnerTable {
    rows: Mutex<HashMap<String, Entry>>,
}

impl OwnerTable {
    /// Insert `row` under the lock. Returns false, and changes nothing, when the id is already present.
    pub(crate) fn insert(&self, row: OwnerRow) -> bool {
        let mut rows = self.rows.lock().unwrap_or_else(|p| p.into_inner());
        if rows.contains_key(&row.id) {
            return false;
        }
        rows.insert(row.id.clone(), Entry { row, generation: 0 });
        true
    }

    /// The row for `id` while it is live at `now`. An expired row is refused (None) even before `sweep` removes it.
    pub(crate) fn lookup(&self, id: &str, now: u64) -> Option<OwnerRow> {
        let rows = self.rows.lock().unwrap_or_else(|p| p.into_inner());
        rows.get(id)
            .filter(|e| now < e.row.expires_at_epoch_secs)
            .map(|e| e.row.clone())
    }

    /// Look up `id`, check `secret` against the row in constant time, check that the row is live at
    /// `now`, and bump its generation. All four happen under one lock. Returns None, and changes
    /// nothing, for an unknown id, an empty or wrong secret, or an expired row.
    pub(crate) fn bind(&self, id: &str, secret: &str, now: u64) -> Option<Binding> {
        let mut rows = self.rows.lock().unwrap_or_else(|p| p.into_inner());
        let entry = rows.get_mut(id)?;
        if now >= entry.row.expires_at_epoch_secs
            || secret.is_empty()
            || !secret_eq(&entry.row.secret, secret)
        {
            return None;
        }
        entry.generation += 1;
        Some(Binding {
            id: id.to_string(),
            generation: entry.generation,
        })
    }

    /// True while `binding` is the newest generation of a row that is still live at `now`.
    pub(crate) fn is_current(&self, binding: &Binding, now: u64) -> bool {
        let rows = self.rows.lock().unwrap_or_else(|p| p.into_inner());
        rows.get(&binding.id).is_some_and(|e| {
            now < e.row.expires_at_epoch_secs && e.generation == binding.generation
        })
    }

    /// Remove and return the row for `id`, if any.
    pub(crate) fn remove(&self, id: &str) -> Option<OwnerRow> {
        let mut rows = self.rows.lock().unwrap_or_else(|p| p.into_inner());
        rows.remove(id).map(|e| e.row)
    }

    /// Remove the row `binding` was bound to, when that binding is still the newest generation of it (or
    /// when there is no binding). A row a newer bind has taken over stays for that bind. Returns whether
    /// a row was removed.
    pub(crate) fn retire(&self, id: &str, binding: Option<&Binding>) -> bool {
        let mut rows = self.rows.lock().unwrap_or_else(|p| p.into_inner());
        match rows.get(id) {
            Some(e) if binding.is_none_or(|b| b.generation == e.generation) => {
                rows.remove(id);
                true
            }
            _ => false,
        }
    }

    /// Remove the row for `id` only when it is expired at `now`.
    pub(crate) fn remove_if_expired(&self, id: &str, now: u64) -> bool {
        let mut rows = self.rows.lock().unwrap_or_else(|p| p.into_inner());
        match rows.get(id) {
            Some(e) if now >= e.row.expires_at_epoch_secs => {
                rows.remove(id);
                true
            }
            _ => false,
        }
    }

    /// Remove every row expired at `now`. Returns the removed ids, sorted.
    pub(crate) fn sweep(&self, now: u64) -> Vec<String> {
        let mut rows = self.rows.lock().unwrap_or_else(|p| p.into_inner());
        let mut expired: Vec<String> = rows
            .values()
            .filter(|e| now >= e.row.expires_at_epoch_secs)
            .map(|e| e.row.id.clone())
            .collect();
        expired.sort();
        for id in &expired {
            rows.remove(id);
        }
        expired
    }
}

/// Owner revoke, in the order the design requires: remove the row under the table
/// lock, then, only after the lock is released, mark the grant cancelled so its socket and calls close. A reconnect
/// that takes the lock afterwards finds no row, and a bind that took it first is stale once the flag is set.
/// Returns whether a row was removed.
pub(crate) fn revoke_owner(table: &OwnerTable, id: &str, cancelled: &AtomicBool) -> bool {
    revoke_owner_with(table, id, cancelled, || {})
}

/// `revoke_owner`, with `after_row_removed` run between the row removal and the cancel flag. Tests use it to
/// run a reconnect inside the revoke window.
pub(crate) fn revoke_owner_with(
    table: &OwnerTable,
    id: &str,
    cancelled: &AtomicBool,
    after_row_removed: impl FnOnce(),
) -> bool {
    let removed = table.remove(id).is_some();
    after_row_removed();
    cancelled.store(true, Ordering::Release);
    removed
}

/// Compare two secrets without an early exit on the first differing byte. The only thing it reveals is
/// the length, and the length of a minted secret is fixed.
fn secret_eq(stored: &str, given: &str) -> bool {
    let (a, b) = (stored.as_bytes(), given.as_bytes());
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}
