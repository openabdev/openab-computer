import Foundation

/// Normalized operator inputs from the standalone owner-grant UI dialog or CLI.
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

/// Argument parser and runner for `oab-computer create-owner-pairing-code`.
public enum OwnerPairingCodeCLI {
    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case missingValue(String)
        case invalidTTL(String)
        case unknownFlag(String)

        public var description: String {
            switch self {
            case .missingValue(let flag): return "missing value for \(flag)"
            case .invalidTTL(let raw): return "invalid --ttl value: \(raw)"
            case .unknownFlag(let flag): return "unknown argument \(flag)"
            }
        }
    }

    public struct Parsed: Equatable, Sendable {
        public let sessionHint: String?
        public let ttl: TimeInterval
        public let expectedPrincipal: String?
        public let showHelp: Bool
    }

    public static let usage = """
    USAGE: oab-computer create-owner-pairing-code [--session <name>] [--ttl <secs>] [--expected-principal <principal>]

    Issues a one-time, memory-only owner pairing code after passing local owner presence
    (Touch ID or account password). By default (--expected-principal omitted), a bearer
    pairing code is issued. Passing --expected-principal binds redemption to that exact
    WhoIs-verified tailnet principal; empty or whitespace-only values are rejected.
    """

    public static func parse(_ args: [String]) throws -> Parsed {
        var rest = args
        var sessionHint: String? = nil
        var ttl: TimeInterval = AttachManager.defaultTTL
        var expectedPrincipal: String? = nil
        var showHelp = false

        while !rest.isEmpty {
            let flag = rest.removeFirst()
            switch flag {
            case "--session":
                guard !rest.isEmpty else { throw ParseError.missingValue("--session") }
                let trimmed = rest.removeFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                sessionHint = trimmed.isEmpty ? nil : trimmed
            case "--ttl":
                guard !rest.isEmpty else { throw ParseError.missingValue("--ttl") }
                let raw = rest.removeFirst()
                guard let seconds = TimeInterval(raw), seconds > 0 else {
                    throw ParseError.invalidTTL(raw)
                }
                ttl = seconds
            case "--expected-principal":
                guard !rest.isEmpty else { throw ParseError.missingValue("--expected-principal") }
                // Preserve non-nil even if empty/whitespace so AttachManager rejects it with badRequest.
                expectedPrincipal = rest.removeFirst()
            case "-h", "--help":
                showHelp = true
            default:
                throw ParseError.unknownFlag(flag)
            }
        }

        return Parsed(
            sessionHint: sessionHint,
            ttl: ttl,
            expectedPrincipal: expectedPrincipal,
            showHelp: showHelp
        )
    }

    public static func run(_ parsed: Parsed, attach: AttachManager) async throws -> AttachManager.PairingCode {
        try await attach.createOwnerPairingCode(
            ttl: parsed.ttl,
            sessionHint: parsed.sessionHint,
            expectedPrincipal: parsed.expectedPrincipal
        )
    }
}
