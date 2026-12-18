import Foundation
import Security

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
        /// Nil for legacy pre-#384 grants or explicit `legacy_slot: true` grants, which dial `/tools/attach/{session}`.
        public let computerId: String?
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
        public var reconnectAttempts: Int = 0
        public var lastConnectedAt: Date? = nil

        public init(id: String, runtime: URL, session: String,
                    computerId: String? = nil,
                    profile: ToolProfile, requestedProfile: String, warning: String?,
                    principal: String, createdAt: Date, expiresAt: Date,
                    state: ReverseAttachClient.State, reconnectAttempts: Int = 0,
                    lastConnectedAt: Date? = nil) {
            self.id = id; self.runtime = runtime; self.session = session
            self.computerId = computerId; self.profile = profile
            self.requestedProfile = requestedProfile; self.warning = warning
            self.principal = principal; self.createdAt = createdAt; self.expiresAt = expiresAt
            self.state = state; self.reconnectAttempts = reconnectAttempts
            self.lastConnectedAt = lastConnectedAt
        }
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
        /// Explicit computer slot for secret-only `/attach` or override (#384).
        public var computerId: String? = nil
        /// Explicit opt-in to the legacy `/tools/attach/{session}` slot (#384).
        public var legacySlot: Bool = false

        public init(runtime: String, session: String, profile: ToolProfile, ttl: TimeInterval,
                    secret: String? = nil, adminCredential: String? = nil, requestedProfile: String? = nil,
                    computerId: String? = nil, legacySlot: Bool = false) {
            self.runtime = runtime
            self.session = session
            self.profile = profile
            self.ttl = ttl
            self.secret = secret
            self.adminCredential = adminCredential
            self.requestedProfile = requestedProfile
            self.computerId = computerId
            self.legacySlot = legacySlot
        }

        public init(runtime: URL, session: String, profile: ToolProfile, ttl: TimeInterval,
                    secret: String? = nil, adminCredential: String? = nil, requestedProfile: String? = nil,
                    computerId: String? = nil, legacySlot: Bool = false) {
            self.init(runtime: runtime.absoluteString, session: session, profile: profile, ttl: ttl,
                      secret: secret, adminCredential: adminCredential, requestedProfile: requestedProfile,
                      computerId: computerId, legacySlot: legacySlot)
        }
    }

    public enum TransportFailureKind: String, Equatable, Sendable {
        case timedOut
        case dns
        case unreachable
        case tls
        case ats
        case other

        public static func classify(_ error: Error) -> TransportFailureKind {
            guard let urlError = error as? URLError else { return .other }
            switch urlError.code {
            case .timedOut:
                return .timedOut
            case .cannotFindHost, .dnsLookupFailed:
                return .dns
            case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
                return .unreachable
            case .appTransportSecurityRequiresSecureConnection:
                return .ats
            case .secureConnectionFailed, .serverCertificateHasBadDate,
                 .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .clientCertificateRejected,
                 .clientCertificateRequired:
                return .tls
            default:
                return .other
            }
        }

        public var message: String {
            switch self {
            case .timedOut:
                return "mint to the runtime timed out; check that the runtime is reachable"
            case .dns:
                return "could not resolve the runtime host; check the runtime address"
            case .unreachable:
                return "could not reach the runtime to mint; check the runtime address and that it is reachable"
            case .tls:
                return "TLS handshake with the runtime failed; check that the runtime's certificate is valid and trusted"
            case .ats:
                return "macOS App Transport Security blocked the mint request; use wss://"
            case .other:
                return "could not reach the runtime to mint; check the runtime address and that it is reachable"
            }
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case badRequest(String)
        /// Non-2xx HTTP status from the runtime. Never carries runtime bytes.
        case mintFailed(status: Int)
        /// Transport failure toward the runtime (timeout, DNS, TLS, ATS, unreachable). Never carries runtime/URL bytes.
        case mintTransportFailed(TransportFailureKind)
        /// The runtime answered the mint request with a reply this Mac refuses to
        /// use (for example, one that would retain the admin credential).
        case mintResponseInvalid(String)
        case notFound
        /// `ttl_secs` outside 1...max. `max` is the ceiling of `profile` on this daemon; the text at the default cap is `ttl_secs must be 1...86400`.
        case ttlTooLong(max: Int, profile: ToolProfile)
        /// The runtime refused the lease and said its own cap (`max_ttl_secs` on its 400). Only a whole number
        /// of seconds below the requested lease is carried; nothing else from the runtime's body is used.
        case runtimeTTLCap(max: Int)
        /// The owner presence check did not allow the owner grant. Nothing was minted or persisted.
        case notAuthorized(OwnerPresenceOutcome)
        /// An owner grant was asked for over `/attach` without a pairing code. Owner grants are
        /// created only on the machine they control (or redeemed over direct `:8444` `/attach` with a
        /// locally generated one-time pairing code).
        case ownerLocalOnly
        /// The supplied pairing code is missing, expired, or already redeemed.
        case pairingCodeInvalid
        /// The pairing code is bound to a different redeemer identity (#335).
        case pairingRedeemerMismatch
        /// The owner's pending row was removed (revoke) or expired while the mint ran. The minted secret was dropped; nothing was attached.
        case revokedDuringCreate

        public var description: String {
            switch self {
            case .badRequest(let s): return s
            case .ttlTooLong(let max, _): return "ttl_secs must be 1...\(max)"
            case .runtimeTTLCap(let max): return "the runtime allows a lease of at most \(max) seconds"
            case .ownerLocalOnly: return AttachManager.ownerLocalOnlyMessage
            case .pairingCodeInvalid: return "pairing code is invalid, expired, or already used"
            case .pairingRedeemerMismatch: return "redeemer does not match pairing code"
            case .revokedDuringCreate: return "owner grant was revoked or expired while it was being created; nothing was attached"
            case .notAuthorized(let outcome):
                switch outcome {
                case .denied: return "owner grant refused: the owner did not pass the presence check on this Mac"
                case .cancelled: return "owner grant cancelled at the presence check on this Mac"
                case .allowed, .unavailable: return "owner grant refused: no owner presence check is available on this Mac"
                }
            case .mintFailed(let status):
                if status == 0 {
                    return TransportFailureKind.other.message
                }
                return "runtime refused to mint (HTTP \(status)): \(AttachManager.mintHint(status))"
            case .mintTransportFailed(let kind):
                return kind.message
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
        case 429: return "the runtime is rate-limiting failed admin credential attempts; check the credential, wait, and try again"
        case 503: return "the runtime or proxy is temporarily unavailable or busy; try again"
        case 501: return "the runtime's tools-attach plane is disabled; set [pty].tools_listen or PTY_TOOLS_LISTEN on the runtime"
        default: return "the runtime refused the request"
        }
    }

    /// The cap when the operator sets none. `--max-lease` raises it per daemon (`LeaseCap`).
    public static let defaultMaxLease: TimeInterval = TimeInterval(LeaseCap.defaultSecs)
    /// Default lifetime for an `observe` grant when no `--max-lease` or custom cap applies.
    public static let maxTTL: TimeInterval = TimeInterval(LeaseCap.defaultSecs)
    /// Longest lifetime for a memory-only, locally created owner grant (365 days;
    /// pinned in `conformance/owner_runtime_vectors.json`). Other grants remain bounded by `LeaseCap`.
    public static let ownerGrantMaxSeconds: TimeInterval = 365 * 24 * 3600
    public static let defaultTTL: TimeInterval = 3600
    public static let defaultPairingCodeTTL: TimeInterval = 600

    public struct PairingCode: Equatable, Sendable {
        public let code: String
        public let ttl: TimeInterval
        public let sessionHint: String?
        public let expectedPrincipal: String?
        public let expiresAt: Date

        public init(code: String, ttl: TimeInterval, sessionHint: String?, expectedPrincipal: String? = nil, expiresAt: Date) {
            self.code = code
            self.ttl = ttl
            self.sessionHint = sessionHint
            self.expectedPrincipal = expectedPrincipal
            self.expiresAt = expiresAt
        }
    }

    public typealias TailnetHostVerifier = @Sendable (_ host: String) async -> Bool

    /// The daemon-wide lease ceiling (`--max-lease`). `GET /attach` reports it as `max_lease_secs`.
    /// Non-local shell-equivalent ceilings stay bounded by `LeaseCap.ownerMaxSecs` (`30 d`).
    public nonisolated let maxLease: TimeInterval
    /// Stable `computer_id` routing label for this host (#384, #389).
    public nonisolated let computerId: String

    /// The 403 body for an owner grant asked for over `/attach` without a pairing code.
    /// Byte-identical on Linux and pinned in `conformance/profile_vectors.json`.
    public static let ownerLocalOnlyMessage =
        "owner grants without a pairing code are not created over /attach; use Create owner grant… on the machine it will control"

    /// The longest lifetime `profile` may request in local-owner vs default paths (`conformance/owner_runtime_vectors.json`).
    static func ttlLimit(for profile: ToolProfile) -> TimeInterval {
        profile == .owner ? ownerGrantMaxSeconds : maxTTL
    }

    /// True when `ttl` is a whole positive lifetime within the cap for `profile`.
    static func ttlAllowed(_ ttl: TimeInterval, for profile: ToolProfile) -> Bool {
        ttl > 0 && ttl <= ttlLimit(for: profile)
    }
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
    public struct MintResult: Sendable {
        public let secret: String
        public let expiresIn: TimeInterval
        public let computerId: String?
        public let attach: String?

        public init(secret: String, expiresIn: TimeInterval,
                    computerId: String? = nil, attach: String? = nil) {
            self.secret = secret
            self.expiresIn = expiresIn
            self.computerId = computerId
            self.attach = attach
        }
    }

    /// Seam for tests: mint against the runtime's admin plane.
    private let mintSlot: @Sendable (URL, String, String, TimeInterval, String?) async throws -> MintResult
    /// Presence check for owner grants. The default refuses every owner grant (fail closed).
    private let ownerGate: OwnerPresenceGate
    private let notifier: GrantNotifier
    private let tailnetHostVerifier: TailnetHostVerifier
    private let clock: @Sendable () -> Date
    /// Memory-only one-time pairing codes for standalone owner-grant creation (#332).
    private var pairingCodes: [String: PairingCode] = [:]
    /// Pairing codes currently mid-redemption, preventing concurrent actor reentrancy from redeeming a single-use code twice (#364).
    private var inFlightPairingCodes: Set<String> = []
    /// Owner rows, memory only. A row is inserted pending before the mint, bound at commit,
    /// and removed first by `revoke`.
    nonisolated let ownerTable = OwnerTable()
    /// Test seam: runs inside `revoke` right after an owner row is removed and before anything is closed.
    private var afterOwnerRowRemoved: (@Sendable (String) -> Void)?
    private let grantRevokedHook = GrantRevokedHookBox()

    final class GrantRevokedHookBox: @unchecked Sendable {
        private let lock = NSLock()
        private var hook: (@Sendable (String) -> Void)?

        func set(_ hook: (@Sendable (String) -> Void)?) {
            lock.withLock { self.hook = hook }
        }

        func invoke(_ grantId: String) {
            let current = lock.withLock { hook }
            current?(grantId)
        }
    }

    nonisolated func setOnGrantRevoked(_ hook: (@Sendable (String) -> Void)?) {
        grantRevokedHook.set(hook)
    }

    public init(server: MCPServer,
                ownerGate: OwnerPresenceGate = DenyingOwnerGate(),
                notifier: GrantNotifier = NullGrantNotifier(),
                mint: (@Sendable (URL, String, String, TimeInterval) async throws -> (secret: String, expiresIn: TimeInterval))? = nil,
                mintSlot: (@Sendable (URL, String, String, TimeInterval, String?) async throws -> MintResult)? = nil,
                store: GrantStore? = nil,
                audit: AuditLog? = nil,
                maxLease: TimeInterval = AttachManager.defaultMaxLease,
                tailnetHostVerifier: @escaping TailnetHostVerifier = AttachManager.defaultTailnetHostVerifier,
                clock: @escaping @Sendable () -> Date = { Date() },
                computerId: String = ComputerIdentity.current(),
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.maxLease = maxLease
        self.computerId = computerId
        self.baseServer = server
        self.log = log
        if let mintSlot {
            self.mintSlot = mintSlot
        } else if let mint {
            self.mintSlot = { runtime, session, credential, ttl, reqCid in
                let res = try await mint(runtime, session, credential, ttl)
                return MintResult(
                    secret: res.secret,
                    expiresIn: res.expiresIn,
                    computerId: reqCid,
                    attach: reqCid.map { "/tools/attach/\(session)/\($0)" }
                )
            }
        } else {
            self.mintSlot = { runtime, session, credential, ttl, reqCid in
                try await AttachManager.mintAtRuntimeWithSlot(
                    runtime: runtime,
                    session: session,
                    credential: credential,
                    ttl: ttl,
                    computerId: reqCid)
            }
        }
        self.store = store
        self.audit = audit
        self.ownerGate = ownerGate
        self.notifier = notifier
        self.tailnetHostVerifier = tailnetHostVerifier
        self.clock = clock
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
            // Pre-#384 persisted grants lack `computerId`, meaning their secret is bound to the
            // legacy `(session, default)` slot: keep `nil` so resume dials `/tools/attach/{session}`.
            let grantComputerId = p.computerId.flatMap { ComputerIdentity.isValid($0) ? $0 : nil }
            let grant = Grant(id: p.id, runtime: p.runtime, session: p.session, computerId: grantComputerId,
                              profile: profile, requestedProfile: resolved.requested, warning: resolved.warning,
                              principal: p.principal, createdAt: p.createdAt, expiresAt: p.expiresAt, state: .idle)
            if profile == .owner {
                // Owner grants are not resumed: each one is created again after a restart.
                log("grant \(p.id.prefix(8)) owner grant is not resumed after a restart; dropping it")
                continue
            }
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
        try await admit(req, principal: principal, local: false).grant
    }

    /// Creates a grant and atomically pre-mints its scoped `/attach` capability token before
    /// replacing any incumbent grant, committing to storage, or starting the dial loop.
    public func createWithCapability(
        _ req: Request,
        principal: String,
        mint: @escaping @Sendable (AttachCapabilityScope, TimeInterval) throws -> SessionTokenStore.MintedToken
    ) async throws -> (grant: Grant, capability: SessionTokenStore.MintedToken) {
        let result = try await admit(req, principal: principal, local: false, mintCapability: mint)
        guard let capability = result.capability else {
            grantRevokedHook.invoke(result.grant.id)
            throw Failure.badRequest("capability token was not minted")
        }
        return (result.grant, capability)
    }

    /// Owner grants are created only from this machine's own UI (the menu bar grant row) or by
    /// redeeming a locally generated one-time pairing code over direct `:8444` `/attach`. The
    /// presence check runs before any mint, dial, table insert, or pairing code issuance.
    @discardableResult
    public func createOwner(_ req: Request, principal: String) async throws -> Grant {
        try await admit(req, principal: principal, local: true).grant
    }

    /// Generates a memory-only, single-use pairing code after passing local owner presence check (#332).
    public func createOwnerPairingCode(ttl: TimeInterval,
                                       sessionHint: String? = nil,
                                       expectedPrincipal: String? = nil,
                                       codeTTL: TimeInterval = AttachManager.defaultPairingCodeTTL) async throws -> PairingCode {
        guard ttl > 0, ttl <= Self.ownerGrantMaxSeconds else {
            throw Failure.badRequest("ttl_secs must be 1...\(Int(Self.ownerGrantMaxSeconds))")
        }
        guard codeTTL > 0 else {
            throw Failure.badRequest("pairing code ttl must be positive")
        }
        let hint = sessionHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedHint = (hint?.isEmpty == false) ? hint : nil
        if let normalizedHint {
            guard normalizedHint.count <= 32,
                  normalizedHint.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }) else {
                throw Failure.badRequest("session must match [a-z0-9-]{1,32}")
            }
        }
        let normalizedPeer: String?
        if let rawPeer = expectedPrincipal {
            let trimmed = rawPeer.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw Failure.badRequest("expected_principal must not be empty")
            }
            normalizedPeer = trimmed
        } else {
            normalizedPeer = nil
        }
        let outcome = await ownerGate.authorize(
            reason: normalizedHint.map { "Create one-time owner pairing code for session \($0)" }
                ?? "Create a one-time owner pairing code for this Mac")
        guard outcome == .allowed else { throw Failure.notAuthorized(outcome) }

        let now = clock()
        sweepExpiredPairingCodes(now: now)
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw Failure.badRequest("failed to generate pairing code")
        }
        let token = "oabp_" + bytes.map { String(format: "%02x", $0) }.joined()
        let entry = PairingCode(code: token, ttl: ttl, sessionHint: normalizedHint,
                                expectedPrincipal: normalizedPeer,
                                expiresAt: now.addingTimeInterval(codeTTL))
        pairingCodes[token] = entry
        log("owner pairing code created (expires in \(Int(codeTTL))s, grant ttl \(Int(ttl))s\(normalizedHint.map { ", session=\($0)" } ?? "")\(normalizedPeer.map { ", peer=\($0)" } ?? ""))")
        return entry
    }

    /// Redeems a one-time pairing code over a verified direct tailnet `/attach` request (#332).
    /// `sessionHint` is a correctness and anti-misdelivery check, not an authentication secret.
    /// Pre-grant validation failures (such as session hint mismatch, invalid runtime/TTL, or
    /// failed mint) do not consume the code; it is only removed once the grant is created (#364).
    /// Concurrent redemptions of the same code are serialized via `inFlightPairingCodes` so a
    /// single-use code cannot be redeemed twice across actor suspension points.
    @discardableResult
    public func redeemOwnerPairingCode(_ code: String, request req: Request, principal: String) async throws -> Grant {
        try await redeemOwnerPairingCodeInner(code, request: req, principal: principal, mintCapability: nil).grant
    }

    public func redeemOwnerPairingCodeWithCapability(
        _ code: String,
        request req: Request,
        principal: String,
        mint: @escaping @Sendable (AttachCapabilityScope, TimeInterval) throws -> SessionTokenStore.MintedToken
    ) async throws -> (grant: Grant, capability: SessionTokenStore.MintedToken) {
        let result = try await redeemOwnerPairingCodeInner(code, request: req, principal: principal, mintCapability: mint)
        guard let capability = result.capability else {
            grantRevokedHook.invoke(result.grant.id)
            throw Failure.badRequest("capability token was not minted")
        }
        return (result.grant, capability)
    }

    private func redeemOwnerPairingCodeInner(
        _ code: String,
        request req: Request,
        principal: String,
        mintCapability: (@Sendable (AttachCapabilityScope, TimeInterval) throws -> SessionTokenStore.MintedToken)?
    ) async throws -> (grant: Grant, capability: SessionTokenStore.MintedToken?) {
        let now = clock()
        sweepExpiredPairingCodes(now: now)
        guard !code.isEmpty,
              !inFlightPairingCodes.contains(code),
              let entry = pairingCodes[code],
              entry.expiresAt > now else {
            throw Failure.pairingCodeInvalid
        }
        if let expected = entry.expectedPrincipal, principal != expected {
            throw Failure.pairingRedeemerMismatch
        }
        if let hint = entry.sessionHint, req.session != hint {
            throw Failure.badRequest("session does not match pairing code")
        }
        let effectiveTTL = min(req.ttl, entry.ttl)
        let ownerReq = Request(runtime: req.runtime, session: req.session, profile: .owner,
                               ttl: effectiveTTL, secret: req.secret, adminCredential: req.adminCredential,
                               requestedProfile: ToolProfile.owner.rawValue,
                               computerId: req.computerId, legacySlot: req.legacySlot)
        inFlightPairingCodes.insert(code)
        defer { inFlightPairingCodes.remove(code) }
        let result = try await admit(ownerReq, principal: principal, local: true, presenceAlreadyVerified: true, mintCapability: mintCapability)
        pairingCodes.removeValue(forKey: code)
        return result
    }

    private func sweepExpiredPairingCodes(now: Date) {
        pairingCodes = pairingCodes.filter { $0.value.expiresAt > now }
    }

    private func admit(
        _ req: Request,
        principal: String,
        local: Bool,
        presenceAlreadyVerified: Bool = false,
        mintCapability: (@Sendable (AttachCapabilityScope, TimeInterval) throws -> SessionTokenStore.MintedToken)? = nil
    ) async throws -> (grant: Grant, capability: SessionTokenStore.MintedToken?) {
        // One source of truth: the caller supplies the raw runtime string, and
        // `admit` parses it once here so validation, minting, dialing and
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
        // Owner grants never come in over HTTP: refused before TTL/presence/mint.
        guard profile != .owner || local else { throw Failure.ownerLocalOnly }
        // 365 days applies strictly to memory-only locally present owner grants; all other grants
        // remain subject to the daemon's LeaseCap ceiling (--max-lease, default 24 h; ownerMaxSecs = 30 d).
        let cap: TimeInterval
        if local && profile == .owner {
            cap = Self.ownerGrantMaxSeconds
            guard req.ttl > 0, req.ttl <= cap else {
                throw Failure.badRequest("ttl_secs must be 1...\(Int(cap))")
            }
        } else {
            cap = LeaseCap.ceiling(for: profile, daemon: maxLease)
            guard req.ttl > 0, req.ttl <= cap else {
                throw Failure.ttlTooLong(max: Int(cap), profile: profile)
            }
        }
        if req.computerId != nil && req.legacySlot {
            throw Failure.badRequest("provide at most one of computer_id or legacy_slot")
        }
        if let cid = req.computerId {
            guard ComputerIdentity.isValid(cid) else {
                throw Failure.badRequest("computer_id must match [a-zA-Z0-9_-]{1,64} without __")
            }
        }
        // The id exists before the mint, so an owner's pending row can be found by a revoke that runs during it.
        let id = UUID().uuidString.lowercased()
        let secret: String
        let grantComputerId: String?
        var expiresAt = clock().addingTimeInterval(req.ttl)
        do {
            switch (req.secret, req.adminCredential) {
            case (let s?, nil) where !s.isEmpty:
                try Self.validateRuntimeShape(req.runtime)
                if let cid = req.computerId {
                    grantComputerId = cid
                } else if req.legacySlot {
                    grantComputerId = nil
                } else {
                    throw Failure.badRequest("secret-only /attach requires computer_id or legacy_slot: true")
                }
                try await requireOwnerAuthorization(req, runtimeURL: runtimeURL, profile: profile,
                                                    presenceAlreadyVerified: presenceAlreadyVerified)
                reserveOwnerRow(id, profile: profile, session: req.session, expiresAt: expiresAt)
                secret = s
            case (nil, let cred?) where !cred.isEmpty:
                if profile == .owner {
                    try await validateOwnerRuntime(runtimeURL)
                }
                try Self.validateMintInputs(
                    runtime: req.runtime,
                    session: req.session,
                    credential: cred)
                try await requireOwnerAuthorization(req, runtimeURL: runtimeURL, profile: profile,
                                                    presenceAlreadyVerified: presenceAlreadyVerified,
                                                    runtimeAlreadyValidated: true)
                reserveOwnerRow(id, profile: profile, session: req.session, expiresAt: expiresAt)
                let reqCid: String? = req.legacySlot ? nil : (req.computerId ?? self.computerId)
                let minted: MintResult
                do {
                    minted = try await mintSlot(runtimeURL, req.session, cred, req.ttl, reqCid)
                } catch let f as Failure {
                    throw f
                } catch {
                    // Transport failure toward the runtime (unreachable, ATS, TLS…) is the
                    // runtime's side of the fence as far as the caller is concerned: 502.
                    throw Failure.mintTransportFailed(TransportFailureKind.classify(error))
                }
                grantComputerId = try Self.bindMintSlot(
                    session: req.session,
                    requestedComputerId: reqCid,
                    legacySlot: req.legacySlot,
                    mintComputerId: minted.computerId,
                    mintAttach: minted.attach
                )
                secret = minted.secret
                // The runtime's TTL wins; ours is a request, theirs is the grant.
                expiresAt = min(expiresAt, clock().addingTimeInterval(minted.expiresIn))
            default:
                throw Failure.badRequest("provide exactly one of secret or admin_credential")
            }
        } catch {
            // The gate, the mint or the request failed: a pending row reserved for this id goes too.
            ownerTable.remove(id)
            throw error
        }
        // Atomically pre-mint the scoped capability token BEFORE replacing any incumbent grant,
        // committing to the owner table, persisting, or starting the dial loop (PR #418 R2 F9).
        var mintedCapability: SessionTokenStore.MintedToken?
        if let mintCapability {
            let scope = AttachCapabilityScope(
                session: req.session,
                grantId: id,
                profile: profile,
                runtime: runtimeURL.absoluteString
            )
            let remaining = expiresAt.timeIntervalSince(clock())
            guard remaining > 0 else {
                ownerTable.remove(id)
                throw SessionTokenStore.MintError.expiredCapability
            }
            do {
                mintedCapability = try mintCapability(scope, remaining)
            } catch {
                ownerTable.remove(id)
                throw error
            }
        }
        // Replace any grant for the same target. This runs before the commit: a suspension after the commit would
        // let a revoke miss the grant, which is not registered until startClient.
        for (oldID, g) in grants where g.runtime == runtimeURL && g.session == req.session {
            await revoke(oldID, reason: "replaced by a new grant")
        }
        if profile == .owner {
            // Bind the secret to the pending row. Nil means a revoke removed the row during the mint: the secret is
            // dropped here, and nothing is started or persisted.
            guard ownerTable.commit(id, secret: secret, expiresAt: expiresAt, now: clock()) != nil else {
                grantRevokedHook.invoke(id)
                throw Failure.revokedDuringCreate
            }
        }

        let now = clock()
        let grant = Grant(id: id, runtime: runtimeURL, session: req.session, computerId: grantComputerId,
                          profile: profile, requestedProfile: resolved.requested, warning: resolved.warning,
                          principal: principal, createdAt: now, expiresAt: expiresAt, state: .idle)
        if expiresAt.timeIntervalSince(now) > TimeInterval(LeaseCap.defaultSecs) {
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
        if profile == .owner {
            notifier.ownerGrantEvent("created", principal: principal, profile: profile.rawValue,
                                     session: req.session, runtimeHost: runtimeURL.host ?? "?")
        }
        return (started, mintedCapability)
    }

    /// Owner creation, first half: a pending row with no secret yet, so a revoke during the mint can find it.
    /// Observe grants have no row.
    private func reserveOwnerRow(_ id: String, profile: ToolProfile, session: String, expiresAt: Date) {
        guard profile == .owner else { return }
        ownerTable.insert(OwnerTable.Row(id: id, session: session, secret: "", expiresAt: expiresAt))
    }

    /// Owner grants pass the runtime allow-list (literal or verified tailnet peer), then one presence
    /// check (unless already verified when issuing a pairing code), before anything is minted, dialled or persisted.
    private func requireOwnerAuthorization(_ req: Request, runtimeURL: URL, profile: ToolProfile,
                                           presenceAlreadyVerified: Bool = false,
                                           runtimeAlreadyValidated: Bool = false) async throws {
        guard profile == .owner else { return }
        if !runtimeAlreadyValidated {
            try await validateOwnerRuntime(runtimeURL)
        }
        if presenceAlreadyVerified { return }
        let outcome = await ownerGate.authorize(reason: "Grant owner control of this Mac to session \(req.session)")
        guard outcome == .allowed else { throw Failure.notAuthorized(outcome) }
    }

    private func validateOwnerRuntime(_ runtimeURL: URL) async throws {
        guard let parsed = OwnerRuntimePolicy.parseWSSRuntime(runtimeURL.absoluteString) else {
            throw Failure.badRequest(OwnerRuntimePolicy.refusalMessage)
        }
        if parsed.isLiteralAllowed { return }
        let verified = await tailnetHostVerifier(parsed.host)
        guard verified else {
            throw Failure.badRequest(OwnerRuntimePolicy.refusalMessage)
        }
    }

    /// Default verifier for MagicDNS / tailnet hostnames: checks `tailscale status --json`
    /// for `Self.DNSName` or any `Peer[*].DNSName` matching `host`. Fails closed if CLI/status fails.
    public static let defaultTailnetHostVerifier: TailnetHostVerifier = { host in
        guard let cli = FirstRunSetup.tailscaleCandidates().first else { return false }
        let normalized = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !normalized.isEmpty else { return false }
        let res = await Task.detached(priority: .utility) {
            FirstRunSetup.systemTailscaleCommandRunner(cli, FirstRunSetup.tailscaleFullStatusArguments, 2.0)
        }.value
        guard case .finished(let data, let status) = res, status == 0,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        func dnsMatches(_ entry: [String: Any]?) -> Bool {
            guard let dns = entry?["DNSName"] as? String else { return false }
            return dns.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == normalized
        }
        if dnsMatches(root["Self"] as? [String: Any]) { return true }
        if let peers = root["Peer"] as? [String: Any] {
            for (_, value) in peers {
                if dnsMatches(value as? [String: Any]) { return true }
            }
        }
        return false
    }

    /// Register `grant` and start dialling. Shared by `create` and `resume`.
    @discardableResult
    private func startClient(_ grant: Grant, secret: String) async -> Grant {
        let id = grant.id
        let instructions = Self.grantInstructions(profile: grant.profile, base: baseServer.instructions)
        let scoped = baseServer.scoped(to: grant.profile, instructions: instructions)
        var config = ReverseAttachClient.Config(runtime: grant.runtime, session: grant.session, secret: secret,
                                                profile: grant.profile, deadline: grant.expiresAt,
                                                computerId: grant.computerId)
        config.now = clock
        if grant.profile == .owner {
            config.owner = .init(table: ownerTable, id: id)
        }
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

    /// Revoke, in this order. The owner row is removed under the table lock first, so a
    /// reconnect that takes the lock afterwards finds nothing, and a mint still running for `id` finds nothing when it
    /// commits. Only then do we drop the grant and close its socket and calls, which the lock does not cover.
    public func revoke(_ id: String, reason: String = "revoked") async {
        let ownerRow = ownerTable.remove(id)
        grantRevokedHook.invoke(id)
        if ownerRow != nil, let hook = afterOwnerRowRemoved { hook(id) }
        guard let g = grants.removeValue(forKey: id) else {
            if ownerRow != nil { log("grant \(id.prefix(8)) \(reason) before it was attached") }
            return
        }
        secrets.removeValue(forKey: id)
        if let c = clients.removeValue(forKey: id) { await c.cancel() }
        log("grant \(id.prefix(8)) \(reason) (\(g.session))")
        persist()
    }

    /// Test seam. The hook runs inside `revoke`, after an owner row is removed and before the socket is closed.
    func setAfterOwnerRowRemoved(_ hook: (@Sendable (String) -> Void)?) {
        afterOwnerRowRemoved = hook
    }

    /// Live client objects. Tests use it to show that a dial was or was not started.
    var clientCount: Int { clients.count }

    /// Drop grants whose client has reached a terminal state or whose deadline
    /// passed. Called from the HTTP layer opportunistically; nothing depends on it.
    public func sweep() async {
        let now = clock()   // one sample and the table's rule (expired at now >= expiresAt) for both passes
        for (id, g) in grants {
            // An ended grant goes through the revoke path too: the owner row is removed under
            // the table lock, so its minted secret does not outlive the grant and a later DELETE finds no row.
            if case .ended = g.state { await revoke(id, reason: "ended"); continue }
            if !(now < g.expiresAt) { await revoke(id, reason: "expired") }
        }
        // Rows with no grant left (a pending row, a replaced target) are dropped once past their deadline.
        ownerTable.sweep(now: now)
    }

    func update(_ id: String, state: ReverseAttachClient.State) async {
        let effectiveState: ReverseAttachClient.State
        if let c = clients[id] {
            let snap = await c.snapshot()
            guard clients[id] === c else { return }
            if case .ended = state {
                effectiveState = state
            } else {
                effectiveState = snap.state
            }
            grants[id]?.state = effectiveState
            grants[id]?.reconnectAttempts = snap.reconnectAttempts
            grants[id]?.lastConnectedAt = snap.lastConnectedAt
        } else {
            grants[id]?.state = state
            effectiveState = state
        }
        if case .ended = effectiveState {
            // an ended owner grant is retired through the revoke path at once, so its row and
            // minted secret do not wait for a sweep.
            if let g = grants[id], g.profile == .owner { await revoke(id, reason: "ended"); return }
            // Revoke observe-grant capability tokens immediately on terminal transition rather
            // than waiting for the periodic sweep (matching owner grants and Linux set_ended, #456).
            grantRevokedHook.invoke(id)
            // A terminal grant must not be resumed after a restart.
            persist()
        }
    }

    /// Write the live grants (not ended, not expired) to the store, if any.
    private func persist() {
        guard let store else { return }
        let now = clock()
        let live: [PersistedGrant] = grants.values.compactMap { g in
            if case .ended = g.state { return nil }
            // Owner grants are memory-only: they never reach the store.
            guard g.profile != .owner, g.expiresAt > now, let secret = secrets[g.id] else { return nil }
            return PersistedGrant(id: g.id, runtime: g.runtime, session: g.session, profile: g.profile.rawValue,
                                  principal: g.principal, createdAt: g.createdAt, expiresAt: g.expiresAt,
                                  secret: secret, requestedProfile: g.requestedProfile, computerId: g.computerId)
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

    /// Validate the raw runtime string shape for every grant (both pre-minted secret
    /// and admin-credential paths) so malformed authorities never reach `attachURL`.
    @discardableResult
    static func validateRuntimeShape(_ runtime: String) throws -> String? {
        let schemeBytes: Int
        if runtime.utf8.starts(with: "wss://".utf8) {
            schemeBytes = 6
        } else if runtime.utf8.starts(with: "ws://".utf8) {
            schemeBytes = 5
        } else {
            throw Failure.badRequest("unsupported runtime scheme for mint: use ws:// or wss://")
        }
        var rest = String(decoding: runtime.utf8.dropFirst(schemeBytes), as: UTF8.self)
        while rest.unicodeScalars.last == "/" { rest.unicodeScalars.removeLast() }

        let hasBadChar = { (s: String) in
            s.unicodeScalars.contains { scalar in
                scalar.properties.isWhitespace
                    || scalar.properties.generalCategory == .control
                    || Self.isMintForbidden(scalar)
            }
        }
        let hostPart = String(rest.unicodeScalars.prefix(while: { $0 != "/" }))
        let decoded = percentDecode(rest)
        let decodedIsBad = decoded.map { d in
            d.unicodeScalars.contains { scalar in
                scalar.properties.generalCategory == .control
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
        return decoded
    }

    /// The admin-credential path's local validation, mirroring Linux `mint_inner`.
    /// It runs before any request or persistence, because the runtime and session
    /// are stored and shown by the grant list. The raw runtime string is required:
    /// `URL` normalizes escapes and can move authority text into userinfo.
    static func validateMintInputs(runtime: String, session: String, credential: String) throws {
        let decoded = try validateRuntimeShape(runtime)
        guard !credential.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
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
        computerId: String? = nil,
        idleTimeout: TimeInterval = mintIdleTimeout
    ) -> URLRequest? {
        guard var c = URLComponents(url: runtime, resolvingAgainstBaseURL: false) else {
            return nil
        }
        c.scheme = (c.scheme?.lowercased() == "wss") ? "https" : "http"
        var base = c.percentEncodedPath
        while base.unicodeScalars.last == "/" { base.unicodeScalars.removeLast() }
        c.percentEncodedPath = base + "/admin/sessions/\(session)/tools-attach"
        var payload: [String: JSONValue] = [
            "ttl_secs": .number(ttl.rounded(.down)),
        ]
        if let computerId, !computerId.isEmpty {
            payload["computer_id"] = .string(computerId)
        }
        guard let url = c.url,
              let body = try? JSONCoding.encoder.encode(JSONValue.object(payload)) else {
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
        computerId: String? = nil,
        idleTimeout: TimeInterval = mintIdleTimeout,
        totalTimeout: TimeInterval = mintTotalTimeout
    ) async throws -> (secret: String, expiresIn: TimeInterval) {
        let res = try await mintAtRuntimeWithSlot(
            runtime: runtime,
            session: session,
            credential: credential,
            ttl: ttl,
            computerId: computerId,
            idleTimeout: idleTimeout,
            totalTimeout: totalTimeout
        )
        return (res.secret, res.expiresIn)
    }

    static func mintAtRuntimeWithSlot(
        runtime: URL,
        session: String,
        credential: String,
        ttl: TimeInterval,
        computerId: String? = nil,
        idleTimeout: TimeInterval = mintIdleTimeout,
        totalTimeout: TimeInterval = mintTotalTimeout
    ) async throws -> MintResult {
        guard let req = runtimeMintRequest(
            runtime: runtime,
            session: session,
            credential: credential,
            ttl: ttl,
            computerId: computerId,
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
        if (200...299).contains(status) && status != 201 {
            throw Failure.mintResponseInvalid("mint response unexpected HTTP \(status); expected 201")
        }
        guard status == 201 || status == 400 else {
            throw Failure.mintFailed(status: status)
        }
        if status == 400 {
            // Best-effort read for `max_ttl_secs`; an oversized or unreadable 400 body still
            // throws `.mintFailed(status: 400)` so the status hint survives.
            var data = Data()
            var exceeded = false
            do {
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > AttachManager.mintMaxBody {
                        exceeded = true
                        break
                    }
                }
            } catch {
                exceeded = true
            }
            if !exceeded, let cap = runtimeCap(from: data), TimeInterval(cap) < ttl {
                throw Failure.runtimeTTLCap(max: cap)
            }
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
        completed = true
        return try parseMintResponseWithSlot(status: status, data: data, credential: credential, requestedTTL: ttl)
    }

    /// Pure parser for a 2xx mint response, shared with the conformance vectors.
    static func parseMintResponse(
        status: Int,
        data: Data,
        credential: String,
        requestedTTL: TimeInterval
    ) throws -> (secret: String, expiresIn: TimeInterval) {
        let res = try parseMintResponseWithSlot(status: status, data: data, credential: credential, requestedTTL: requestedTTL)
        return (res.secret, res.expiresIn)
    }

    /// Parses a 201 mint response including optional `computer_id` and `attach` slot metadata (#384).
    static func parseMintResponseWithSlot(
        status: Int,
        data: Data,
        credential: String,
        requestedTTL: TimeInterval
    ) throws -> MintResult {
        guard status == 201 else {
            throw Failure.mintResponseInvalid("mint response unexpected HTTP \(status); expected 201")
        }
        guard let body = try? JSONCoding.decoder.decode(JSONValue.self, from: data),
              let secret = body["secret"]?.stringValue else {
            throw Failure.mintResponseInvalid("mint response was not a valid JSON object with a secret")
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
        let respComputerId = body["computer_id"]?.stringValue
        let respAttach = body["attach"]?.stringValue
        return MintResult(
            secret: secret,
            expiresIn: grantedLease(from: body, requested: requestedTTL),
            computerId: respComputerId,
            attach: respAttach
        )
    }

    /// Verifies and binds the `(session, computer_id)` slot returned by a 201 mint response (#384).
    /// Fails closed on malformed `attach`/`computer_id`, slot mismatch, or an unrequested legacy omission.
    static func bindMintSlot(
        session: String,
        requestedComputerId: String?,
        legacySlot: Bool,
        mintComputerId: String?,
        mintAttach: String?
    ) throws -> String? {
        var attachSlot: String? = nil
        if let rawAttach = mintAttach {
            guard rawAttach.hasPrefix("/tools/attach/"),
                  !rawAttach.contains("?"), !rawAttach.contains("#"), !rawAttach.contains("\\"),
                  !rawAttach.unicodeScalars.contains(where: {
                      $0.properties.generalCategory == .control || $0.properties.isWhitespace
                  }) else {
                throw Failure.mintResponseInvalid("mint response returned an invalid attach path; refused")
            }
            let suffix = String(rawAttach.dropFirst("/tools/attach/".count))
            let parts = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            switch parts.count {
            case 1 where parts[0] == session:
                attachSlot = nil
            case 2 where parts[0] == session && ComputerIdentity.isValid(parts[1]):
                attachSlot = parts[1]
            default:
                throw Failure.mintResponseInvalid("mint response returned an invalid attach path; refused")
            }
        }
        if let cid = mintComputerId {
            guard ComputerIdentity.isValid(cid) else {
                throw Failure.mintResponseInvalid("mint response returned an invalid computer_id; refused")
            }
            if let attachSlot, attachSlot != cid {
                throw Failure.mintResponseInvalid("mint response computer_id did not match attach path; refused")
            }
        }
        let boundSlot = mintComputerId ?? attachSlot
        if let reqCid = requestedComputerId {
            guard let slot = boundSlot else {
                if legacySlot { return nil }
                throw Failure.mintResponseInvalid(
                    "mint response omitted computer_id and attach; pass legacy_slot: true for legacy runtimes")
            }
            guard slot == reqCid else {
                throw Failure.mintResponseInvalid(
                    "mint response computer_id did not match requested computer_id; refused")
            }
            return slot
        } else {
            return boundSlot
        }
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
        if let computerId { o["computer_id"] = .string(computerId) }
        if let warning { o["warning"] = .string(warning) }
        if reconnectAttempts > 0 { o["reconnect_attempts"] = .number(Double(reconnectAttempts)) }
        if let lastConnectedAt {
            o["last_connected_at"] = .string(ISO8601DateFormatter().string(from: lastConnectedAt))
        }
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
