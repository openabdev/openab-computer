import Foundation
import LocalAuthentication

/// Result of asking the person at this Mac to confirm an owner grant.
public enum OwnerPresenceOutcome: Sendable, Equatable {
    case allowed
    case denied
    case cancelled
    /// No check could run (no GUI session, no owner password or biometric set, or an error we do not map).
    /// Owner grants fail closed on this.
    case unavailable
}

public protocol OwnerPresenceGate: Sendable {
    func authorize(reason: String) async -> OwnerPresenceOutcome
}

/// The default gate. Refuses every owner grant, so a caller that forgets to wire a real gate fails closed.
public struct DenyingOwnerGate: OwnerPresenceGate {
    public init() {}
    public func authorize(reason: String) async -> OwnerPresenceOutcome { .unavailable }
}

/// Asks the macOS owner for presence through LocalAuthentication (Touch ID, or the account password).
public struct LocalAuthOwnerGate: OwnerPresenceGate {
    public init() {}

    public func authorize(reason: String) async -> OwnerPresenceOutcome {
        let context = LAContext()
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            return .unavailable
        }
        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return Self.outcome(success: ok, errorCode: nil)
        } catch {
            return Self.outcome(success: false, errorCode: (error as NSError).code)
        }
    }

    /// Pure mapping from an evaluation result to an outcome. Unit-tested without calling LocalAuthentication.
    static func outcome(success: Bool, errorCode: Int?) -> OwnerPresenceOutcome {
        if success { return .allowed }
        guard let code = errorCode, let error = LAError.Code(rawValue: code) else { return .unavailable }
        switch error {
        case .userCancel, .systemCancel, .appCancel:
            return .cancelled
        case .authenticationFailed, .userFallback:
            return .denied
        default:
            return .unavailable
        }
    }
}
