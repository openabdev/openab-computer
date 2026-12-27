import Foundation
import Network

/// Streamable HTTP transport (MCP 2025-03-26+), request/response mode only:
/// every POST gets a plain `application/json` reply, never an SSE stream. Clients
/// must advertise `text/event-stream` in Accept per spec but we don't open one —
/// this daemon has no server-initiated messages. GET (client-opened stream) → 405.
///
/// Sessions: `Mcp-Session-Id` is issued on `initialize` and required afterwards.
/// State per session is nil today; the id exists so clients behave and so we can
/// attach per-session state (e.g. exec jobs) later.
public actor MCPHTTPEndpoint {
    public let path: String
    private let server: MCPServer
    private let auth: AuthPolicy
    private let tokenFile: TokenFileMonitor?
    public let sessionStore: SessionTokenStore
    private var lastBootstrapToken: String?
    private var sessions: Set<String> = []
    private let log: @Sendable (String) -> Void
    /// Reverse-attach grants (`/attach`). nil ⇒ the routes answer 404.
    private let attach: AttachManager?
    /// The `connect-room` action (`/connect-room`, #330). nil ⇒ the routes answer 404.
    private let connectRoom: ConnectRoomManager?

    public init(path: String = "/mcp", server: MCPServer, auth: AuthPolicy, attach: AttachManager? = nil,
                connectRoom: ConnectRoomManager? = nil,
                tokenFile: String? = nil, tokenMonitor: TokenFileMonitor? = nil,
                sessionStore: SessionTokenStore = SessionTokenStore.fromEnvironment(),
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.path = path; self.server = server; self.auth = auth; self.attach = attach; self.connectRoom = connectRoom
        self.tokenFile = tokenMonitor ?? tokenFile.map { TokenFileMonitor(path: $0) }
        self.sessionStore = sessionStore
        self.lastBootstrapToken = auth.bearerToken
        self.log = log
        attach?.setOnGrantRevoked { [sessionStore] id in
            sessionStore.revokeGrant(id)
        }
    }

    private func currentAuth() -> AuthPolicy {
        guard let tokenFile else { return auth }
        var updated = auth
        let current = tokenFile.currentToken(fallback: auth.bearerToken, log: log)
        updated.bearerToken = current
        if let current {
            if let prev = lastBootstrapToken, prev != current {
                let gen = sessionStore.bumpGeneration()
                log("auth: bootstrap token rotated; bumped session generation to \(gen)")
            }
            lastBootstrapToken = current
        }
        return updated
    }

    /// `auditLabel` is called once with the audit label for the request: `allow` or `deny` from the policy (including
    /// on an unknown path when `auditLabel` is provided), or `not-found` for an MCP session this endpoint does not
    /// hold. It is not the status the route returns. Health checks are not reported.
    ///
    /// Unknown paths are matched before the auth gate so the loopback (`tailscale serve`) listener's behaviour does
    /// not change: an unknown path returns 404 regardless of auth, and loopback passes no `auditLabel` callback. On an
    /// unauthenticated unknown path the Swift direct listener therefore returns 404 (audited as `deny`), whereas the
    /// Rust build runs auth first and returns 401 (also audited as `deny`). Aligning that response is deferred to
    /// step 3 in #257.
    /// `direct` is true on the direct TLS listener. There a login outside the allow list gets 403; loopback keeps 401.
    public func handle(_ req: HTTPRequest, remoteIsLoopback: Bool, direct: Bool = false,
                       peerNode: String? = nil,
                       peerIdentity: WhoIsIdentity? = nil,
                       auditLabel: (@Sendable (String) -> Void)? = nil) async -> HTTPResponse {
        if req.path == "/healthz" { return .text(200, "ok\n") }
        let isAuthToken = req.path == "/auth/token"
        let isAttach = attach != nil && (req.path == "/attach" || req.path.hasPrefix("/attach/"))
        let effectiveAuth = currentAuth()
        let isConnectRoom = connectRoom != nil && (req.path == "/connect-room" || req.path.hasPrefix("/connect-room/"))
        guard req.path == path || isAuthToken || isAttach || isConnectRoom else {
            if let auditLabel {
                switch effectiveAuth.decide(headers: req.headers, remoteIsLoopback: remoteIsLoopback,
                                            direct: direct, peerNode: peerNode, peerIdentity: peerIdentity) {
                case .allow: auditLabel("allow")
                case .deny, .forbidden: auditLabel("deny")
                }
            }
            return .text(404, "not found\n")
        }

        if isAuthToken {
            return authTokenRoute(req, effectiveAuth: effectiveAuth, remoteIsLoopback: remoteIsLoopback,
                                  direct: direct, peerNode: peerNode, peerIdentity: peerIdentity, auditLabel: auditLabel)
        }

        let pairingRequest: (attach: AttachManager, code: String, body: JSONValue)?
        if isAttach, req.method == "POST", req.path == "/attach",
           let attach,
           req.header("content-type")?.lowercased().hasPrefix("application/json") == true,
           let body = try? JSONCoding.decoder.decode(JSONValue.self, from: req.body),
           let pairingCode = body["pairing_code"]?.stringValue, !pairingCode.isEmpty {
            pairingRequest = (attach, pairingCode, body)
        } else {
            pairingRequest = nil
        }

        let dataDecision: AuthPolicy.Decision
        let verifiedScope: TokenScope?
        var authGeneration: UInt64?
        if let expectedBootstrap = effectiveAuth.bearerToken, pairingRequest == nil {
            let presented = AuthPolicy.extractBearerToken(from: req.headers)
            guard let presented,
                  let verified = sessionStore.verify(presented) else {
                auditLabel?("deny")
                let presentedBootstrap = presented.map { AuthPolicy.constantTimeEquals($0, expectedBootstrap) } ?? false
                let why = presentedBootstrap
                    ? "bootstrap credential rejected on data plane; mint a session token via POST /auth/token"
                    : "missing, expired, or invalid session token"
                log("deny \(req.method) \(req.path) from \(req.headers["x-forwarded-for"] ?? "local"): \(why)")
                return .text(401, "unauthorized\n")
            }
            verifiedScope = verified.scope
            authGeneration = verified.generation
            dataDecision = effectiveAuth.decideIdentityOnly(
                headers: req.headers, remoteIsLoopback: remoteIsLoopback,
                direct: direct, peerNode: peerNode, peerIdentity: peerIdentity, verifiedPrincipal: verified.principal)
        } else {
            verifiedScope = nil
            dataDecision = effectiveAuth.decide(headers: req.headers, remoteIsLoopback: remoteIsLoopback,
                                                direct: direct, peerNode: peerNode, peerIdentity: peerIdentity,
                                                isPairingRedemption: pairingRequest != nil)
        }

        switch dataDecision {
        case .deny(let why):
            auditLabel?("deny")
            log("deny \(req.method) \(req.path) from \(req.headers["x-forwarded-for"] ?? "local"): \(why)")
            return .text(401, "unauthorized\n")
        case .forbidden(let why):
            auditLabel?("deny")
            log("deny \(req.method) \(req.path) from \(req.headers["x-forwarded-for"] ?? "local"): \(why)")
            if pairingRequest != nil {
                return .json(403, JSONValue.object(["error": .string(why)]))
            }
            return direct ? .text(403, "forbidden\n") : .text(401, "unauthorized\n")
        case .allow(let who):
            let capabilityScope: AttachCapabilityScope?
            if case .attachCapability(let capScope) = verifiedScope {
                guard capScope.allowsRoute(method: req.method, path: req.path) else {
                    auditLabel?("deny")
                    log("deny \(req.method) \(req.path) for capability grant \(capScope.grantId): out of scope")
                    return .json(403, JSONValue.object(["error": "capability token scope denied"]))
                }
                capabilityScope = capScope
            } else {
                capabilityScope = nil
            }
            if let pairing = pairingRequest {
                let resp = await redeemPairingRoute(attach: pairing.attach, code: pairing.code,
                                                    body: pairing.body, principal: who,
                                                    expectedGeneration: sessionStore.currentGeneration())
                auditLabel?(resp.status == 202 ? "allow" : "deny")
                return resp
            }
            if isAttach {
                auditLabel?("allow")
                return await attachRoute(req, principal: who, expectedGeneration: authGeneration)
            }
            if isConnectRoom, let connectRoom {
                auditLabel?("allow")
                return await connectRoomRoute(req, manager: connectRoom, principal: who)
            }
            if req.method == "POST" {
                let (resp, label) = await post(req, principal: who, capabilityScope: capabilityScope)
                auditLabel?(label)
                return resp
            }
            auditLabel?("allow")
            switch req.method {
            case "DELETE":
                if let sid = req.header("mcp-session-id"), sessions.remove(sid) != nil {
                    await server.browser?.releaseOwner(sid)
                }
                return .init(status: 204)
            case "GET":
                return .text(405, "server-initiated streams not supported\n")
            default:
                return .text(405, "method not allowed\n")
            }
        }
    }

    /// Handles a POST to `/mcp`. The label is `not-found` for an unknown session and `allow` for every other
    /// response, because the request passed auth in each case.
    private func post(_ req: HTTPRequest, principal: String, capabilityScope: AttachCapabilityScope? = nil) async -> (HTTPResponse, String) {
        guard req.header("content-type")?.lowercased().hasPrefix("application/json") == true else {
            return (.text(415, "Content-Type must be application/json\n"), "allow")
        }
        let parsed = MCPServer.parse(req.body)
        let rpc: JSONRPCRequest
        switch parsed {
        case .failure(let e): return (.json(400, JSONRPCResponse(id: .null, error: e)), "allow")
        case .success(let r): rpc = r
        }

        // Session handling. Stamp admission BEFORE the session lookup and before any await, so a
        // DELETE /mcp that lands afterwards fences this request (stale POST cannot re-acquire).
        let admission = server.browser?.fence.stamp()
        let sid = req.header("mcp-session-id")
        var extraHeaders: [(String, String)] = []
        if rpc.method == "initialize" {
            let newID = UUID().uuidString.lowercased()
            sessions.insert(newID)
            extraHeaders.append(("Mcp-Session-Id", newID))
            log("session \(newID) opened by \(principal) (\(rpc.params?["clientInfo"]?["name"]?.stringValue ?? "?"))")
        } else if let sid {
            guard sessions.contains(sid) else {
                // Spec: unknown session ⇒ 404 so the client re-initializes.
                return (.text(404, "unknown session\n"), "not-found")
            }
        } else {
            // Be lenient: stateless clients (curl probes) still work; the daemon has no per-session state yet.
        }

        let targetServer = capabilityScope.map { server.scoped(to: $0.profile) } ?? server
        let browserKey = sid ?? capabilityScope.map { "http:\(principal):grant:\($0.grantId)" } ?? "http:\(principal)"
        guard let response = await targetServer.withBrowserConnection(
            key: browserKey,
            override: req.header("oab-browser-backend").flatMap { BrowserPreference(rawValue: $0) },
            admission: admission).handle(rpc) else {
            return (.init(status: 202, headers: extraHeaders), "allow")   // notification
        }
        if rpc.method == "tools/call" {
            let name = rpc.params?["name"]?.stringValue ?? "?"
            log("\(principal) tools/call \(name)\(response.error != nil ? " -> rpc error" : "")")
        }
        var resp = HTTPResponse.json(200, response)
        resp.headers.append(contentsOf: extraHeaders)
        return (resp, "allow")
    }
}

