import Foundation

/// A caller identity from `tailscale whois --json` (openabdev/openab-computer#257 step 2).
public struct WhoIsIdentity: Equatable, Sendable {
    /// The first DNS label of the node name.
    public let node: String
    /// Stable node ID (`Node.StableID`), when Tailscale reports one.
    public let nodeID: String?
    /// `UserProfile.LoginName`, lowercased. Nil for tagged nodes that have no user.
    public let user: String?
    public let tags: [String]

    public init(node: String, nodeID: String? = nil, user: String?, tags: [String]) {
        self.node = node
        self.nodeID = nodeID
        self.user = user
        self.tags = tags
    }
}

/// A tag-based allow-list entry: unbound (`tag:computer`) or bound to a specific node ID or node name
/// (`tag:computer@nExampleNode123` or `tag:computer@workstation`).
public struct TagAllowEntry: Equatable, Hashable, Sendable {
    /// Lowercased Tailscale tag, always starting with `"tag:"`.
    public let tag: String
    /// Optional bound node identifier (node ID matched exactly after trim, or first DNS label matched case-insensitively).
    public let node: String?

    public init(tag: String, node: String? = nil) {
        self.tag = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let trimmedNode = node?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.node = (trimmedNode?.isEmpty == false) ? trimmedNode : nil
    }

    /// Parses `<tag>`, `<tag>@<node>`, `<tag>@id:<node-id>`, or `<tag>@name:<node-name>`.
    /// Prefixes `id:` and `name:` are matched in lowercase only (uppercase `ID:` / `NAME:` are treated
    /// as legacy unprefixed values). Name matching uses Swift Unicode `lowercased()`; Rust uses
    /// ASCII-only folding (`eq_ignore_ascii_case`), so outcomes agree for ASCII DNS labels.
    /// Rejects blank tags, missing `tag:` prefix or empty suffix, whitespace in either part,
    /// empty node after `@` / `id:` / `name:`, or multiple `@`.
    public static func parse(_ raw: String) -> TagAllowEntry? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let tag = String(parts[0]).lowercased()
        guard tag.hasPrefix("tag:"), tag.count > 4 else { return nil }
        if parts.count == 2 {
            let node = String(parts[1])
            guard !node.isEmpty else { return nil }
            let entry = TagAllowEntry(tag: tag, node: node)
            guard entry.isValid else { return nil }
            return entry
        }
        return TagAllowEntry(tag: tag, node: nil)
    }

    public var isValid: Bool {
        guard tag.hasPrefix("tag:"), tag.count > 4,
              tag.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !tag.contains("@") else {
            return false
        }
        if let node {
            guard !node.isEmpty,
                  node.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  !node.contains("@") else {
                return false
            }
            if node.hasPrefix("id:") { return node.count > 3 }
            if node.hasPrefix("name:") { return node.count > 5 }
        }
        return true
    }

    public func matchesNode(_ identity: WhoIsIdentity) -> Bool {
        guard let bound = node else { return true }
        if bound.hasPrefix("id:") {
            let target = String(bound.dropFirst(3))
            return !target.isEmpty && identity.nodeID == target
        }
        if bound.hasPrefix("name:") {
            let target = String(bound.dropFirst(5))
            return !target.isEmpty && identity.node.lowercased() == target.lowercased()
        }
        if let nodeID = identity.nodeID, nodeID == bound { return true }
        return identity.node.lowercased() == bound.lowercased()
    }
}

/// WhoIs for direct requests. The listener takes the identity from `tailscale whois` and checks it against the allow
/// list (`--allow-login` and/or `--allow-tag`). `decide` / `evaluate` names that decision for the audit line.
public enum DirectBindWhoIs {
    /// Canonical WhoIs / direct-bind refusal and allow reasons shared by `AuthPolicy`, daemon logs, and `DirectBindAudit`.
    public enum Reason {
        public static let noBinding = "no-binding"
        public static let noWhoIs = "no-whois"
        public static let taggedNodeNoUser = "tagged-node-no-user"
        public static let userMatched = "user-matched"
        public static let loginNotInAllowList = "login-not-in-allow-list"
        public static let tagMatched = "tag-matched"
        public static let tagNodeMatched = "tag-node-matched"
        public static let tagNotInAllowList = "tag-not-in-allow-list"
        public static let tagNodeMismatch = "tag-node-mismatch"
    }

