import CryptoKit
import Foundation
import Security

/// Scope carried by a short-lived minted token.
public enum TokenScope: Equatable, Sendable {
    /// Full data-plane session token minted via `POST /auth/token`.
    case session
}

/// In-memory, hash-only, generation-scoped store for short-lived session tokens
/// (openabdev/openab-computer#292 Phase 2).
///
/// Plaintext tokens are returned once at mint time and never retained in memory or written to disk;
/// only their SHA-256 digests are stored and matched in constant time.
public final class SessionTokenStore: @unchecked Sendable {
    public static let defaultSessionTTL: TimeInterval = 900
    public static let defaultMaxSessionTTL: TimeInterval = 3600
    public static let defaultMaxEntries: Int = 2048

    public enum MintError: Error, Equatable, CustomStringConvertible, Sendable {
        case invalidTTL(max: Int)

        public var description: String {
            switch self {
            case .invalidTTL(let max):
                return "ttl_secs must be in 1..=\(max)"
            }
        }
    }

    public struct MintedToken: Sendable, Equatable {
        public let token: String
        public let expiresInSecs: Int
        public let expiresAt: Date
        public let principal: String
        public let generation: UInt64
        public let scope: TokenScope

        public func authTokenJSON() -> JSONValue {
            .object([
                "token": .string(token),
                "token_type": .string("Bearer"),
                "expires_in_secs": .number(Double(expiresInSecs)),
                "expires_at": .string(ISO8601DateFormatter().string(from: expiresAt)),
                "principal": .string(principal),
                "generation": .number(Double(generation)),
            ])
        }
    }

    public struct VerifiedToken: Sendable, Equatable {
        public let principal: String
        public let scope: TokenScope
        public let generation: UInt64
        public let expiresAt: Date
    }

    private struct Entry {
        let digest: [UInt8]
        let principal: String
        let scope: TokenScope
        let expiresAt: Date
        let generation: UInt64
    }

    public let defaultSessionTTL: TimeInterval
    public let maxSessionTTL: TimeInterval
    private let maxEntries: Int
    private let clock: @Sendable () -> Date
    private let lock = NSLock()
    private var generation: UInt64 = 1
    private var entries: [Entry] = []

    public init(
        defaultSessionTTL: TimeInterval = SessionTokenStore.defaultSessionTTL,
        maxSessionTTL: TimeInterval = SessionTokenStore.defaultMaxSessionTTL,
        maxEntries: Int = SessionTokenStore.defaultMaxEntries,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.defaultSessionTTL = max(1, defaultSessionTTL)
        self.maxSessionTTL = max(1, maxSessionTTL)
        self.maxEntries = max(1, maxEntries)
        self.clock = clock
    }

