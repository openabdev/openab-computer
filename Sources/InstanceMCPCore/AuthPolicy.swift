import Foundation

/// Who may call. Evaluated per request from headers `tailscale serve` injects
/// (`Tailscale-User-Login`) plus an optional shared bearer token.
///
/// Both checks that are configured must pass. With neither configured the server
/// refuses to start — see `validate()` — because a loopback listener behind
/// `tailscale serve` is reachable by every node on the tailnet.
public struct AuthPolicy: Sendable, Equatable {
    /// Lowercased logins, e.g. `you@example.com`. Empty ⇒ login not checked (unless `allowedTags` is non-empty).
    public var allowedLogins: Set<String>
    /// Tag-based allow-list entries (unbound `tag:computer` or node-bound `tag:computer@node`).
    public var allowedTags: [TagAllowEntry]
    /// Constant-time compared. nil ⇒ token not checked.
    public var bearerToken: String?
    /// Requests from loopback *without* Tailscale headers (local debugging) are
    /// allowed only if this is set. Off by default.
    public var allowLocalUnauthenticated: Bool

    public init(allowedLogins: Set<String> = [], allowedTags: [TagAllowEntry] = [],
                bearerToken: String? = nil, allowLocalUnauthenticated: Bool = false) {
        self.allowedLogins = Set(allowedLogins.map { $0.lowercased() })
        self.allowedTags = allowedTags
        self.bearerToken = bearerToken
        self.allowLocalUnauthenticated = allowLocalUnauthenticated
    }

    public enum Decision: Equatable, Sendable {
        case allow(principal: String)
        /// The request has no valid identity or bearer: 401.
        case deny(reason: String)
        /// The bearer passed, and the login is not on the allow list. The direct listener answers 403; loopback answers
        /// 401, as it always has (`MCPHTTPEndpoint.handle`).
        case forbidden(reason: String)
    }

    public struct ValidationError: Error, CustomStringConvertible {
        public let description: String
    }

    /// The startup refusal for direct-bind without `--token`. The direct listener needs a bearer, and a WhoIs login
    /// alone never authorizes a request there. nil when the combination is fine.
    public func directBindRefusal(directBind: Bool) -> String? {
        guard directBind, bearerToken == nil else { return nil }
        return "--token (or --token-file) is required: the direct listener needs a bearer, and a tailnet login alone is not enough"
    }

    public func validate() throws {
        if allowedLogins.isEmpty && allowedTags.isEmpty && bearerToken == nil && !allowLocalUnauthenticated {
            throw ValidationError(description:
                "refusing to start with no auth: set --allow-login / --allow-tag and --token (or --token-file)")
        }
        for entry in allowedTags where !entry.isValid {
            throw ValidationError(description:
                "invalid --allow-tag entry '\(entry.tag)': expected tag:<name> or tag:<name>@<node>")
        }
        if bearerToken == "" {
            throw ValidationError(description: "--token is empty")
        }
    }