// MARK: - /attach (reverse attach grants)

extension MCPHTTPEndpoint {
    /// `POST /attach` create · `GET /attach` list · `DELETE /attach/{id}` revoke.
    /// Same `AuthPolicy` as `/mcp`: the human's credential, never the sandbox's.
    private func attachRoute(_ req: HTTPRequest, principal: String, expectedGeneration: UInt64? = nil) async -> HTTPResponse {
        guard let attach else { return .text(404, "not found\n") }
        await attach.sweep()
        let sub = req.path.dropFirst("/attach".count)
        // Only `/attach` and `/attach/{id}` exist. Anything deeper (`/attach/{id}/authorize` was removed) is 404.
        if sub.dropFirst().contains("/") { return .text(404, "not found\n") }
        switch (req.method, sub.isEmpty) {
        case ("GET", true):
            let grants = await attach.liveGrants()
            return .json(200, JSONValue.object(["computer_id": .string(attach.computerId),
                                                "grants": .array(grants.map(\.json)),
                                                "max_lease_secs": .number(attach.maxLease),
                                                "owner_max_lease_secs": .number(LeaseCap.ceiling(for: .owner, daemon: attach.maxLease))]))
        case ("POST", true):
            guard req.header("content-type")?.lowercased().hasPrefix("application/json") == true,
                  let body = try? JSONCoding.decoder.decode(JSONValue.self, from: req.body) else {
                return .json(400, JSONValue.object(["error": "body must be a JSON object"]))
            }
            guard let runtimeStr = body["runtime"]?.stringValue else {
                return .json(400, JSONValue.object(["error": "runtime (ws:// or wss:// URL) is required"]))
            }
            guard let session = body["session"]?.stringValue else {
                return .json(400, JSONValue.object(["error": "session is required"]))
            }
            // No profile (or a non-string one) ⇒ the fail-closed default. A retired
            // `desktop` resolves to `observe` with a warning; anything else unknown is
            // refused (#59).
            let profileStr = body["profile"]?.stringValue ?? ToolProfile.defaultProfile.rawValue
            guard let resolved = ToolProfile.resolve(requested: profileStr) else {
                return .json(400, JSONValue.object(["error": .string(ToolProfile.rejectionMessage)]))
            }
            let ttl = TimeInterval(body["ttl_secs"]?.intValue ?? Int(AttachManager.defaultTTL))
            if body["computer_id"] != nil && body["computer_id"]?.stringValue == nil {
                return .json(400, JSONValue.object(["error": "computer_id must be a string"]))
            }
            if body["legacy_slot"] != nil && body["legacy_slot"]?.boolValue == nil {
                return .json(400, JSONValue.object(["error": "legacy_slot must be a boolean"]))
            }
            let request = AttachManager.Request(runtime: runtimeStr, session: session, profile: resolved.profile, ttl: ttl,
                                                secret: body["secret"]?.stringValue,
                                                adminCredential: body["admin_credential"]?.stringValue,
                                                requestedProfile: resolved.requested,
                                                computerId: body["computer_id"]?.stringValue,
                                                legacySlot: body["legacy_slot"]?.boolValue ?? false)
            do {
                let (grant, capability) = try await attach.createWithCapability(request, principal: principal) { [sessionStore] scope, ttl in
                    try sessionStore.mintAttachCapability(
                        scope: scope,
                        principal: principal,
                        ttl: ttl,
                        expectedGeneration: expectedGeneration
                    )
                }
                return .json(202, Self.grantCreationJSON(grant: grant, capability: capability))
            } catch let e as SessionTokenStore.MintError {
                return Self.capabilityMintFailure(e)
            } catch let f as AttachManager.Failure {
                return Self.attachFailure(f)
            } catch {
                return .json(500, JSONValue.object(["error": .string("\(error)")]))
            }
        case ("DELETE", false):
            let id = String(sub.dropFirst())   // strip "/"
            guard await attach.revokeIfPresent(id) else { return .json(404, JSONValue.object(["error": "no such grant"])) }
            return .init(status: 204)
        case ("GET", false):
            let id = String(sub.dropFirst())
            guard let g = await attach.get(id) else { return .json(404, JSONValue.object(["error": "no such grant"])) }
            return .json(200, g.json)
        default:
            return .text(405, "method not allowed\n")
        }
    }
}

