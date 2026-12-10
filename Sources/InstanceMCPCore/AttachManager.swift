import Foundation

/// Grants: "lend this Mac to that session, with that profile, for that long."
///
/// A grant is created by a human through `POST /attach` (from OpenAB Connect or
/// Remote, or a curl) and lives **here**, on the Mac. The granting device does not
/// need to stay online; the Mac dials, redials and gives up on its own. Design:
/// openab-computer `docs/requirements/reverse-attach.md`, "How a grant works".
///
/// One grant per (runtime, session): a new one for the same target replaces the
/// old, which is also how renewal works. The profile is fixed for a grant's life.
public actor AttachManager {
    public struct Grant: Sendable {
        public let id: String
        public let runtime: URL
        public let session: String
        public let profile: ToolProfile
        /// The profile name the granter asked for. Equals `profile.rawValue` unless a
        /// retired name was mapped (`desktop` → `observe`, #59). Display only.
        public let requestedProfile: String
        /// Set when `requestedProfile` was mapped; shown in the grant JSON.
        public let warning: String?
        public let principal: String
        public let createdAt: Date
        public let expiresAt: Date
        public var state: ReverseAttachClient.State
    }

    public struct Request: Sendable {
        /// The raw runtime string as supplied by the caller (`ws://...` or `wss://...`).
        /// Parsed into a `URL` once inside `create` after validation so the validated
        /// string is provably the URL that gets minted, dialed and persisted.
        public var runtime: String
        public var session: String
        public var profile: ToolProfile
        public var ttl: TimeInterval
        /// Exactly one of the two: the caller already minted at the runtime and
        /// hands us the secret, or hands us the runtime's admin credential so we
        /// mint ourselves (used for that one call, never stored).
        public var secret: String?
        public var adminCredential: String?
        /// The name the caller sent, when it differs from `profile` (`desktop`, #59).
        /// nil ⇒ `profile.rawValue`.
        public var requestedProfile: String? = nil
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case badRequest(String)
        /// Status 0 means the runtime could not be reached. Never carries runtime bytes.
        case mintFailed(status: Int)
        /// The runtime answered the mint request with a reply this Mac refuses to
        /// use (for example, one that would retain the admin credential).
        case mintResponseInvalid(String)
        case notFound
        /// `ttl_secs` outside 1...max. `max` is the ceiling of `profile` on this daemon; the text at the default cap is `ttl_secs must be 1...86400`.
        case ttlTooLong(max: Int, profile: ToolProfile)
        /// The runtime refused the lease and said its own cap (`max_ttl_secs` on its 400). Only a whole number
        /// of seconds below the requested lease is carried; nothing else from the runtime's body is used.
        case runtimeTTLCap(max: Int)

        public var description: String {
            switch self {
            case .badRequest(let s): return s
            case .ttlTooLong(let max, _): return "ttl_secs must be 1...\(max)"
            case .runtimeTTLCap(let max): return "the runtime allows a lease of at most \(max) seconds"
            case .mintFailed(let status):
                if status == 0 {
                    return "could not reach the runtime to mint; check the runtime address and that it is reachable"
                }
                return "runtime refused to mint (HTTP \(status)): \(AttachManager.mintHint(status))"
            case .mintResponseInvalid(let s): return s
            case .notFound: return "no such grant"
            }
        }
    }

    /// Fixed hint for a non-2xx mint status, the same table as the Linux client.
    /// Runtime bytes are never copied into the error: a runtime can echo the
    /// credential in an encoded form (base64, entities, escapes, a partial echo)
    /// that no redaction list can cover (#203).
    static func mintHint(_ status: Int) -> String {
        switch status {
        case 401, 403: return "the runtime refused the admin credential"
        case 404: return "the runtime has no such session or endpoint; check the runtime address and session"
        case 400: return "the runtime rejected the request; check the session id and the requested lifetime"
        case 429: return "the runtime is rate-limiting admin requests; wait and try again"
        case 413: return "the admin credential is longer than the runtime accepts (1024 bytes); check the configured credential"
        case 503: return "the runtime is busy verifying other admin requests; try again"
        case 501: return "the runtime's tools-attach plane is disabled; set [pty].tools_listen or PTY_TOOLS_LISTEN on the runtime"
        default: return "the runtime refused the request"
        }
    }

    /// The cap when the operator sets none. `--max-lease` raises it per daemon (`LeaseCap`).
    public static let defaultMaxLease: TimeInterval = TimeInterval(LeaseCap.defaultSecs)
    public static let defaultTTL: TimeInterval = 3600

    /// The daemon-wide lease ceiling (`--max-lease`). `GET /attach` reports it as `max_lease_secs`.
    /// Shell-equivalent profiles (`owner`) are capped lower: `LeaseCap.ceiling(for:daemon:)`
    /// gives each profile's own limit, which discovery reports as `owner_max_lease_secs`.
    public nonisolated let maxLease: TimeInterval
    private let baseServer: MCPServer
    private let log: @Sendable (String) -> Void
    private var grants: [String: Grant] = [:]
    private var clients: [String: ReverseAttachClient] = [:]
    /// Attach secrets by grant id, held only so live grants can be persisted (#12).
    private var secrets: [String: String] = [:]
    /// nil ⇒ grants live in memory only (tests, `--no-grant-persistence`).
    private let store: GrantStore?
    /// nil ⇒ no audit trail (tests). Records every `desktop` → `observe` mapping (#59).
    private let audit: AuditLog?
    /// Seam for tests: mint against the runtime's admin plane.
    private let mint: @Sendable (URL, String, String, TimeInterval) async throws -> (secret: String, expiresIn: TimeInterval)

    public init(server: MCPServer,
                mint: (@Sendable (URL, String, String, TimeInterval) async throws -> (secret: String, expiresIn: TimeInterval))? = nil,
                store: GrantStore? = nil,
                audit: AuditLog? = nil,
                maxLease: TimeInterval = AttachManager.defaultMaxLease,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.maxLease = maxLease
        self.baseServer = server
        self.log = log
        self.mint = mint ?? { runtime, session, credential, ttl in
            try await AttachManager.mintAtRuntime(
                runtime: runtime,
                session: session,
                credential: credential,
                ttl: ttl)
        }
        self.store = store
        self.audit = audit
    }

    /// Re-dial every persisted grant still inside its deadline, under its original
    /// id. Call once at start. A runtime that has forgotten the grant (pod replaced)
    /// answers the handshake with 401 and the grant ends through the normal
    /// disposition. Returns how many were resumed.
    @discardableResult
    public func resume() async -> Int {
        guard let store else { return 0 }
        let persisted = store.load()
        var resumed = 0
        for p in persisted where grants[p.id] == nil {
            guard let resolved = ToolProfile.resolve(stored: p.profile, requested: p.requestedProfile) else {
                log("grant \(p.id.prefix(8)) has unknown profile \(p.profile)\(p.requestedProfile.map { " (requested \($0))" } ?? ""); dropping it")
                continue
            }
            let profile = resolved.profile
            if let warning = resolved.warning {
                log("grant \(p.id.prefix(8)) profile \(resolved.requested) → \(profile.rawValue): \(warning)")
                audit?.append(ProfileAudit.mapped(source: "resume", requested: resolved.requested, profile: profile,
                                                  grant: p.id, session: p.session, principal: p.principal))
            }
            let grant = Grant(id: p.id, runtime: p.runtime, session: p.session, profile: profile,
                              requestedProfile: resolved.requested, warning: resolved.warning,
                              principal: p.principal, createdAt: p.createdAt, expiresAt: p.expiresAt, state: .idle)
            log("grant \(p.id.prefix(8)) resumed: \(profile.rawValue) → \(p.runtime.host ?? "?")/\(p.session), \(Int(p.expiresAt.timeIntervalSinceNow))s left")
            await startClient(grant, secret: p.secret)
            resumed += 1
        }
        // Rewrite without whatever expired or failed to load while we were down.
        persist()
        return resumed
    }

    // MARK: API

    public func list() -> [Grant] {
        grants.values.sorted { $0.createdAt < $1.createdAt }
    }

    public func get(_ id: String) -> Grant? { grants[id] }

    /// The grants `GET /attach` and the menu bar list: expired and ended grants are
    /// swept first, so neither surface shows a grant the other would have dropped.
    public func liveGrants() async -> [Grant] {
        await sweep()
        return list()
    }

    /// Revoke `id` if it exists. Returns false when there is no such grant. `DELETE
    /// /attach/{id}` and the menu bar both revoke through this.
    @discardableResult
    public func revokeIfPresent(_ id: String, reason: String = "revoked") async -> Bool {
        guard grants[id] != nil else { return false }
        await revoke(id, reason: reason)
        return true
    }

    @discardableResult
    public func create(_ req: Request, principal: String) async throws -> Grant {
        // One source of truth: the caller supplies the raw runtime string, and
        // `create` parses it once here so validation, minting, dialing and
        // persistence all operate on the same runtime.
        guard let runtimeURL = URL(string: req.runtime),
              let scheme = runtimeURL.scheme?.lowercased(), scheme == "ws" || scheme == "wss",
              runtimeURL.host != nil else {
            throw Failure.badRequest("runtime must be a ws:// or wss:// URL")
        }
        guard !req.session.isEmpty, req.session.count <= 32,
              req.session.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }) else {
            throw Failure.badRequest("session must match [a-z0-9-]{1,32}")
        }
        // The served profile is the narrower of `profile` and `requestedProfile`, the
        // same rule as a resumed row, so no caller can pair `owner` with `desktop`.
        guard let resolved = ToolProfile.resolve(stored: req.profile.rawValue, requested: req.requestedProfile) else {
            throw Failure.badRequest(ToolProfile.rejectionMessage)
        }
        let profile = resolved.profile
        let cap = LeaseCap.ceiling(for: profile, daemon: maxLease)
        guard req.ttl > 0, req.ttl <= cap else {
            throw Failure.ttlTooLong(max: Int(cap), profile: profile)
        }
        let secret: String
        var expiresAt = Date().addingTimeInterval(req.ttl)
        switch (req.secret, req.adminCredential) {
        case (let s?, nil) where !s.isEmpty:
            secret = s
        case (nil, let cred?) where !cred.isEmpty:
            try Self.validateMintInputs(
                runtime: req.runtime,
                session: req.session,
                credential: cred)
            let minted: (secret: String, expiresIn: TimeInterval)
            do {
                minted = try await mint(runtimeURL, req.session, cred, req.ttl)
            } catch let f as Failure {
                throw f
            } catch {
                // Transport failure toward the runtime (unreachable, ATS, TLS…) is the
                // runtime's side of the fence as far as the caller is concerned: 502.
                throw Failure.mintFailed(status: 0)
            }
            secret = minted.secret
            // The runtime's TTL wins; ours is a request, theirs is the grant. The runtime itself refuses
            // (400 with max_ttl_secs) a lease above its ceiling, so there is no refusal here after a 201.
            expiresAt = min(expiresAt, Date().addingTimeInterval(minted.expiresIn))
        default:
            throw Failure.badRequest("provide exactly one of secret or admin_credential")
        }

        // Replace any grant for the same target.
        for (id, g) in grants where g.runtime == runtimeURL && g.session == req.session {
            await revoke(id, reason: "replaced by a new grant")
        }

        let id = UUID().uuidString.lowercased()
        let grant = Grant(id: id, runtime: runtimeURL, session: req.session, profile: profile,
                          requestedProfile: resolved.requested, warning: resolved.warning,
                          principal: principal, createdAt: Date(), expiresAt: expiresAt, state: .idle)
        if expiresAt.timeIntervalSinceNow > TimeInterval(LeaseCap.defaultSecs) {
            audit?.append(ProfileAudit.leaseOverDefault(grant: id, session: req.session, principal: principal,
                                                         profile: profile, capSecs: Int(cap), expiresAt: expiresAt))
        }
        if let warning = resolved.warning {
            log("grant \(id.prefix(8)) profile \(resolved.requested) → \(profile.rawValue): \(warning)")
            audit?.append(ProfileAudit.mapped(source: "attach", requested: resolved.requested, profile: profile,
                                              grant: id, session: req.session, principal: principal))
        }
        log("grant \(id.prefix(8)) by \(principal): \(profile.rawValue) → \(runtimeURL.host ?? "?")/\(req.session) until \(ISO8601DateFormatter().string(from: expiresAt))")
        let started = await startClient(grant, secret: secret)
        persist()
        return started
    }

    /// Register `grant` and start dialling. Shared by `create` and `resume`.
    @discardableResult
    private func startClient(_ grant: Grant, secret: String) async -> Grant {
        let id = grant.id
        let instructions = Self.grantInstructions(profile: grant.profile, base: baseServer.instructions)
        let scoped = baseServer.scoped(to: grant.profile, instructions: instructions)
        let config = ReverseAttachClient.Config(runtime: grant.runtime, session: grant.session, secret: secret,
                                                profile: grant.profile, deadline: grant.expiresAt)
        let client = ReverseAttachClient(
            config: config, server: scoped,
            onStateChange: { [weak self] s in Task { await self?.update(id, state: s) } },
            log: log)
        grants[id] = grant
        clients[id] = client
        secrets[id] = secret
        await client.start()
        var started = grant
        started.state = await client.state
        return started
    }

    public func revoke(_ id: String, reason: String = "revoked") async {
        guard let g = grants.removeValue(forKey: id) else { return }
        secrets.removeValue(forKey: id)
        if let c = clients.removeValue(forKey: id) { await c.cancel() }
        log("grant \(id.prefix(8)) \(reason) (\(g.session))")
        persist()
    }

    /// Drop grants whose client has reached a terminal state or whose deadline
    /// passed. Called from the HTTP layer opportunistically; nothing depends on it.
    public func sweep() async {
        var changed = false
        for (id, g) in grants {
            if case .ended = g.state {
                grants.removeValue(forKey: id); clients.removeValue(forKey: id); secrets.removeValue(forKey: id)
                changed = true
                continue
            }
            if g.expiresAt < Date() { await revoke(id, reason: "expired") }
        }
        if changed { persist() }
    }

    private func update(_ id: String, state: ReverseAttachClient.State) {
        grants[id]?.state = state
        // A terminal grant must not be resumed after a restart.
        if case .ended = state { persist() }
    }

    /// Write the live grants (not ended, not expired) to the store, if any.
    private func persist() {
        guard let store else { return }
        let now = Date()
        let live: [PersistedGrant] = grants.values.compactMap { g in
            if case .ended = g.state { return nil }
            guard g.expiresAt > now, let secret = secrets[g.id] else { return nil }
            return PersistedGrant(id: g.id, runtime: g.runtime, session: g.session, profile: g.profile.rawValue,
                                  principal: g.principal, createdAt: g.createdAt, expiresAt: g.expiresAt,
                                  secret: secret, requestedProfile: g.requestedProfile)
        }
        store.save(live.sorted { $0.createdAt < $1.createdAt })
    }

    // MARK: helpers

    /// Every grant, whatever its profile, is told how long a call may run. The
    /// openab-pty runtime fails a call with no reply after 120 s, and older
    /// runtimes or clients also drop the Mac during long calls (#68).
    static let longCallNotice = """
        Keep each tool call on this Mac under about 60 seconds: a longer call can time out or \
        disconnect you. For long work use `exec_start`, then check it with `exec_poll` (when those \
        tools are listed); never `sleep` inside `exec`.
        """

    /// Calls on one attach run concurrently (#68), so parallel input calls can
    /// interleave on the screen.
    static let uiOrderNotice = """
        Tool calls run concurrently: issue `mouse`, `key` and `osascript` steps one at a time and \
        wait for each result before sending the next.
        """

    static func grantInstructions(profile: ToolProfile, base: String?) -> String? {
        let head = base.map { $0 + "\n\n" } ?? ""
        switch profile {
        case .observe:
            return head + """
                You reached this computer through OpenAB Connect under the `observe` profile: a human lets \
                you look, not act. Only `sys_info` and `screenshot` are available — you cannot click, type, \
                use the browser or run anything here. If the task needs more, ask the human whether to grant \
                the `owner` profile, which is full control of this computer (shell-equivalent).
                """ + "\n\n" + longCallNotice
        case .owner:
            return head + uiOrderNotice + "\n\n" + longCallNotice
        }
    }

    /// Fixed errors shared with Linux. They deliberately contain no caller input.
    private static let mintRuntimeRule =
        "runtime must be ws://host[:port][/prefix] or wss://host[:port][/prefix], " +
        "with no user info, query or fragment"
    private static let mintCredentialInRuntime =
        "runtime and session must not contain the admin credential; the runtime address " +
        "is stored and listed"
    static let mintMaxBody = 64 * 1024

    /// The admin-credential path's local validation, mirroring Linux `mint_inner`.
    /// It runs before any request or persistence, because the runtime and session
    /// are stored and shown by the grant list. The raw runtime string is required:
    /// `URL` normalizes escapes and can move authority text into userinfo.
    static func validateMintInputs(runtime: String, session: String, credential: String) throws {
        let schemeLength: Int
        if runtime.hasPrefix("wss://") {
            schemeLength = "wss://".count
        } else if runtime.hasPrefix("ws://") {
            schemeLength = "ws://".count
        } else {
            throw Failure.badRequest("unsupported runtime scheme for mint: use ws:// or wss://")
        }
        var rest = String(runtime.dropFirst(schemeLength))
        while rest.hasSuffix("/") { rest.removeLast() }

        let hasBadChar = { (s: String) in
            s.unicodeScalars.contains { scalar in
                scalar.properties.isWhitespace
                    || CharacterSet.controlCharacters.contains(scalar)
                    || Self.isMintForbidden(scalar)
            }
        }
        let hostPart = rest.split(separator: "/", omittingEmptySubsequences: false)
            .first.map(String.init) ?? ""
        let decoded = percentDecode(rest)
        let decodedIsBad = decoded.map { d in
            d.unicodeScalars.contains { scalar in
                CharacterSet.controlCharacters.contains(scalar)
                    || Self.isMintForbidden(scalar)
            }
        } ?? true
        guard !rest.isEmpty,
              rest.utf8.first != UInt8(ascii: "/"),
              !Self.containsByteSequence(hostPart, "%"),
              !hasBadChar(rest),
              !decodedIsBad else {
            throw Failure.badRequest(mintRuntimeRule)
        }
        guard !credential.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw Failure.badRequest("admin credential contains a control character")
        }
        if !credential.isEmpty,
           Self.containsByteSequence(runtime, credential)
            || (decoded.map { Self.containsByteSequence($0, credential) } ?? false)
            || Self.containsByteSequence(session, credential) {
            throw Failure.badRequest(mintCredentialInRuntime)
        }
    }

    private static func isMintForbidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x40, 0x3F, 0x23, 0x5C: return true // @ ? # \
        default: return false
        }
    }

    /// Rust searches strings as bytes, while Swift's `String.contains` compares
    /// grapheme clusters. Match UTF-8 bytes so a following combining mark cannot
    /// hide a forbidden byte sequence (including the admin credential).
    private static func containsByteSequence(_ text: String, _ byteSequence: String) -> Bool {
        guard !byteSequence.isEmpty else { return false }
        return Data(text.utf8).range(of: Data(byteSequence.utf8)) != nil
    }

    /// Decodes `%XX` bytes, returning nil for a malformed escape. Invalid UTF-8
    /// becomes U+FFFD, matching Rust's `String::from_utf8_lossy`.
    private static func percentDecode(_ text: String) -> String? {
        let bytes = Array(text.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            guard bytes[i] == 0x25 else {
                out.append(bytes[i])
                i += 1
                continue
            }
            guard i + 2 < bytes.count,
                  let hi = hexValue(bytes[i + 1]),
                  let lo = hexValue(bytes[i + 2]) else {
                return nil
            }
            out.append((hi << 4) | lo)
            i += 3
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }

    /// Build the exact runtime mint request. Keeping the body shape in a pure
    /// function gives tests a seam for the bug where Connect requested 12h but
    /// this hop sent an empty POST, silently reducing every lease to one hour.
    /// Failable so a malformed URL can never trap the daemon.
    static func runtimeMintRequest(
        runtime: URL,
        session: String,
        credential: String,
        ttl: TimeInterval,
        idleTimeout: TimeInterval = mintIdleTimeout
    ) -> URLRequest? {
        guard var c = URLComponents(url: runtime, resolvingAgainstBaseURL: false) else {
            return nil
        }
        c.scheme = (c.scheme?.lowercased() == "wss") ? "https" : "http"
        let base = c.path.hasSuffix("/") ? String(c.path.dropLast()) : c.path
        c.path = base + "/admin/sessions/\(session)/tools-attach"
        guard let url = c.url,
              let body = try? JSONCoding.encoder.encode(JSONValue.object([
                  "ttl_secs": .number(ttl.rounded(.down)),
              ])) else {
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        req.httpBody = body
        req.timeoutInterval = idleTimeout
        return req
    }

    /// `max_ttl_secs` of a runtime 400, only when it is a whole number in 1...365 d. Nothing else from the body is read.
    static func runtimeCap(from body: Data) -> Int? {
        guard let v = try? JSONCoding.decoder.decode(JSONValue.self, from: body),
              let n = v["max_ttl_secs"]?.intValue, (1...LeaseCap.maxSecs).contains(n) else { return nil }
        return n
    }

    static let mintIdleTimeout: TimeInterval = 15
    /// Total wall-clock budget for the mint call, matching Linux's 30 s. The
    /// request's own 15 s timeout is an idle timeout; this bounds the whole
    /// exchange, so a runtime that dribbles bytes cannot hold the mint open.
    static let mintTotalTimeout: TimeInterval = 30

    /// `POST {runtime as http(s)}/admin/sessions/{session}/tools-attach` with the
    /// admin credential and the lease requested by Connect/Remote. The credential
    /// is used for this request and discarded.
    static func mintAtRuntime(
        runtime: URL,
        session: String,
        credential: String,
        ttl: TimeInterval,
        idleTimeout: TimeInterval = mintIdleTimeout,
        totalTimeout: TimeInterval = mintTotalTimeout
    ) async throws -> (secret: String, expiresIn: TimeInterval) {
        guard let req = runtimeMintRequest(
            runtime: runtime,
            session: session,
            credential: credential,
            ttl: ttl,
            idleTimeout: idleTimeout
        ) else {
            throw Failure.badRequest("runtime could not be converted into a mint request")
        }
        // The runtime is caller-chosen: do not inherit the system proxy, do not
        // follow redirects (a redirect could re-send the admin credential to a
        // different origin), and bound the whole exchange, not just idle gaps.
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForResource = totalTimeout
        cfg.connectionProxyDictionary = [:]
        let urlSession = URLSession(configuration: cfg, delegate: RefuseRedirects(), delegateQueue: nil)
        var completed = false
        defer {
            if completed {
                urlSession.finishTasksAndInvalidate()
            } else {
                urlSession.invalidateAndCancel()
            }
        }
        let (bytes, resp) = try await urlSession.bytes(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if (300...399).contains(status) {
            throw Failure.mintResponseInvalid("runtime redirected the mint request; refused")
        }
        guard status == 201 || status == 400 else {
            throw Failure.mintFailed(status: status)
        }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > AttachManager.mintMaxBody {
                throw Failure.mintResponseInvalid(
                    "mint response exceeds \(AttachManager.mintMaxBody) bytes; refused")
            }
        }
        if status == 400 {
            if let cap = runtimeCap(from: data), TimeInterval(cap) < ttl {
                throw Failure.runtimeTTLCap(max: cap)
            }
            throw Failure.mintFailed(status: status)
        }
        guard let body = try? JSONCoding.decoder.decode(JSONValue.self, from: data),
              let secret = body["secret"]?.stringValue else {
            throw Failure.mintFailed(status: status)
        }
        guard !secret.isEmpty else {
            throw Failure.mintResponseInvalid("mint response returned an empty attach secret; refused")
        }
        // Check the decoded value: a JSON-escaped echo only appears here, and it
        // must not turn the one-time admin credential into the stored attach secret.
        if !credential.isEmpty && AttachManager.containsByteSequence(secret, credential) {
            throw Failure.mintResponseInvalid(
                "mint response carried the admin credential as the attach secret; refused")
        }
        completed = true
        return (secret, grantedLease(from: body, requested: ttl))
    }

    /// The lease a 201 reports: `expires_in_secs` when it is a positive whole number. Otherwise the lease asked
    /// for, but never more than 24 h, so a reply without the field cannot leave a long grant stored here.
    static func grantedLease(from body: JSONValue, requested: TimeInterval) -> TimeInterval {
        if let n = body["expires_in_secs"]?.intValue, n > 0 { return TimeInterval(n) }
        return min(requested, TimeInterval(LeaseCap.defaultSecs))
    }
}

// MARK: - JSON shapes

extension AttachManager.Grant {
    public var json: JSONValue {
        var o: [String: JSONValue] = [
            "id": .string(id),
            "runtime": .string(runtime.absoluteString),
            "session": .string(session),
            "profile": .string(profile.rawValue),
            "requested_profile": .string(requestedProfile),
            "principal": .string(principal),
            "created_at": .string(ISO8601DateFormatter().string(from: createdAt)),
            "expires_at": .string(ISO8601DateFormatter().string(from: expiresAt)),
            "expires_in_secs": .number(max(0, expiresAt.timeIntervalSinceNow).rounded()),
        ]
        if let warning { o["warning"] = .string(warning) }
        switch state {
        case .idle: o["state"] = "idle"
        case .dialing: o["state"] = "dialing"
        case .attached: o["state"] = "attached"
        case .waitingToRedial(let s): o["state"] = "redialing"; o["redial_in_secs"] = .number(s.rounded())
        case .ended(let t): o["state"] = "ended"; o["ended"] = .string(Self.label(t))
        }
        return .object(o)
    }

    static func label(_ t: ReverseAttachClient.Terminal) -> String {
        switch t {
        case .grantExpired: return "grant_expired"
        case .replaced: return "replaced"
        case .sessionEnded: return "session_ended"
        case .revoked: return "revoked"
        case .secretRevoked: return "secret_revoked"
        case .handshakeRejected(let s): return "handshake_rejected_\(s)"
        case .cancelled: return "cancelled"
        case .deadline: return "deadline"
        }
    }
}
