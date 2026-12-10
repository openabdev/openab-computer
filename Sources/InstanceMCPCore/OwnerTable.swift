import Foundation

/// Owner grants, held in memory only.
///
/// The table is never written to disk. `AttachManager.persist()` skips owner grants, so
/// `FileGrantStore` never receives one, and a restart starts with an empty table.
///
/// Every method takes `now` from the caller, so tests pass a fake clock and never sleep.
/// A row is live while `now < expiresAt`. At `expiresAt` it is expired: `lookup` and `bind` refuse it,
/// and `sweep` removes it.
///
/// Reconnect (step 5): `bind` looks the row up, compares the secret in constant time, checks expiry and
/// bumps the row's generation, all under one lock. A dial holds a `Binding`; a newer `bind` makes the
/// older binding stale, and `isCurrent` is how the dialer learns it must close.
public final class OwnerTable: @unchecked Sendable {
    public struct Row: Sendable, Equatable {
        public let id: String
        public let session: String
        /// The attach secret from the mint. Memory only.
        public let secret: String
        public let expiresAt: Date

        public init(id: String, session: String, secret: String, expiresAt: Date) {
            self.id = id
            self.session = session
            self.secret = secret
            self.expiresAt = expiresAt
        }
    }

    /// One successful `bind`. It stays current until the same row is bound again or removed.
    public struct Binding: Sendable, Equatable {
        public let id: String
        public let generation: UInt64
    }

    private struct Entry {
        var row: Row
        var generation: UInt64
    }

    private let lock = NSLock()
    private var rows: [String: Entry] = [:]

    public init() {}

    /// Insert `row` under the lock. Returns false, and changes nothing, when the id is already present.
    @discardableResult
    public func insert(_ row: Row) -> Bool {
        lock.withLock {
            guard rows[row.id] == nil else { return false }
            rows[row.id] = Entry(row: row, generation: 0)
            return true
        }
    }

    /// The row for `id` while it is live at `now`. An expired row is refused (nil) even before `sweep` removes it.
    public func lookup(_ id: String, now: Date) -> Row? {
        lock.withLock {
            guard let entry = rows[id], now < entry.row.expiresAt else { return nil }
            return entry.row
        }
    }

    /// Look up `id`, check `secret` against the row in constant time, check that the row is live at `now`,
    /// and bump its generation. All four happen under one lock. Returns nil, and changes nothing, for an
    /// unknown id, an empty or wrong secret, or an expired row.
    public func bind(_ id: String, secret: String, now: Date) -> Binding? {
        lock.withLock {
            guard var entry = rows[id], now < entry.row.expiresAt, !secret.isEmpty,
                  OwnerTable.constantTimeEqual(entry.row.secret, secret) else { return nil }
            entry.generation += 1
            rows[id] = entry
            return Binding(id: id, generation: entry.generation)
        }
    }

    /// True while `binding` is the newest generation of a row that is still live at `now`.
    public func isCurrent(_ binding: Binding, now: Date) -> Bool {
        lock.withLock {
            guard let entry = rows[binding.id] else { return false }
            return now < entry.row.expiresAt && entry.generation == binding.generation
        }
    }

    /// Remove and return the row for `id`, if any. Removing the row makes every `Binding` for it stale: `isCurrent` is false from here on.
    @discardableResult
    public func remove(_ id: String) -> Row? {
        lock.withLock { rows.removeValue(forKey: id)?.row }
    }

    /// Owner creation, second half. The row was inserted pending: empty secret, no connection. Store the minted
    /// secret and bind it, all under one lock. Returns nil, and stores nothing, when the row is gone (a revoke ran
    /// during the mint), already bound, or expired. The caller then drops the secret.
    public func commit(_ id: String, secret: String, expiresAt: Date, now: Date) -> Binding? {
        lock.withLock {
            guard var entry = rows[id], entry.row.secret.isEmpty, !secret.isEmpty, now < expiresAt else { return nil }
            entry.row = Row(id: id, session: entry.row.session, secret: secret, expiresAt: expiresAt)
            entry.generation += 1
            rows[id] = entry
            return Binding(id: id, generation: entry.generation)
        }
    }

    /// Every row id, sorted. For tests and diagnostics.
    public var ids: [String] {
        lock.withLock { rows.keys.sorted() }
    }

    /// Remove every row expired at `now`. Returns the removed ids, sorted.
    @discardableResult
    public func sweep(now: Date) -> [String] {
        lock.withLock {
            let expired = rows.values.filter { !(now < $0.row.expiresAt) }.map(\.row.id).sorted()
            for id in expired { rows.removeValue(forKey: id) }
            return expired
        }
    }

    /// Compare two secrets without an early exit on the first differing byte. The only thing it reveals
    /// is the length, and the length of a minted secret is fixed.
    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8)
        let y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in x.indices { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}