// MARK: - Network.framework listener

extension MCPHTTPEndpoint {
    private func redeemPairingRoute(attach: AttachManager, code: String, body: JSONValue, principal: String,
                                    expectedGeneration: UInt64? = nil) async -> HTTPResponse {
        guard let runtimeStr = body["runtime"]?.stringValue else {
            return .json(400, JSONValue.object(["error": "runtime (ws:// or wss:// URL) is required"]))
        }
        guard let session = body["session"]?.stringValue else {
            return .json(400, JSONValue.object(["error": "session is required"]))
        }
        let ttl = TimeInterval(body["ttl_secs"]?.intValue ?? Int(AttachManager.ownerGrantMaxSeconds))
        if body["computer_id"] != nil && body["computer_id"]?.stringValue == nil {
            return .json(400, JSONValue.object(["error": "computer_id must be a string"]))
        }
        if body["legacy_slot"] != nil && body["legacy_slot"]?.boolValue == nil {
            return .json(400, JSONValue.object(["error": "legacy_slot must be a boolean"]))
        }
        let request = AttachManager.Request(runtime: runtimeStr, session: session, profile: .owner, ttl: ttl,
                                            secret: body["secret"]?.stringValue,
                                            adminCredential: body["admin_credential"]?.stringValue,
                                            requestedProfile: ToolProfile.owner.rawValue,
                                            computerId: body["computer_id"]?.stringValue,
                                            legacySlot: body["legacy_slot"]?.boolValue ?? false)
        do {
            let (grant, capability) = try await attach.redeemOwnerPairingCodeWithCapability(code, request: request, principal: principal) { [sessionStore] scope, ttl in
                try sessionStore.mintAttachCapability(
                    scope: scope,
                    principal: principal,
                    ttl: ttl,
                    expectedGeneration: expectedGeneration
                )
            }
            return .json(202, Self.grantCreationJSON(grant: grant, capability: capability))
        } catch let e as SessionTokenStore.MintError {
            return Self.capabilityMintFailure(e)
        } catch let f as AttachManager.Failure {
            return Self.attachFailure(f)
        } catch {
            return .json(500, JSONValue.object(["error": .string("\(error)")]))
        }
    }