    /// Detailed evaluation result carrying which kind of allow-list entry matched.
    public struct Evaluation: Equatable, Sendable {
        public let decision: String
        public let reason: String
        /// `"login"`, `"tag"`, `"tag+node"`, or nil when denied / identity not required.
        public let matchKind: String?
        /// Matched tag when `matchKind` is `"tag"` or `"tag+node"`.
        public let matchedTag: String?
        /// Configured bound node when `matchKind` is `"tag+node"`.
        public let matchedNode: String?

        public init(decision: String, reason: String, matchKind: String? = nil,
                    matchedTag: String? = nil, matchedNode: String? = nil) {
            self.decision = decision
            self.reason = reason
            self.matchKind = matchKind
            self.matchedTag = matchedTag
            self.matchedNode = matchedNode
        }
    }

    /// `Node.Name` gives the node, `Node.StableID` the stable node ID, `UserProfile.LoginName` the user and
    /// `Node.Tags` the tags (lowercased). Nil when `Node.Name` is missing.
    public static func parse(_ json: Data) -> WhoIsIdentity? {
        guard let root = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
              let node = root["Node"] as? [String: Any],
              let name = node["Name"] as? String else { return nil }
        let label = name.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .split(separator: ".", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard !label.isEmpty else { return nil }
        let rawNodeID = (node["StableID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nodeID = (rawNodeID?.isEmpty == false) ? rawNodeID : nil
        let rawTags = node["Tags"] as? [Any]
        let hasRawTags = rawTags.map { !$0.isEmpty } ?? false
        let tags = (rawTags ?? []).compactMap { ($0 as? String)?.lowercased() }
        // A tagged node reports the shared `tagged-devices` profile, which is not a person, so only an untagged node has
        // a user. A non-empty `Node.Tags` array (even with malformed elements) must never degrade to a user login.
        let login = ((root["UserProfile"] as? [String: Any])?["LoginName"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let user = (!hasRawTags && tags.isEmpty && login?.isEmpty == false) ? login : nil
        return WhoIsIdentity(node: label, nodeID: nodeID, user: user, tags: tags)
    }

    /// Detailed allow-list decision for login and tag (optionally node-bound) entries.
    /// Pure either-match: matching ANY login entry OR ANY tag entry (bound or unbound) allows the caller.
    /// When both a bound and an unbound entry match the same caller tag, the more specific `tag+node` match is reported.
    public static func evaluate(_ id: WhoIsIdentity?, allowLogins: Set<String>,
                                allowTags: [TagAllowEntry] = []) -> Evaluation {
        if allowLogins.isEmpty && allowTags.isEmpty {
            return Evaluation(decision: "allow", reason: Reason.noBinding)
        }
        guard let id else {
            return Evaluation(decision: "deny", reason: Reason.noWhoIs)
        }
        if let user = id.user, allowLogins.contains(user) {
            return Evaluation(decision: "allow", reason: Reason.userMatched, matchKind: "login")
        }
        if !id.tags.isEmpty && !allowTags.isEmpty {
            var sawBoundMismatch = false
            for rawTag in id.tags {
                let callerTag = rawTag.lowercased()
                let boundEntries = allowTags.filter { $0.tag == callerTag && $0.node != nil }
                if let hit = boundEntries.first(where: { $0.matchesNode(id) }) {
                    return Evaluation(decision: "allow", reason: Reason.tagNodeMatched,
                                      matchKind: "tag+node", matchedTag: hit.tag, matchedNode: hit.node)
                }
                if allowTags.contains(where: { $0.tag == callerTag && $0.node == nil }) {
                    return Evaluation(decision: "allow", reason: Reason.tagMatched,
                                      matchKind: "tag", matchedTag: callerTag)
                }
                if !boundEntries.isEmpty {
                    sawBoundMismatch = true
                }
            }
            if sawBoundMismatch {
                return Evaluation(decision: "deny", reason: Reason.tagNodeMismatch)
            }
            if id.user == nil {
                return Evaluation(decision: "deny", reason: Reason.tagNotInAllowList)
            }
        }
        guard id.user != nil else {
            return Evaluation(decision: "deny", reason: Reason.taggedNodeNoUser)
        }
        return Evaluation(decision: "deny", reason: Reason.loginNotInAllowList)
    }

    /// The decision the allow list would give: `(decision, reason)`. The same table as the Rust daemon.
    public static func decide(_ id: WhoIsIdentity?, allowLogins: Set<String>,
                              allowTags: [TagAllowEntry] = []) -> (decision: String, reason: String) {
        let eval = evaluate(id, allowLogins: allowLogins, allowTags: allowTags)
        return (eval.decision, eval.reason)
    }
}

/// Runs `tailscale whois` for a peer address, caching successes and failures for 5 seconds each. The blocking CLI
/// call runs on a global dispatch queue, not on the actor, so one slow lookup does not hold up lookups for other
/// addresses. Concurrent misses for one address share a single in-flight lookup.
///
/// Step 3 contract (openabdev/openab-computer#257): step 3 must fail closed on every non-success result (no identity,
/// a failed or timed-out CLI call, or no CLI). It must not reuse this positive cache without node-key-based
/// invalidation or a much shorter TTL. It must pass the verified identity into the shared `AuthPolicy` decision rather
/// than enforcing `DirectBindWhoIs.decide` directly. The positive TTL is 5 s, so a removed or retagged node loses its
/// login within 5 s on the direct listener. The one lookup per request also feeds the audit line, so audit uses the
/// same 5 s answer. Trade-off: about one `tailscale whois` call per active peer every 5 s.
public actor DirectBindWhoIsCache {
    public static let ttl: TimeInterval = 5
    public static let failureTTL: TimeInterval = 5
    public static let timeout: TimeInterval = 2

    private let cli: String?
    private let runner: FirstRunSetup.TailscaleCommandRunner
    /// The time source. Tests inject a clock; the daemon uses the system time.
    private let clock: @Sendable () -> Date
    private var cache: [String: (at: Date, identity: WhoIsIdentity)] = [:]
    private var failures: [String: Date] = [:]
    private var inFlight: [String: Task<WhoIsIdentity?, Never>] = [:]

    /// `cli` nil means no Tailscale CLI was found, so every lookup returns nil.
    public init(cli: String?, runner: @escaping FirstRunSetup.TailscaleCommandRunner,
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.cli = cli
        self.runner = runner
        self.clock = clock
    }

    /// Entries in both dictionaries, for tests.
    var entryCount: Int { cache.count + failures.count }

    /// The TTL is measured from the time the answer arrived, not from when the lookup started: a 2 s CLI call
    /// stores an entry that is 2 s younger than one stamped before the call.
    public func lookup(ip: String) async -> WhoIsIdentity? {
        let start = clock()
        if let hit = cache[ip], start.timeIntervalSince(hit.at) < Self.ttl { return hit.identity }
        if let failed = failures[ip], start.timeIntervalSince(failed) < Self.failureTTL { return nil }
        // A lookup already running for this address: wait for its result. Only the caller that started it stores
        // the result below.
        if let pending = inFlight[ip] { return await pending.value }
        let cli = self.cli, runner = self.runner
        let pending = Task { await Self.query(cli: cli, runner: runner, ip: ip) }
        inFlight[ip] = pending
        let identity = await pending.value
        inFlight[ip] = nil
        let stored = clock()
        if let identity {
            cache[ip] = (stored, identity)
            failures[ip] = nil
        } else {
            failures[ip] = stored
        }
        prune(now: stored)
        return identity
    }

    /// The blocking CLI call, run on a global dispatch queue so it never occupies a cooperative-pool thread.
    private static func query(cli: String?, runner: @escaping FirstRunSetup.TailscaleCommandRunner,
                              ip: String) async -> WhoIsIdentity? {
        guard let cli else { return nil }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard case .finished(let out, let status) = runner(cli, ["whois", "--json", ip], timeout),
                      status == 0 else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: DirectBindWhoIs.parse(out))
            }
        }
    }

    /// Drops entries past their TTL. Without this, every peer address ever seen stays in both dictionaries.
    private func prune(now: Date) {
        cache = cache.filter { now.timeIntervalSince($0.value.at) < Self.ttl }
        failures = failures.filter { now.timeIntervalSince($0.value) < Self.failureTTL }
    }
}

/// The result of `DirectBindAuditQueue.acquire`.
enum AcquireResult: Equatable {
    case acquired
    case refused(total: Int)
}

/// Bounds the audit lookups running at once. When the bound is reached the audit line and record for that request are
/// dropped and counted, and the request is still served. Only audit lookups are bounded here; the auth lookup in
/// `DirectBindWhoIsCache` is not.
final class DirectBindAuditQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var active = 0
    private var droppedCount = 0

    init(limit: Int) { self.limit = limit }

    /// Lines dropped because the queue was full.
    var dropped: Int { lock.lock(); defer { lock.unlock() }; return droppedCount }

    /// Takes a slot, or refuses and counts the refusal. A refusal carries the running total, from the same locked
    /// update that counted it, so concurrent refusals each get a distinct total. A taken slot must be released.
    func acquire() -> AcquireResult {
        lock.lock(); defer { lock.unlock() }
        guard active < limit else {
            droppedCount += 1
            return .refused(total: droppedCount)
        }
        active += 1
        return .acquired
    }

    func release() {
        lock.lock(); defer { lock.unlock() }
        active -= 1
    }
}

/// The audit line and audit record for each direct request (openabdev/openab-computer#257 step 2). The line is what
/// the daemon logs; the record goes to the audit log. `auth` is the auth policy result for the same request.
public final class DirectBindAudit: @unchecked Sendable {
    private let allowLogins: Set<String>
    private let allowTags: [TagAllowEntry]
    private let auditLog: AuditLog?
    private let log: @Sendable (String) -> Void

