import Foundation

/// A caller identity from `tailscale whois --json` (openabdev/openab-computer#257 step 2).
public struct WhoIsIdentity: Equatable, Sendable {
    /// The first DNS label of the node name.
    public let node: String
    /// `UserProfile.LoginName`, lowercased. Nil for tagged nodes that have no user.
    public let user: String?
    public let tags: [String]

    public init(node: String, user: String?, tags: [String]) {
        self.node = node
        self.user = user
        self.tags = tags
    }
}

/// Audit-mode WhoIs for direct requests. Nothing here blocks a request: `decide` only names the decision the
/// login allow list would give, and the caller logs it with `enforced=false`.
public enum DirectBindWhoIs {
    /// `Node.Name` gives the node, `UserProfile.LoginName` the user and `Node.Tags` the tags. Nil when `Node.Name`
    /// is missing.
    public static func parse(_ json: Data) -> WhoIsIdentity? {
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let node = root["Node"] as? [String: Any],
              let name = node["Name"] as? String else { return nil }
        let label = name.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .split(separator: ".", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard !label.isEmpty else { return nil }
        let tags = (node["Tags"] as? [String]) ?? []
        // A tagged node reports the shared `tagged-devices` profile, which is not a person, so only an untagged node has
        // a user.
        let login = ((root["UserProfile"] as? [String: Any])?["LoginName"] as? String)?
            .trimmingCharacters(in: .whitespaces).lowercased()
        let user = (tags.isEmpty && login?.isEmpty == false) ? login : nil
        return WhoIsIdentity(node: label, user: user, tags: tags)
    }

    /// The decision the allow list would give: `(decision, reason)`. The same table as the Rust daemon.
    public static func decide(_ id: WhoIsIdentity?, allowLogins: Set<String>) -> (decision: String, reason: String) {
        // An empty allow list means the policy does not check identity, so nothing would be denied.
        if allowLogins.isEmpty { return ("allow", "identity-not-required") }
        guard let id else { return ("deny", "no-whois") }
        guard let user = id.user else { return ("deny", "tagged-node-no-user") }
        return allowLogins.contains(user) ? ("allow", "matched") : ("deny", "login-not-in-allow-list")
    }
}

/// Runs `tailscale whois` for a peer address, caching successes for 60 seconds and failures for 5. The actor runs
/// one lookup at a time, so concurrent misses for an address wait and then read the cache.
public actor DirectBindWhoIsCache {
    public static let ttl: TimeInterval = 60
    public static let failureTTL: TimeInterval = 5
    public static let timeout: TimeInterval = 2

    private let cli: String?
    private let runner: FirstRunSetup.TailscaleCommandRunner
    private var cache: [String: (at: Date, identity: WhoIsIdentity)] = [:]
    private var failures: [String: Date] = [:]

    /// `cli` nil means no Tailscale CLI was found, so every lookup returns nil.
    public init(cli: String?, runner: @escaping FirstRunSetup.TailscaleCommandRunner) {
        self.cli = cli
        self.runner = runner
    }

    public func lookup(ip: String, now: Date = Date()) -> WhoIsIdentity? {
        if let hit = cache[ip], now.timeIntervalSince(hit.at) < Self.ttl { return hit.identity }
        if let failed = failures[ip], now.timeIntervalSince(failed) < Self.failureTTL { return nil }
        guard let cli,
              case .finished(let out, let status) = runner(cli, ["whois", "--json", ip], Self.timeout),
              status == 0,
              let identity = DirectBindWhoIs.parse(out) else {
            failures[ip] = now
            return nil
        }
        cache[ip] = (now, identity)
        failures[ip] = nil
        return identity
    }
}

/// The audit line and audit record for each direct request (openabdev/openab-computer#257 step 2). The line is what
/// the daemon logs; the record goes to the audit log. `served` is what `AuthPolicy` decides for the same request.
public final class DirectBindAudit: @unchecked Sendable {
    private let cache: DirectBindWhoIsCache
    private let allowLogins: Set<String>
    private let auth: AuthPolicy
    private let auditLog: AuditLog?

    public init(cache: DirectBindWhoIsCache, allowLogins: Set<String>, auth: AuthPolicy, auditLog: AuditLog?) {
        self.cache = cache
        self.allowLogins = Set(allowLogins.map { $0.lowercased() })
        self.auth = auth
        self.auditLog = auditLog
    }

    /// The log line for one request on the direct listener, or nil for the health check. Appends one record.
    public func record(peerIP: String, peerPort: UInt16, request: HTTPRequest, now: Date = Date()) async -> String? {
        guard request.path != "/healthz" else { return nil }
        let id = await cache.lookup(ip: peerIP, now: now)
        let served: String
        if case .allow = auth.decide(headers: request.headers, remoteIsLoopback: false) { served = "allow" } else { served = "deny" }
        let (would, reason) = DirectBindWhoIs.decide(id, allowLogins: allowLogins)
        let tags = (id?.tags ?? []).isEmpty ? "-" : (id?.tags ?? []).joined(separator: ",")
        let line = "direct-bind audit: peer=\(peerIP):\(peerPort) node=\(id?.node ?? "-") user=\(id?.user ?? "-") tags=\(tags) would=\(would) reason=\(reason) served=\(served) enforced=false"
        auditLog?.append(.object([
            "event": .string("direct_bind_whois"),
            "peer": .string("\(peerIP):\(peerPort)"),
            "node": id.map { .string($0.node) } ?? .null,
            "user": id?.user.map { .string($0) } ?? .null,
            "tags": .array((id?.tags ?? []).map { .string($0) }),
            "would": .string(would),
            "reason": .string(reason),
            "served": .string(served),
            "enforced": .bool(false),
            "ts_epoch_secs": .number(now.timeIntervalSince1970.rounded(.down)),
        ]))
        return line
    }
}