    private static func grantCreationJSON(grant: AttachManager.Grant, capability: SessionTokenStore.MintedToken) -> JSONValue {
        guard case .object(var obj) = grant.json else { return grant.json }
        obj["capability_token"] = .string(capability.token)
        obj["capability_expires_in_secs"] = .number(Double(capability.expiresInSecs))
        obj["capability_expires_at"] = .string(ISO8601DateFormatter().string(from: capability.expiresAt))
        if case .attachCapability(let scope) = capability.scope {
            obj["capability_scope"] = scope.json
        }
        return .object(obj)
    }

    private static func capabilityMintFailure(_ error: SessionTokenStore.MintError) -> HTTPResponse {
        switch error {
        case .generationMismatch:
            return .json(401, JSONValue.object(["error": .string(error.description)]))
        case .invalidTTL, .expiredCapability:
            return .json(400, JSONValue.object(["error": .string(error.description)]))
        }
    }

    /// HTTP status and body for an `AttachManager` failure. Never carries runtime bytes.
    static func attachFailure(_ f: AttachManager.Failure) -> HTTPResponse {
        switch f {
        case .badRequest:
            return .json(400, JSONValue.object(["error": .string(f.description)]))
        case .ttlTooLong(let max, let profile):
            return .json(400, JSONValue.object(["error": .string(f.description),
                                                "max_ttl_secs": .number(Double(max)),
                                                "max_ttl_profile": .string(profile.rawValue)]))
        case .runtimeTTLCap(let max):
            return .json(400, JSONValue.object(["error": .string(f.description),
                                                "max_ttl_secs": .number(Double(max)),
                                                "max_ttl_profile": .string("runtime")]))
        case .notAuthorized, .ownerLocalOnly, .pairingCodeInvalid, .pairingRedeemerMismatch:
            return .json(403, JSONValue.object(["error": .string(f.description)]))
        case .mintFailed, .mintTransportFailed, .mintResponseInvalid:
            return .json(502, JSONValue.object(["error": .string(f.description)]))
        case .notFound:
            return .json(404, JSONValue.object(["error": .string(f.description)]))
        case .revokedDuringCreate:
            return .json(409, JSONValue.object(["error": .string(f.description)]))
        }
    }
}