    /// `headers` keys are case-insensitive; caller passes them lowercased.
    /// `remoteIsLoopback` is true when the TCP peer is 127.0.0.1/::1 — always the case
    /// behind `tailscale serve`, so it alone proves nothing.
    /// On the direct (TLS) listener the caller replaces `tailscale-user-login` with the login from `tailscale whois`
    /// for the peer, and drops any login the client sent (openabdev/openab-computer#257). The same two checks then
    /// apply there: a valid bearer and an allowed login.
    ///
    /// Exception (`isPairingRedemption == true`): direct-bind pairing-code redemption (`POST /attach` with
    /// `pairing_code`) skips both bearer and `allowedLogins` checks and requires only `direct == true` plus
    /// a WhoIs-verified `peerNode`, because the one-time pairing code + local owner presence gate is the credential (#332, #336).
    public func decide(headers: [String: String], remoteIsLoopback: Bool,
                       direct: Bool = false, peerNode: String? = nil,
                       peerIdentity: WhoIsIdentity? = nil,
                       isPairingRedemption: Bool = false) -> Decision {
        let login = headers["tailscale-user-login"]?.lowercased()
        let viaTailscale = login != nil || headers["x-forwarded-for"] != nil
        let effectivePeerNode = (peerIdentity?.node.isEmpty == false ? peerIdentity?.node : nil) ?? peerNode

        if isPairingRedemption {
            // Pairing-code redemption is strictly direct-bind + WhoIs-verified peer only (#332, #336);
            // the one-time pairing code itself is the credential rather than a bearer token or login allowlist.
            guard direct, let effectivePeerNode, !effectivePeerNode.isEmpty else {
                return .forbidden(reason: "pairing code redemption requires a verified direct tailnet connection")
            }
            return .allow(principal: login ?? "tailnet-node:\(effectivePeerNode.lowercased())")
        }

        // Bearer check first: a wrong token is a deny even for an allowlisted login.
        if let expected = bearerToken {
            guard let auth = headers["authorization"] else {
                return .deny(reason: "missing Authorization header")
            }
            let prefix = "bearer "
            guard auth.lowercased().hasPrefix(prefix) else {
                return .deny(reason: "Authorization must be Bearer")
            }
            let presented = String(auth.dropFirst(prefix.count))
            guard Self.constantTimeEquals(presented, expected) else {
                return .deny(reason: "bad token")
            }
        }

        // Loopback has no trusted identity source of its own. A bearer alone never passes an allow list: with
        // --allow-login / --allow-tag, a loopback request needs a login header (stamped by `tailscale serve`) or it is refused.
        // On the direct listener, login and tag entries coexist: matching either allows the caller, with distinct deny reasons.
        if !allowedLogins.isEmpty || !allowedTags.isEmpty {
            if direct {
                let resolvedID: WhoIsIdentity? = peerIdentity ?? {
                    if let node = peerNode, !node.isEmpty {
                        return WhoIsIdentity(node: node, user: login, tags: [])
                    }
                    return nil
                }()
                let eval = DirectBindWhoIs.evaluate(resolvedID, allowLogins: allowedLogins, allowTags: allowedTags)
                if eval.decision == "allow" {
                    if eval.matchKind == "login", let user = resolvedID?.user {
                        return .allow(principal: user)
                    }
                    if let node = resolvedID?.node, !node.isEmpty {
                        return .allow(principal: "tailnet-node:\(node.lowercased())")
                    }
                }
                return .forbidden(reason: eval.reason)
            }
            guard let login else {
                if remoteIsLoopback && !viaTailscale && allowLocalUnauthenticated {
                    return .allow(principal: "local")
                }
                return .deny(reason: "no Tailscale identity on request")
            }
            guard allowedLogins.contains(login) else {
                return .forbidden(reason: "login \(login) not allowed")
            }
            return .allow(principal: login)
        }

        if let login { return .allow(principal: login) }
        if bearerToken != nil {
            if direct {
                if let effectivePeerNode, !effectivePeerNode.isEmpty {
                    return .allow(principal: "tailnet-node:\(effectivePeerNode.lowercased())")
                }
                return .forbidden(reason: DirectBindWhoIs.Reason.noWhoIs)
            }
            return .allow(principal: "token")
        }
        if remoteIsLoopback && !viaTailscale && allowLocalUnauthenticated {
            return .allow(principal: "local")
        }
        return .deny(reason: "unauthenticated")
    }


    /// Extracts a `Bearer <token>` value from lowercased HTTP headers, or nil if absent / non-Bearer.
    public static func extractBearerToken(from headers: [String: String]) -> String? {
        guard let auth = headers["authorization"] else { return nil }
        let prefix = "bearer "
        guard auth.lowercased().hasPrefix(prefix) else { return nil }
        return String(auth.dropFirst(prefix.count))
    }

