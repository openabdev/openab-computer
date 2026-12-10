import Foundation

/// The operator's ceiling on one lease (`ttl_secs`). 24 h unless the operator raises it with
/// `--max-lease` (1 h to 365 d). The Linux daemon has the same grammar (`lease_cap::parse`);
/// `scripts/install-prebuilt.sh` checks the `max-lease` file. All three are tested against
/// `conformance/lease_cap_vectors.json`.
public enum LeaseCap {
    public static let defaultSecs = 24 * 3600
    public static let minSecs = 3600
    public static let maxSecs = 365 * 24 * 3600
    /// The longest lease an `owner` grant (shell-equivalent) may request, whatever `--max-lease` allows.
    public static let ownerMaxSecs = 30 * 24 * 3600

    /// The longest lease `profile` may request on a daemon whose `--max-lease` is `daemon`. A shell-equivalent
    /// profile (`owner`) is capped at `ownerMaxSecs`; the others get the daemon ceiling.
    public static func ceiling(for profile: ToolProfile, daemon: TimeInterval) -> TimeInterval {
        profile.isShellEquivalent ? min(daemon, TimeInterval(ownerMaxSecs)) : daemon
    }

    /// Whole seconds for `<digits><s|m|h|d>` inside 1 h ... 365 d, else nil. Never clamps. Only ASCII
    /// digits and a lowercase unit; no sign, space, fraction or bare number.
    public static func parse(_ text: String) -> Int? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 2, bytes.count <= 10, let unit = bytes.last else { return nil }
        let digits = bytes.dropLast()
        guard digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        let per: Int
        switch unit {
        case UInt8(ascii: "s"): per = 1
        case UInt8(ascii: "m"): per = 60
        case UInt8(ascii: "h"): per = 3600
        case UInt8(ascii: "d"): per = 86400
        default: return nil
        }
        guard let n = Int(String(decoding: digits, as: UTF8.self)) else { return nil }
        let secs = n * per
        return (minSecs...maxSecs).contains(secs) ? secs : nil
    }
}

/// The only startup option this layer owns. Other flags are still read in `main.swift`.
public struct ServeOptions: Equatable, Sendable {
    /// nil ⇒ the 24 h default.
    public var maxLeaseSecs: Int?

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case invalidMaxLease(String)
        public var description: String {
            switch self {
            case .invalidMaxLease(let v): return "--max-lease \(v): must be 1h..365d"
            }
        }
    }

    /// `maxLease` is the raw `--max-lease` value (nil when the flag was not given).
    public static func parse(maxLease: String?) -> Result<ServeOptions, ParseError> {
        guard let maxLease else { return .success(ServeOptions(maxLeaseSecs: nil)) }
        guard let secs = LeaseCap.parse(maxLease) else { return .failure(.invalidMaxLease(maxLease)) }
        return .success(ServeOptions(maxLeaseSecs: secs))
    }
}

/// Builds the manager the daemon serves with, so a test can check the configured cap
/// reaches `GET /attach` and `POST /attach`.
public func makeAttachManager(options: ServeOptions, server: MCPServer,
                              ownerGate: OwnerPresenceGate = DenyingOwnerGate(),
                              notifier: GrantNotifier = NullGrantNotifier(),
                              store: GrantStore?, audit: AuditLog?,
                              log: @escaping @Sendable (String) -> Void) -> AttachManager {
    AttachManager(server: server, ownerGate: ownerGate, notifier: notifier,
                  store: store, audit: audit,
                  maxLease: TimeInterval(options.maxLeaseSecs ?? LeaseCap.defaultSecs), log: log)
}