/// Network listener driving an `MCPHTTPEndpoint`. One `NWConnection` per client; keep-alive honoured;
/// requests on a connection are processed serially.
///
/// With `identity` set, the listener speaks TLS, treats every peer as not loopback, and drops the Tailscale identity
/// headers from each request (direct-bind mode, openabdev/openab-computer#257). With `identify` set, each request gets
/// the login that `identify` returns for its peer as `tailscale-user-login` (nil leaves it unset, which the policy
/// refuses when an allow list is configured). With `whois` set, each request gets a line from the hook before it is
/// handled. Nothing else changes.
public final class LoopbackHTTPServer: @unchecked Sendable {
    private let listener: NWListener
    private let endpoint: MCPHTTPEndpoint
    private let queue = DispatchQueue(label: "oab-computer.http", qos: .userInitiated)
    private let log: @Sendable (String) -> Void
    private let isTLS: Bool
    private let whois: (@Sendable (_ peerIP: String, _ peerPort: UInt16, _ request: HTTPRequest, _ auditLabel: String, _ identity: WhoIsIdentity?) async -> String?)?
    private let identify: (@Sendable (_ peerIP: String) async -> WhoIsIdentity?)?
    /// Bounds the audit lookups in flight (openabdev/openab-computer#257 step 2).
    private let auditQueue = DirectBindAuditQueue(limit: 32)
    private let onAuditDrop: (@Sendable (Int) -> Void)?
    private let hostsLock = NSLock()
    private var allowedHosts: Set<String>
    private let guardTailnetPort: String
    private let allowLoopbackHosts: Bool
    /// Direct connections open now, and the most that may be open at once. Touched only on `queue`. The loopback
    /// listener is not counted.
    private let connectionLimit: Int
    /// Seconds a direct connection may wait without input (during the handshake, or between requests).
    private let idleTimeout: TimeInterval
    /// These counters belong to this listener. A rebind starts a new listener at zero, while connections that the
    /// old listener accepted still count against the old one until they close.
    private var openConnections = 0
    private var refusedConnections = 0

    private struct Peer {
        let isLoopback: Bool
        let ip: String
        let port: UInt16
    }

