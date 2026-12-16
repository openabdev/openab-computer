import Foundation

/// Normalized operator inputs from the standalone owner-grant UI dialog.
///
/// Leaving `rawExpectedPrincipal` empty (`""`) keeps the production default (`nil`, bearer code).
/// Any non-empty string — including whitespace-only input — is preserved as non-`nil` so
/// `AttachManager.createOwnerPairingCode` rejects whitespace-only input with `badRequest` rather
/// than silently downgrading to bearer.
public struct OwnerPairingCodeInput: Equatable, Sendable {
    public let sessionHint: String?
    public let expectedPrincipal: String?
    public let duration: TimeInterval

    public init(rawSession: String, rawExpectedPrincipal: String, duration: TimeInterval) {
        let trimmedSession = rawSession.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sessionHint = trimmedSession.isEmpty ? nil : trimmedSession
        self.expectedPrincipal = rawExpectedPrincipal.isEmpty ? nil : rawExpectedPrincipal
        self.duration = duration
    }
}