    public init(allowLogins: Set<String>, allowTags: [TagAllowEntry] = [], auditLog: AuditLog?,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.allowLogins = Set(allowLogins.map { $0.lowercased() })
        self.allowTags = allowTags
        self.auditLog = auditLog
        self.log = log
    }

    /// The log line for one request on the direct listener, and one audit record. `identity` is the WhoIs result the
    /// listener already looked up for this request (the same value that fed the auth check), so no second lookup runs.
    /// `auth` is the auth policy result:
    /// `allow` or `deny` (including on an unknown path), or `not-found` for an MCP session this daemon does not hold
    /// (the request passed the policy). It is not the status the route returns. The listener passes the same value
    /// that the endpoint gave. On an unauthenticated unknown path the Swift direct listener returns 404 while Rust
    /// returns 401; both audit it as `deny`.
    public func record(peerIP: String, peerPort: UInt16, request: HTTPRequest, auth: String,
                       identity id: WhoIsIdentity?, now: Date = Date()) -> String? {
        guard request.path != "/healthz" else { return nil }
        let eval = DirectBindWhoIs.evaluate(id, allowLogins: allowLogins, allowTags: allowTags)
        let enforced = !allowLogins.isEmpty || !allowTags.isEmpty
        let tags = (id?.tags ?? []).isEmpty ? "-" : (id?.tags ?? []).joined(separator: ",")
        let matchKindPart = eval.matchKind.map { " match_kind=\($0)" } ?? ""
        let matchedTagPart = eval.matchedTag.map { " matched_tag=\($0)" } ?? ""
        let matchedNodePart = eval.matchedNode.map { " matched_node=\($0)" } ?? ""
        let line = "direct-bind audit: peer=\(peerIP):\(peerPort) node=\(id?.node ?? "-") user=\(id?.user ?? "-") tags=\(tags) path=\(request.path) would=\(eval.decision) reason=\(eval.reason)\(matchKindPart)\(matchedTagPart)\(matchedNodePart) auth=\(auth) enforced=\(enforced ? "true" : "false")"
        auditLog?.append(.object([
            "event": .string("direct_bind_whois"),
            "peer": .string("\(peerIP):\(peerPort)"),
            "node": id.map { .string($0.node) } ?? .null,
            "node_id": id?.nodeID.map { .string($0) } ?? .null,
            "user": id?.user.map { .string($0) } ?? .null,
            "tags": .array((id?.tags ?? []).map { .string($0) }),
            "path": .string(request.path),
            "would": .string(eval.decision),
            "reason": .string(eval.reason),
            "match_kind": eval.matchKind.map { .string($0) } ?? .null,
            "matched_tag": eval.matchedTag.map { .string($0) } ?? .null,
            "matched_node": eval.matchedNode.map { .string($0) } ?? .null,
            "auth": .string(auth),
            "enforced": .bool(enforced),
            "ts_epoch_secs": .number(now.timeIntervalSince1970.rounded(.down)),
        ]))
        return line
    }

    /// Called when the audit queue is full and a record is dropped. Logs and writes a drop record at 1, 2, 4, 8, ...
    /// The record holds the running total, so after a restart a record with `dropped >= N` means the queue was full
    /// at least N times. It is a lower bound, not an exact count.
    public func recordDrop(dropped: Int, now: Date = Date()) {
        guard dropped > 0, dropped & (dropped - 1) == 0 else { return }
        log("direct-bind audit: line dropped, audit queue full (\(dropped) dropped so far)")
        auditLog?.append(.object([
            "event": .string("direct_bind_audit_dropped"),
            "dropped": .number(Double(dropped)),
            "ts_epoch_secs": .number(now.timeIntervalSince1970.rounded(.down)),
        ]))
    }
}