    /// Evaluates the WhoIs / `--allow-login` identity portion of the policy after a short-lived
    /// session or capability token has already been verified, ensuring the request identity matches
    /// `verifiedPrincipal`.
    public func decideIdentityOnly(
        headers: [String: String],
        remoteIsLoopback: Bool,
        direct: Bool = false,
        peerNode: String? = nil,
        peerIdentity: WhoIsIdentity? = nil,
        verifiedPrincipal: String
    ) -> Decision {
        let expected = verifiedPrincipal.lowercased()
        let effectivePeerNode = (peerIdentity?.node.isEmpty == false ? peerIdentity?.node : nil) ?? peerNode
        if allowedLogins.isEmpty && allowedTags.isEmpty {
            if let login = headers["tailscale-user-login"]?.lowercased() {
                guard login == expected else {
                    return .forbidden(reason: "token principal mismatch")
                }
                return .allow(principal: verifiedPrincipal)
            }
            if direct {
                if let node = effectivePeerNode?.lowercased(), !node.isEmpty {
                    guard expected == node || expected == "tailnet-node:\(node)" else {
                        return .forbidden(reason: "token principal mismatch")
                    }
                    return .allow(principal: verifiedPrincipal)
                }
                return .forbidden(reason: DirectBindWhoIs.Reason.noWhoIs)
            }
            return .allow(principal: verifiedPrincipal)
        }
        var identityOnly = self
        identityOnly.bearerToken = nil
        let decision = identityOnly.decide(headers: headers, remoteIsLoopback: remoteIsLoopback,
                                           direct: direct, peerNode: peerNode, peerIdentity: peerIdentity)
        switch decision {
        case .allow(let principal):
            guard principal.lowercased() == expected else {
                return .forbidden(reason: "token principal mismatch")
            }
            return .allow(principal: principal)
        case .deny, .forbidden:
            return decision
        }
    }

    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}

/// Watches a `--token-file` via lightweight `stat` metadata so `oab-computer rotate-token` takes effect
/// on the next HTTP request without restarting the daemon or breaking shutdown signal contracts.
public final class TokenFileMonitor: @unchecked Sendable {
    private struct FileStamp: Equatable {
        let inode: UInt64
        let modified: Date
        let size: UInt64
    }

    public let path: String
    private let lock = NSLock()
    private var lastStamp: FileStamp?
    private var cachedToken: String?
    private var warnedStatFailure = false

    public init(path: String) {
        self.path = path
    }

    public func currentToken(fallback: String?, log: ((String) -> Void)? = nil) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            var shouldWarn = false
            let retained: String?
            lock.lock()
            if !warnedStatFailure {
                warnedStatFailure = true
                shouldWarn = true
            }
            retained = cachedToken ?? fallback
            lock.unlock()
            if shouldWarn {
                log?("auth: cannot stat token file \(path); keeping previous token")
            }
            return retained
        }

        let stamp = FileStamp(
            inode: (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            modified: (attrs[.modificationDate] as? Date) ?? .distantPast,
            size: (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        )

        lock.lock()
        warnedStatFailure = false
        if lastStamp == stamp, let cached = cachedToken {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            log?("auth: cannot read rotated token file \(path); keeping previous token")
            lock.lock()
            let retained = cachedToken ?? fallback
            lock.unlock()
            return retained
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            log?("auth: token file \(path) is empty; keeping previous token")
            lock.lock()
            let retained = cachedToken ?? fallback
            lock.unlock()
            return retained
        }

        lock.lock()
        let rotated = cachedToken != nil && cachedToken != trimmed
        lastStamp = stamp
        cachedToken = trimmed
        lock.unlock()
        if rotated {
            log?("auth: reloaded rotated token from \(path)")
        }
        return trimmed
    }
}

/// Shared live bearer-token provider used by the menu bar ("Copy Token") and HTTP endpoint so UI copy
/// stays synchronized with `rotate-token` without restarting the app.
public struct LiveTokenProvider: Sendable {
    public let monitor: TokenFileMonitor?
    public let fallback: String?

    public init(monitor: TokenFileMonitor?, fallback: String?) {
        self.monitor = monitor
        self.fallback = fallback
    }

    public func currentToken(log: ((String) -> Void)? = nil) -> String? {
        monitor?.currentToken(fallback: fallback, log: log) ?? fallback
    }

    public static func mask(_ token: String) -> String {
        guard token.count > 12 else { return String(repeating: "•", count: token.count) }
        return token.prefix(6) + "…" + token.suffix(4)
    }

    public func menuLabel(log: ((String) -> Void)? = nil) -> String? {
        guard let token = currentToken(log: log), !token.isEmpty else { return nil }
        return "Token: \(Self.mask(token))"
    }
}