    /// Builds a store honoring `MCP_SESSION_MAX_TTL_SECS` (positive integer >= 1; values
    /// exceeding `Int.max` are clamped to `Int.max`; invalid or non-positive values are ignored
    /// and fall back to `defaultMaxSessionTTL`).
    public static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment
    ) -> SessionTokenStore {
        let maxTTL: TimeInterval
        if let raw = env["MCP_SESSION_MAX_TTL_SECS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = UInt64(raw),
           parsed >= 1 {
            maxTTL = TimeInterval(min(parsed, UInt64(Int.max)))
        } else {
            maxTTL = defaultMaxSessionTTL
        }
        return SessionTokenStore(
            defaultSessionTTL: min(defaultSessionTTL, maxTTL),
            maxSessionTTL: maxTTL
        )
    }

    /// Mints a short-lived session token for `/mcp` and `/attach`.
    public func mintSession(principal: String, ttl: TimeInterval? = nil) throws -> MintedToken {
        let effectiveTTL = ttl ?? defaultSessionTTL
        guard effectiveTTL.isFinite, effectiveTTL >= 1, effectiveTTL <= maxSessionTTL else {
            let maxInt = maxSessionTTL >= Double(Int.max) ? Int.max : Int(maxSessionTTL)
            throw MintError.invalidTTL(max: maxInt)
        }
        let now = clock()
        let expiresAt = now.addingTimeInterval(effectiveTTL)
        return insert(principal: principal, scope: .session, expiresAt: expiresAt, now: now)
    }

    private func insert(
        principal: String,
        scope: TokenScope,
        expiresAt: Date,
        now: Date
    ) -> MintedToken {
        let token = Self.generateHexToken()
        let digest = Self.sha256(token)
        let expiresInSecs = max(0, Int(ceil(expiresAt.timeIntervalSince(now))))

        lock.lock()
        pruneLocked(now: now)
        while entries.count >= maxEntries {
            evictOneLocked()
        }
        let gen = generation
        entries.append(Entry(
            digest: digest,
            principal: principal,
            scope: scope,
            expiresAt: expiresAt,
            generation: gen
        ))
        lock.unlock()

        return MintedToken(
            token: token,
            expiresInSecs: expiresInSecs,
            expiresAt: expiresAt,
            principal: principal,
            generation: gen,
            scope: scope
        )
    }

    /// Evicts the oldest entry belonging to the principal with the most active entries,
    /// preventing a single principal from evicting another principal's active sessions.
    private func evictOneLocked() {
        guard !entries.isEmpty else { return }
        var counts: [String: Int] = [:]
        for entry in entries {
            counts[entry.principal, default: 0] += 1
        }
        var targetPrincipal = entries[0].principal
        var maxCount = 0
        for entry in entries {
            let count = counts[entry.principal, default: 0]
            if count > maxCount {
                maxCount = count
                targetPrincipal = entry.principal
            }
        }
        if let idx = entries.firstIndex(where: { $0.principal == targetPrincipal }) {
            entries.remove(at: idx)
        }
    }

    /// Verifies a presented bearer token against active, non-expired, current-generation digests.
    public func verify(_ token: String) -> VerifiedToken? {
        guard !token.isEmpty else { return nil }
        let candidate = Self.sha256(token)
        let now = clock()

        lock.lock()
        pruneLocked(now: now)
        let currentGen = generation
        var matched: VerifiedToken?
        for entry in entries {
            if entry.generation == currentGen,
               entry.expiresAt > now,
               Self.constantTimeEquals(candidate, entry.digest) {
                matched = VerifiedToken(
                    principal: entry.principal,
                    scope: entry.scope,
                    generation: entry.generation,
                    expiresAt: entry.expiresAt
                )
            }
        }
        lock.unlock()
        return matched
    }

    /// Revokes a single token by its plaintext value (e.g. `DELETE /auth/token`).
    @discardableResult
    public func revoke(token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let candidate = Self.sha256(token)
        lock.lock()
        let before = entries.count
        entries.removeAll { Self.constantTimeEquals(candidate, $0.digest) }
        let removed = entries.count < before
        lock.unlock()
        return removed
    }

    /// Bumps the daemon token generation and clears all prior-generation tokens.
    @discardableResult
    public func bumpGeneration() -> UInt64 {
        lock.lock()
        generation &+= 1
        let gen = generation
        entries.removeAll()
        lock.unlock()
        return gen
    }

    public func currentGeneration() -> UInt64 {
        lock.lock()
        let gen = generation
        lock.unlock()
        return gen
    }

    public func activeCount() -> Int {
        let now = clock()
        lock.lock()
        pruneLocked(now: now)
        let count = entries.count
        lock.unlock()
        return count
    }

    private func pruneLocked(now: Date) {
        let gen = generation
        entries.removeAll { $0.generation != gen || $0.expiresAt <= now }
    }

    private static func generateHexToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed: \(status)")
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256(_ token: String) -> [UInt8] {
        Array(SHA256.hash(data: Data(token.utf8)))
    }

    private static func constantTimeEquals(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}
