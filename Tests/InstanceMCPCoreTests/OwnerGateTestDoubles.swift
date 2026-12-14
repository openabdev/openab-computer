import Foundation
@testable import InstanceMCPCore

/// Owner presence gate with a fixed answer that counts its calls. Never reaches LocalAuthentication.
final class FakeOwnerGate: OwnerPresenceGate, @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: OwnerPresenceOutcome
    private var calls = 0

    init(_ outcome: OwnerPresenceOutcome = .allowed) {
        self.outcome = outcome
    }

    func set(_ next: OwnerPresenceOutcome) {
        lock.withLock { outcome = next }
    }

    var callCount: Int {
        lock.withLock { calls }
    }

    func authorize(reason: String) async -> OwnerPresenceOutcome {
        lock.withLock {
            calls += 1
            return outcome
        }
    }
}

/// Records each grant notification as "kind profile session principal".
final class RecordingGrantNotifier: GrantNotifier, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func ownerGrantEvent(_ kind: String, principal: String, profile: String, session: String, runtimeHost: String) {
        lock.withLock { events.append("\(kind) \(profile) \(session) \(principal)") }
    }

    var recorded: [String] {
        lock.withLock { events }
    }
}

/// Stands in for the runtime's mint call and counts how often it is reached.
final class MintCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0

    var count: Int {
        lock.withLock { n }
    }

    func mint(_ runtime: URL, _ session: String, _ credential: String, _ ttl: TimeInterval) async throws -> (secret: String, expiresIn: TimeInterval) {
        lock.withLock { n += 1 }
        return (secret: "fake-minted-secret", expiresIn: 3600)
    }
}

/// An owner runtime that passes the allow-list. Nothing listens on port 9.
let ownerTestRuntime = URL(string: "wss://127.0.0.1:9")!

func ownerRequest(_ session: String, secret: String? = "fake-secret", admin: String? = nil) -> AttachManager.Request {
    AttachManager.Request(runtime: ownerTestRuntime, session: session, profile: .owner,
                          ttl: 60, secret: secret, adminCredential: admin,
                          legacySlot: secret != nil)
}