    public init(host: String, port: UInt16, endpoint: MCPHTTPEndpoint, log: @escaping @Sendable (String) -> Void,
                allowedHosts: Set<String> = MCPRequestGuard.loopbackHosts,
                tailnetPort: String = "8444",
                allowLoopbackHosts: Bool = true,
                identity: SecIdentity? = nil,
                certificates: [SecCertificate] = [],
                identify: (@Sendable (_ peerIP: String) async -> WhoIsIdentity?)? = nil,
                whois: (@Sendable (_ peerIP: String, _ peerPort: UInt16, _ request: HTTPRequest, _ auditLabel: String, _ identity: WhoIsIdentity?) async -> String?)? = nil,
                onAuditDrop: (@Sendable (Int) -> Void)? = nil,
                connectionLimit: Int = DirectBindListener.connectionLimit,
                idleTimeout: TimeInterval = DirectBindListener.idleTimeout) throws {
        self.endpoint = endpoint
        self.log = log
        self.allowedHosts = allowedHosts
        self.guardTailnetPort = tailnetPort
        self.allowLoopbackHosts = allowLoopbackHosts
        self.isTLS = identity != nil
        self.whois = whois
        self.identify = identify
        self.onAuditDrop = onAuditDrop
        self.connectionLimit = connectionLimit
        self.idleTimeout = idleTimeout
        self.listener = try LoopbackHTTPServer.makeListener(host: host, port: port, identity: identity, certificates: certificates)
    }

    /// Host names accepted by `MCPRequestGuard`. Updated when the tailnet FQDN is resolved or changes.
    public func setAllowedHosts(_ hosts: Set<String>) {
        hostsLock.withLock { allowedHosts = hosts }
    }

    func currentAllowedHosts() -> Set<String> {
        hostsLock.withLock { allowedHosts }
    }

    /// Stops accepting connections. Open connections finish.
    public func stop() { listener.cancel() }

    /// The bound port once the listener is ready. Differs from the requested one only when port 0 was asked for.
    public var port: UInt16? { listener.port?.rawValue }

    private static func makeListener(host: String, port: UInt16, identity: SecIdentity?, certificates: [SecCertificate] = []) throws -> NWListener {
        let params: NWParameters
        if let identity {
            params = NWParameters(tls: DirectBindTLS.options(identity: identity, certificates: certificates), tcp: NWProtocolTCP.Options())
        } else {
            params = NWParameters.tcp
        }
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
        return try NWListener(using: params)
    }

