import Foundation

/// Who may call. Evaluated per request from headers `tailscale serve` injects
/// (`Tailscale-User-Login`) plus an optional shared bearer token.
///
/// Both checks that are configured must pass. With neither configured the server
/// refuses to start — see `validate()` — because a loopback listener behind
/// `tailscale serve` is reachable by every node on the tailnet.
public struct AuthPolicy: Sendable, Equatable {
    /// Lowercased logins, e.g. `you@example.com`. Empty ⇒ identity not checked.
    public var allowedLogins: Set<String>
    /// Constant-time compared. nil ⇒ token not checked.
    public var bearerToken: String?
    /// Requests from loopback *without* Tailscale headers (local debugging) are
    /// allowed only if this is set. Off by default.
    public var allowLocalUnauthenticated: Bool

    public init(allowedLogins: Set<String> = [], bearerToken: String? = nil, allowLocalUnauthenticated: Bool = false) {
        self.allowedLogins = Set(allowedLogins.map { $0.lowercased() })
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
        if allowedLogins.isEmpty && bearerToken == nil && !allowLocalUnauthenticated {
            throw ValidationError(description:
                "refusing to start with no auth: set --allow-login and --token (or --token-file)")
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
    public func decide(headers: [String: String], remoteIsLoopback: Bool,
                       direct: Bool = false, peerNode: String? = nil) -> Decision {
        let login = headers["tailscale-user-login"]?.lowercased()
        let viaTailscale = login != nil || headers["x-forwarded-for"] != nil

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
            guard constantTimeEquals(presented, expected) else {
                return .deny(reason: "bad token")
            }
        }

        // Loopback has no trusted identity source of its own. A bearer alone never passes an allow list: with
        // --allow-login, a loopback request needs a login header (stamped by `tailscale serve`) or it is refused.
        // On the direct listener, a peer with no resolvable login returns 403 with the canonical WhoIs reason:
        // `no-whois` when WhoIs lookup failed, or `tagged-node-no-user` when WhoIs resolved a node without a user.
        if !allowedLogins.isEmpty {
            guard let login else {
                if direct {
                    let hasPeerNode = peerNode.map { !$0.isEmpty } ?? false
                    let reason = hasPeerNode ? DirectBindWhoIs.Reason.taggedNodeNoUser : DirectBindWhoIs.Reason.noWhoIs
                    return .forbidden(reason: reason)
                }
                if remoteIsLoopback && !viaTailscale && allowLocalUnauthenticated {
                    return .allow(principal: "local")
                }
                return .deny(reason: "no Tailscale identity on request")
            }
            guard allowedLogins.contains(login) else {
                let reason = direct ? DirectBindWhoIs.Reason.loginNotInAllowList : "login \(login) not allowed"
                return .forbidden(reason: reason)
            }
            return .allow(principal: login)
        }

        if let login { return .allow(principal: login) }
        if bearerToken != nil {
            if direct, let peerNode, !peerNode.isEmpty { return .allow(principal: peerNode) }
            return .allow(principal: "token")
        }
        if remoteIsLoopback && !viaTailscale && allowLocalUnauthenticated {
            return .allow(principal: "local")
        }
        return .deny(reason: "unauthenticated")
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}