    /// Starts accepting. `onState` sees every state change after it is logged, so the owner can act on `.ready` or
    /// `.failed`. A failed direct listener is not fatal; only the loopback listener exits the process.
    public func start(onState: (@Sendable (NWListener.State) -> Void)? = nil) {
        listener.stateUpdateHandler = { [log, isTLS] state in
            switch state {
            case .ready: log("listening")
            case .failed(let e):
                log("listener failed: \(e)")
                if !isTLS { exit(2) }
            default: break
            }
            onState?(state)
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
    }

    private func accept(_ conn: NWConnection) {
        // A direct connection past the cap is closed before any TLS work. Powers of two are logged.
        if isTLS {
            if openConnections >= connectionLimit {
                refusedConnections += 1
                let n = refusedConnections
                if n & (n - 1) == 0 {
                    log("direct-bind: connection limit reached, \(n) refused so far")
                }
                conn.cancel()
                return
            }
            openConnections += 1
        }
        let counted = isTLS
        let peer = peerOf(conn)
        var released = false
        let idle = IdleTimer()
        // A direct connection that does not finish its handshake, or sends nothing for `idleTimeout`, is closed.
        // That keeps a silent peer from holding a slot. Loopback connections are not timed.
        if isTLS { idle.arm(after: idleTimeout, queue: queue) { [log] in log("direct-bind: idle timeout from \(peer.ip):\(peer.port)"); conn.cancel() } }

        conn.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.readLoop(conn, buffer: Data(), peer: peer, idle: idle) }
            if case .failed(let error) = st {
                if self?.isTLS == true { self?.log("direct-bind: connection failed from \(peer.ip):\(peer.port): \(error)") }
                conn.cancel()
            }
            // `.failed` is followed by `.cancelled`; the flag makes the slot come back exactly once.
            if counted, !released {
                switch st {
                case .failed, .cancelled:
                    released = true
                    self?.openConnections -= 1
                    idle.disarm()
                default:
                    break
                }
            }
        }
        conn.start(queue: queue)
    }

    private func peerOf(_ conn: NWConnection) -> Peer {
        guard case .hostPort(let host, let port) = conn.endpoint else {
            return Peer(isLoopback: false, ip: "", port: 0)
        }
        let isLoopback: Bool
        switch host {
        case .ipv4(let a): isLoopback = a == .loopback
        case .ipv6(let a): isLoopback = a == .loopback
        case .name(let n, _): isLoopback = n == "localhost"
        @unknown default: isLoopback = false
        }
        // The direct listener never treats a peer as local, whatever its address.
        return Peer(isLoopback: isTLS ? false : isLoopback, ip: "\(host)", port: port.rawValue)
    }

    /// Sends `data`, then runs `then` once it has gone out. A direct connection arms its idle timer for the write, so
    /// a peer that stops reading is closed when the timer fires. A failed send is logged and closes the connection.
    private func send(_ conn: NWConnection, _ data: Data, idle: IdleTimer, then: @escaping () -> Void) {
        if isTLS { idle.arm(after: idleTimeout, queue: queue) { conn.cancel() } }
        conn.send(content: data, completion: .contentProcessed { [log] error in
            if let error {
                idle.disarm()
                log("send failed: \(error)")
                conn.cancel()
                return
            }
            then()
        })
    }

    /// The request as the direct listener checks it: the client's identity headers removed, and the login from
    /// `identify` set in their place. `identify` runs once per request; the returned identity is also what the audit
    /// line names, so auth and audit see the same lookup.
    private func directRequest(_ parsed: HTTPRequest, peerIP: String) async -> (HTTPRequest, WhoIsIdentity?) {
        var req = DirectBindConfig.withoutIdentityHeaders(parsed)
        let identity = await identify?(peerIP)
        if let login = identity?.user {
            req.headers["tailscale-user-login"] = login
        }
        return (req, identity)
    }

    private func readLoop(_ conn: NWConnection, buffer: Data, peer: Peer, idle: IdleTimer) {
        if isTLS { idle.arm(after: idleTimeout, queue: queue) { [log] in log("direct-bind: idle timeout from \(peer.ip):\(peer.port)"); conn.cancel() } }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            if let error {
                if self.isTLS { self.log("direct-bind: receive error from \(peer.ip):\(peer.port): \(error)") }
                conn.cancel()
                return
            }

            switch HTTPParser.parse(buf) {
            case .incomplete:
                if isComplete {
                    if self.isTLS {
                        let detail = buf.isEmpty
                            ? "before HTTP request"
                            : "after partial HTTP request (\(buf.count) bytes)"
                        self.log("direct-bind: peer closed \(detail) from \(peer.ip):\(peer.port)")
                    }
                    conn.cancel()
                } else {
                    self.readLoop(conn, buffer: buf, peer: peer, idle: idle)
                }
            case .invalid(let why):
                let resp = HTTPResponse.text(400, why + "\n").serialize(keepAlive: false)
                self.send(conn, resp, idle: idle) { conn.cancel() }
            case .request(let parsed, let consumed):
                let rest = Data(buf.dropFirst(consumed))
                let keepAlive = parsed.header("connection")?.lowercased() != "close"
                // A request is being answered, so the idle timer stops. The keep-alive path arms it again.
                idle.disarm()
                Task {
                    // On the direct listener the client's identity headers are dropped, and the login is the one
                    // `tailscale whois` reports for the peer. Without it the request has no login, so an allow list refuses it.
                    let (req, identity) = self.isTLS ? await self.directRequest(parsed, peerIP: peer.ip) : (parsed, nil)
                    // Every route passes the Host/Origin transport guard before auth. GET /healthz stays open.
                    let guardDenied = (req.path == "/healthz" && req.method == "GET")
                        ? nil
                        : MCPRequestGuard.rejection(for: req, allowedHosts: self.currentAllowedHosts(),
                                                    tailnetPort: self.guardTailnetPort,
                                                    allowLoopback: self.allowLoopbackHosts)
                    let resp: HTTPResponse
                    if let guardDenied {
                        resp = guardDenied
                    } else {
                        // The audit runs for each request except a health check, with the policy result `auth`. Unknown
                        // paths are audited too, before the auth check. A health check takes no audit slot. A refused audit reports the
                        // running refusal total from the same locked update that counted it.
                        let auditLabel: (@Sendable (String) -> Void)? = self.whois.map { hook in
                            let log = self.log
                            let queue = self.auditQueue
                            let onDrop = self.onAuditDrop
                            return { auth in
                                switch queue.acquire() {
                                case .acquired:
                                    Task {
                                        defer { queue.release() }
                                        if let line = await hook(peer.ip, peer.port, req, auth, identity) { log(line) }
                                    }
                                case .refused(let total):
                                    onDrop?(total)
                                }
                            }
                        }
                        resp = await self.endpoint.handle(req, remoteIsLoopback: peer.isLoopback, direct: self.isTLS,
                                                          peerNode: identity?.node, peerIdentity: identity, auditLabel: auditLabel)
                    }
                    // A refused request closes its connection: nothing after it on the socket is trusted.
                    let keepOpen = guardDenied == nil && keepAlive
                    self.queue.async {
                        self.send(conn, resp.serialize(keepAlive: keepOpen), idle: idle) {
                            if keepOpen && !isComplete {
                                self.readLoop(conn, buffer: rest, peer: peer, idle: idle)
                            } else {
                                conn.cancel()
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Closes a direct connection that has been idle too long. It is armed while the connection waits for input and
/// disarmed while a request is answered. Only the connection's queue calls it.
final class IdleTimer: @unchecked Sendable {
    private var work: DispatchWorkItem?

    func arm(after seconds: TimeInterval, queue: DispatchQueue, _ onIdle: @escaping @Sendable () -> Void) {
        work?.cancel()
        let item = DispatchWorkItem(block: onIdle)
        work = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func disarm() {
        work?.cancel()
        work = nil
    }
}


// MARK: - /auth/token (short-lived session token minter)

extension MCPHTTPEndpoint {
    private func authTokenRoute(
        _ req: HTTPRequest,
        effectiveAuth: AuthPolicy,
        remoteIsLoopback: Bool,
        direct: Bool,
        peerNode: String?,
        peerIdentity: WhoIsIdentity?,
        auditLabel: (@Sendable (String) -> Void)?
    ) -> HTTPResponse {
        if req.method == "DELETE" {
            guard let presented = AuthPolicy.extractBearerToken(from: req.headers),
                  sessionStore.revoke(token: presented) else {
                auditLabel?("deny")
                return .text(401, "unauthorized\n")
            }
            auditLabel?("allow")
            return .init(status: 204)
        }

        switch effectiveAuth.decide(headers: req.headers, remoteIsLoopback: remoteIsLoopback,
                                    direct: direct, peerNode: peerNode, peerIdentity: peerIdentity) {
        case .deny(let why):
            auditLabel?("deny")
            log("deny \(req.method) \(req.path) from \(req.headers["x-forwarded-for"] ?? "local"): \(why)")
            return .text(401, "unauthorized\n")
        case .forbidden(let why):
            auditLabel?("deny")
            log("deny \(req.method) \(req.path) from \(req.headers["x-forwarded-for"] ?? "local"): \(why)")
            return direct ? .text(403, "forbidden\n") : .text(401, "unauthorized\n")
        case .allow(let who):
            guard req.method == "POST" else {
                auditLabel?("allow")
                return .text(405, "method not allowed\n")
            }
            var requestedTTL: TimeInterval? = nil
            let bodyTrimmed = String(data: req.body, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if bodyTrimmed == nil || bodyTrimmed?.isEmpty == false {
                guard let body = try? JSONCoding.decoder.decode(JSONValue.self, from: req.body),
                      case .object(let obj) = body else {
                    auditLabel?("allow")
                    return .json(400, JSONValue.object(["error": "body must be a JSON object"]))
                }
                if let ttlVal = obj["ttl_secs"] {
                    guard let ttlInt = ttlVal.intValue,
                          ttlInt >= 1,
                          TimeInterval(ttlInt) <= sessionStore.maxSessionTTL else {
                        auditLabel?("allow")
                        return .json(400, JSONValue.object([
                            "error": .string("ttl_secs must be in 1..=\(Int(sessionStore.maxSessionTTL))")
                        ]))
                    }
                    requestedTTL = TimeInterval(ttlInt)
                }
            }
            do {
                let minted = try sessionStore.mintSession(principal: who, ttl: requestedTTL)
                auditLabel?("allow")
                return .json(200, minted.authTokenJSON())
            } catch let err as SessionTokenStore.MintError {
                auditLabel?("allow")
                return .json(400, JSONValue.object(["error": .string(err.description)]))
            } catch {
                auditLabel?("allow")
                return .json(400, JSONValue.object(["error": .string("\(error)")]))
            }
        }
    }
}
