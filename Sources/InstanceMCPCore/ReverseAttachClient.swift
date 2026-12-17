import Foundation

/// When the peer last proved it was alive. The receive loop and the keepalive's
/// pong handler write it, and the dead-peer watch reads it.
final class PeerClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Date
    init(_ now: Date) { last = now }
    func heard(at now: Date) { lock.lock(); last = now; lock.unlock() }
    var lastHeard: Date { lock.lock(); defer { lock.unlock() }; return last }
}

/// Which dial may still take effect. Each dial takes a new value, and `cancel`
/// supersedes every value taken so far, so a dial started before a cancel cannot
/// attach after it.
struct DialGeneration: Equatable {
    private(set) var current = 0
    mutating func next() -> Int { current += 1; return current }
    mutating func supersede() { current += 1 }
    func accepts(_ generation: Int) -> Bool { generation == current }
}

/// The Mac's half of reverse attach: dial an `openab-pty` runtime's
/// `GET /tools/attach/{session}`, then act as the MCP **server** on that socket
/// with a per-grant tool profile. Contract: openab-pty `CLIENT-CONTRACT.md` §9.2.
///
/// The runtime is the MCP client here — it sends `initialize` first, then relays
/// the CLI's `tools/list` / `tools/call` with its own integer ids. We answer each
/// frame with the same id: one frame in, one frame out, no server-initiated
/// messages.
///
/// Liveness: the runtime pings every 20 s and drops a Mac that stays silent for
/// more than three intervals. `URLSessionWebSocketTask` only answers a ping while
/// a `receive()` is outstanding, so a `receive()` is **always** outstanding: each
/// frame is answered in its own task, replies go out through one writer task, and
/// a slow tool call no longer silences the socket. Calls also run concurrently
/// (the runtime allows many in flight). When a socket ends, for any reason, the
/// calls it still has running are cancelled, and `exec` kills its process group.
/// As a second safeguard we send our own ping every `keepaliveInterval` while
/// attached; any inbound frame counts as alive on the runtime side. If the
/// runtime stays silent for `deadPeerAfter` (60 s by default), we close the
/// socket and redial with a jittered backoff, so a half-open TCP path cannot
/// hold an attach forever.
///
/// Retry ownership is ours (the pod cannot reach us). Close codes decide:
///
/// | code | meaning (§9.2) | we |
/// |---|---|---|
/// | 4001 | grant TTL elapsed | stop |
/// | 4002 | replaced by a newer attach | stop |
/// | 4004 | session ended | stop |
/// | 4006 | runtime replaced | redial with backoff while the grant is valid |
/// | 4010 | grant revoked | stop |
/// | 4011 | liveness: we were silent past the runtime's ping budget | redial with backoff while the grant is valid |
/// | 1000 / error | dropped | redial with backoff while the grant is valid |
///
/// A connection that stayed up for `stableAfter` resets the backoff, so a drop
/// after a long attach redials in about a second.
///
/// A `401` on the handshake means the verifier is gone (expired, revoked, or the
/// pod was replaced): stop and report it, there is nothing to wait for.
///
/// The same client also dials an openab-sb switchboard's `GET /vm/attach`
/// (`Kind.switchboard`, openab-sb `docs/SOUTHBOUND-CONTRACT.md`). The socket
/// carries the same plain MCP; only the URL, the lifetime and the close codes
/// differ:
///
/// | code | meaning (southbound §5) | we |
/// |---|---|---|
/// | 4002 | replaced by another daemon with the same secret | stop |
/// | 4003 | the operator revoked or rotated the secret | stop |
/// | 4005 / 1001 / 1000 / error | handshake failed, restart, drop | redial with backoff |
/// | `401`/`403` on upgrade | wrong secret | retry at most every 5 minutes |
///
/// A switchboard secret is long-lived, so there is no deadline; the secret file
/// is re-read on every dial so a rotated secret heals at the next retry.
public actor ReverseAttachClient {
    public enum Kind: Equatable, Sendable {
        /// openab-pty `GET /tools/attach/{session}`, CLIENT-CONTRACT §9.2.
        case openabPty
        /// openab-sb `GET /vm/attach`, SOUTHBOUND-CONTRACT.
        case switchboard
    }

    public enum Terminal: Equatable, Sendable {
        case grantExpired            // 4001
        case replaced                // 4002
        case sessionEnded            // 4004
        case revoked                 // 4010
        case secretRevoked           // 4003 from a switchboard
        case handshakeRejected(Int)  // HTTP status on upgrade, typically 401
        case cancelled
        case deadline                // our own grant deadline passed while redialling
    }

    public enum State: Equatable, Sendable {
        case idle
        case dialing
        case attached
        case waitingToRedial(seconds: Double)
        case ended(Terminal)
    }

    public struct Config: Sendable {
        /// `ws://` or `wss://` base of the runtime, e.g. `ws://100.64.0.2:8090`.
        public var runtime: URL
        public var session: String
        public var secret: String
        public var profile: ToolProfile
        /// When the grant we hold expires, as we understand it. Redialling stops here.
        public var deadline: Date
        public var initialBackoff: TimeInterval = 1
        public var maxBackoff: TimeInterval = 30
        public var kind: Kind = .openabPty
        /// When set, the secret is re-read from here on every dial (falling back
        /// to `secret` if the file cannot be read).
        public var secretFile: URL? = nil
        /// How long to wait after a credential refusal before trying again.
        public var credentialRetry: TimeInterval = 300
        /// A connection that stayed up this long resets the backoff.
        public var stableAfter: TimeInterval = 60
        /// How often we ping the peer while attached, below the runtime's 20 s
        /// ping interval. 0 turns our own pings off (tests).
        public var keepaliveInterval: TimeInterval = 15
        /// Silence past this, since the peer last proved it was alive (a frame, or
        /// a pong to our own ping), closes the socket and redials. Three of the
        /// runtime's 20 s ping intervals: the budget the runtime gives us.
        public var deadPeerAfter: TimeInterval = 60
        /// Owner grants only: the owner row every dial must bind before it may attach.
        /// nil for observe grants and switchboard dials.
        public var owner: OwnerLink? = nil
        /// Stable `computer_id` routing label for `/tools/attach/{session}/{computer_id}` (#384, #389).
        /// When nil/empty, `attachURL` uses the legacy `/tools/attach/{session}` route.
        public var computerId: String? = nil
        /// The clock for deadline and owner-binding checks. Tests pass a fake one.
        public var now: @Sendable () -> Date = { Date() }

        /// The owner row a dial is bound to. Each dial, including each jittered redial, calls `OwnerTable.bind`.
        public struct OwnerLink: Sendable {
            public let table: OwnerTable
            public let id: String

            public init(table: OwnerTable, id: String) {
                self.table = table
                self.id = id
            }
        }

        public init(runtime: URL, session: String, secret: String, profile: ToolProfile, deadline: Date,
                    computerId: String? = nil) {
            self.runtime = runtime; self.session = session; self.secret = secret
            self.profile = profile; self.deadline = deadline
            self.computerId = computerId
        }

        /// A switchboard dial: `url` is the full `…/vm/attach` URL, used as-is.
        public static func switchboard(url: URL, secret: String, secretFile: URL? = nil,
                                       profile: ToolProfile) -> Config {
            var c = Config(runtime: url, session: "switchboard", secret: secret, profile: profile,
                           deadline: .distantFuture)
            c.kind = .switchboard
            c.secretFile = secretFile
            c.maxBackoff = 60
            return c
        }

        public var attachURL: URL {
            if kind == .switchboard { return runtime }
            guard var c = URLComponents(url: runtime, resolvingAgainstBaseURL: false) else {
                return runtime
            }
            var base = c.percentEncodedPath
            while base.unicodeScalars.last == "/" { base.unicodeScalars.removeLast() }
            if let computerId, !computerId.isEmpty {
                guard ComputerIdentity.isValid(computerId) else {
                    return runtime
                }
                c.percentEncodedPath = base + "/tools/attach/" + session + "/" + computerId
            } else {
                c.percentEncodedPath = base + "/tools/attach/" + session
            }
            return c.url ?? runtime
        }
    }

    /// Pure function of a close code / handshake outcome → what to do. Kept
    /// separate from the socket so the policy in §9.2 is unit-testable.
    public enum Disposition: Equatable, Sendable {
        case stop(Terminal)
        case redial
        /// The credential was refused; only an operator can fix it. Retry slowly.
        case waitForCredentials
    }

    public static func disposition(closeCode: Int, kind: Kind = .openabPty) -> Disposition {
        if kind == .switchboard {
            switch closeCode {
            case 4002: return .stop(.replaced)
            case 4003: return .stop(.secretRevoked)
            default:   return .redial            // 4005, 1001, 1000, 1006, anything else
            }
        }
        switch closeCode {
        case 4001: return .stop(.grantExpired)
        case 4002: return .stop(.replaced)
        case 4004: return .stop(.sessionEnded)
        case 4010: return .stop(.revoked)
        case 4011: return .redial            // liveness: silent past the ping budget (openab-pty#86)
        default:   return .redial            // 1000, 1006, 4006, anything else
        }
    }

    public static func disposition(handshakeStatus: Int, kind: Kind = .openabPty) -> Disposition {
        if kind == .switchboard {
            switch handshakeStatus {
            case 401, 403: return .waitForCredentials
            default:       return .redial      // switchboard down, restarting, or behind a proxy error
            }
        }
        switch handshakeStatus {
        case 200..<300, 101: return .redial // not a rejection; caller should not be here
        case 429, 500..<600: return .redial // throttled or the runtime is unwell; wait
        default:             return .stop(.handshakeRejected(handshakeStatus))
        }
    }

    /// The last close or handshake failure of this client, for the menu. Set on
    /// every failed dial; never cleared by a successful one.
    public struct CloseRecord: Equatable, Sendable {
        /// The WebSocket close code, nil when the socket ended without one.
        public let code: Int?
        /// The HTTP status of a rejected upgrade, nil otherwise.
        public let handshakeStatus: Int?
        public let at: Date
    }

    public private(set) var state: State = .idle
    public private(set) var lastClose: CloseRecord?
    public let config: Config
    private let server: MCPServer
    private let log: @Sendable (String) -> Void
    private var task: URLSessionWebSocketTask?
    private var activeSession: URLSession?
    private var runLoopTask: Task<Void, Never>?
    private let onStateChange: @Sendable (State) -> Void
    /// Frames answered on the current socket; surfaced for status.
    public private(set) var callsServed: Int = 0
    public private(set) var attachedSince: Date?
    public private(set) var reconnectAttempts: Int = 0
    public private(set) var lastConnectedAt: Date?
    /// Calls still running, so our own cancellation can reach them.
    private var inflight: [UUID: Task<Void, Never>] = [:]
    private var onDroppedReply: (@Sendable () -> Void)?
    private var generation = DialGeneration()

    /// `server` should already be `scoped(to: config.profile)`; this type does
    /// not re-scope so a caller can pass a pre-built, instruction-tailored server.
    public init(config: Config, server: MCPServer,
                onStateChange: @escaping @Sendable (State) -> Void = { _ in },
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.config = config; self.server = server; self.onStateChange = onStateChange; self.log = log
    }

    // MARK: lifecycle

    public func start() {
        guard runLoopTask == nil else { return }
        runLoopTask = Task { [weak self] in await self?.run() }
    }

    public func cancel() {
        let wasActive: Bool
        switch state {
        case .idle, .ended: wasActive = false
        default: wasActive = true
        }
        runLoopTask?.cancel()
        runLoopTask = nil
        generation.supersede()
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        activeSession?.invalidateAndCancel()
        activeSession = nil
        attachedSince = nil
        callsServed = 0
        // Directly, not via the receive loop: during a redial backoff there is
        // no loop left to do it.
        cancelInflight()
        if wasActive {
            log("attach \(config.session): shutting down; stopping reconnect loop")
        }
        set(.ended(.cancelled))
    }

    private func set(_ s: State) {
        if case .ended = state { return }   // terminal is sticky
        state = s
        onStateChange(s)
    }

    /// Upper bound on any scheduled redial delay or parsed `Retry-After` (365 days).
    static let maxRedialDelaySeconds: TimeInterval = 365 * 24 * 3600

    static func formatDelay(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return seconds < 0 ? "0.0s" : "inf" }
        let nonNegative = max(0, seconds)
        if nonNegative < 10 {
            return String(format: "%.1fs", nonNegative)
        }
        let rounded = nonNegative.rounded()
        if rounded >= Double(Int.max) {
            return String(format: "%.0fs", rounded)
        }
        return "\(Int(rounded))s"
    }

    private struct DialOutcome {
        let disposition: Disposition
        let attachedDuration: TimeInterval?
        let retryAfter: TimeInterval?

        init(_ disposition: Disposition, attachedDuration: TimeInterval? = nil, retryAfter: TimeInterval? = nil) {
            self.disposition = disposition
            self.attachedDuration = attachedDuration
            self.retryAfter = retryAfter
        }
    }

    private func run() async {
        var backoff = config.initialBackoff
        while !Task.isCancelled {
            if config.now() >= config.deadline { set(.ended(.deadline)); return }
            set(.dialing)
            let outcome = await dialOnce()
            await server.browser?.releaseOwner("attach:\(config.session)")
            if Task.isCancelled { return }
            // Reset backoff only when the socket actually attached and stayed healthy long enough,
            // never because a stalled dial attempt timed out after `stableAfter`.
            if let attachedDuration = outcome.attachedDuration, attachedDuration >= config.stableAfter {
                backoff = config.initialBackoff
            }
            let base: TimeInterval
            switch outcome.disposition {
            case .stop(let t):
                log("attach \(config.session): stopping (\(t))")
                set(.ended(t)); return
            case .waitForCredentials:
                base = config.credentialRetry
            case .redial:
                base = backoff
                backoff = min(backoff * 2, config.maxBackoff)
            }
            let remaining = config.deadline.timeIntervalSince(config.now())
            guard remaining > 0 else { set(.ended(.deadline)); return }
            let jittered = config.kind == .switchboard
                ? Self.jitter(base)
                : Self.redialDelay(base, unit: Double.random(in: 0...1))
            let scheduled = Self.effectiveRedialDelay(scheduled: jittered, retryAfter: outcome.retryAfter)
            // The grant expires before the redial would happen: no redial.
            guard scheduled < remaining else { set(.ended(.deadline)); return }
            reconnectAttempts += 1
            set(.waitingToRedial(seconds: scheduled))
            let retryNote = outcome.retryAfter.map { ", Retry-After \(Self.formatDelay($0))" } ?? ""
            log("attach \(config.session): redial attempt #\(reconnectAttempts) in \(Self.formatDelay(scheduled)) (backoff \(Self.formatDelay(base)), max \(Self.formatDelay(config.maxBackoff))\(retryNote))")
            try? await Task.sleep(nanoseconds: UInt64(scheduled * 1_000_000_000))
        }
    }

    /// Parses an HTTP `Retry-After` header (RFC 9110 `1*DIGIT` delay-seconds or HTTP-date),
    /// clamped to `maxRedialDelaySeconds` before any integer conversion.
    static func parseRetryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        if raw.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
            let seconds = Double(raw) ?? .infinity
            return min(seconds, maxRedialDelaySeconds)
        }
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) {
                return min(max(0, date.timeIntervalSince(now)), maxRedialDelaySeconds)
            }
        }
        return nil
    }

    /// Ensures a redial wait never occurs earlier than a server-supplied `Retry-After`,
    /// clamped consistently to `maxRedialDelaySeconds`.
    static func effectiveRedialDelay(scheduled: TimeInterval, retryAfter: TimeInterval?) -> TimeInterval {
        let clampedScheduled = scheduled.isFinite
            ? min(max(scheduled, 0), maxRedialDelaySeconds)
            : maxRedialDelaySeconds
        guard let retryAfter, retryAfter > 0 else { return clampedScheduled }
        let clampedRetryAfter = retryAfter.isFinite
            ? min(retryAfter, maxRedialDelaySeconds)
            : maxRedialDelaySeconds
        return max(clampedScheduled, clampedRetryAfter)
    }

    /// ±20 %, so many daemons restarted together do not redial in lockstep.
    static func jitter(_ base: TimeInterval) -> TimeInterval {
        base * Double.random(in: 0.8...1.2)
    }

    /// The openab-pty redial wait for one backoff step: a point in
    /// [backoff × 0.5, backoff], so Macs that lost one runtime together do not
    /// redial in lockstep. `unit` is in [0, 1].
    static func redialDelay(_ backoff: TimeInterval, unit: Double) -> TimeInterval {
        backoff * (0.5 + 0.5 * min(max(unit, 0), 1))
    }

    /// The dead-peer rule: no proof of life for `after` seconds, as of `now`.
    static func isDeadPeer(lastHeard: Date, now: Date, after: TimeInterval) -> Bool {
        now.timeIntervalSince(lastHeard) >= after
    }

    /// The secret for the next dial: the file's current contents when one is
    /// configured and readable, else the secret given at start.
    func currentSecret() -> String {
        if let file = config.secretFile,
           let text = try? String(contentsOf: file, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            log("attach \(config.session): \(file.path) is empty; using the previous secret")
        }
        return config.secret
    }

    /// The upgrade request for the next dial, with `secret` (the one the dial bound with).
    func attachRequest(secret: String? = nil) -> URLRequest {
        var req = URLRequest(url: config.attachURL)
        req.setValue("Bearer \(secret ?? currentSecret())", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 15
        return req
    }

    /// One connection lifetime. Returns what to do next.
    ///
    /// The receive loop never waits on a tool: each frame is answered in its own
    /// task and the reply is queued to a single writer, so a `receive()` is
    /// always outstanding and URLSession keeps answering the runtime's pings.
    private func dialOnce() async -> DialOutcome {
        let gen = generation.next()
        // Owner grants: bind the presented secret under the table lock before dialling. A refused bind never opens a socket.
        let secret = currentSecret()
        var binding: OwnerTable.Binding?
        if let link = config.owner {
            guard let bound = link.table.bind(link.id, secret: secret, now: config.now()) else {
                return DialOutcome(ownerRefusal(link, otherwise: .handshakeRejected(401)))
            }
            binding = bound
        }
        let req = attachRequest(secret: secret)
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.waitsForConnectivity = false
        sessionConfig.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: sessionConfig)
        activeSession = session
        defer {
            if activeSession === session { activeSession = nil }
            session.invalidateAndCancel()
        }
        let ws = session.webSocketTask(with: req)
        ws.maximumMessageSize = 16 * 1024 * 1024
        task = ws
        ws.resume()
        let clock = PeerClock(Date())
        let deadPeer = LockedFlag()
        let watchdog = watchDeadPeer(ws, session: session, clock: clock, deadPeer: deadPeer)
        let pingFailed = LockedFlag()
        let ownerGone = LockedFlag()
        let ownerWatch = watchOwnerBinding(ws, binding: binding, gone: ownerGone)

        // One writer per socket: WebSocket sends must not interleave.
        let (outbox, outboxIn) = AsyncStream<String>.makeStream()
        let sendFailed = LockedFlag()
        let writer = Task { [weak self] in
            for await reply in outbox {
                do { try await ws.send(.string(reply)) } catch {
                    // The socket is broken; wake the receive loop so it redials.
                    _ = sendFailed.trySet()
                    ws.cancel()
                    session.invalidateAndCancel()
                    return
                }
                await self?.noteServed()
            }
        }
        var keepalive: Task<Void, Never>?
        var attachedAt: Date?
        defer {
            // Every exit (stop code, retryable close, send failure, our own
            // cancel) ends this socket's calls. The runtime has already failed
            // them for the caller, so nothing they do can be delivered, and an
            // `exec` left running would outlive the grant (it kills its process
            // group on cancellation). Long work belongs in `exec_start`, whose
            // jobs are not tied to a socket.
            cancelInflight()
            outboxIn.finish()
            writer.cancel()
            keepalive?.cancel()
            watchdog.cancel()
            ownerWatch?.cancel()
        }

        // The handshake outcome is only observable by receiving. A rejected
        // upgrade surfaces as an error whose task has an HTTPURLResponse.
        var firstFrame = true
        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await ws.receive()
            } catch {
                let upDuration = attachedAt.map { Date().timeIntervalSince($0) }
                if Task.isCancelled { return DialOutcome(.stop(.cancelled), attachedDuration: upDuration) }
                if ownerGone.isSet, let link = config.owner {
                    log("attach \(config.session): owner grant is no longer current (expired, revoked or superseded); closed")
                    finishAttached(ws)
                    return DialOutcome(ownerRefusal(link, otherwise: .replaced), attachedDuration: upDuration)
                }
                if deadPeer.isSet {
                    log("attach \(config.session): silent for \(Int(config.deadPeerAfter))s, aborting socket to redial")
                    lastClose = CloseRecord(code: nil, handshakeStatus: nil, at: Date())
                    finishAttached(ws)
                    return DialOutcome(.redial, attachedDuration: upDuration)
                }
                if pingFailed.isSet {
                    log("attach \(config.session): keepalive ping failed, aborting socket to redial")
                    lastClose = CloseRecord(code: nil, handshakeStatus: nil, at: Date())
                    finishAttached(ws)
                    return DialOutcome(.redial, attachedDuration: upDuration)
                }
                if let http = ws.response as? HTTPURLResponse, http.statusCode != 101, firstFrame {
                    let retryAfter = http.statusCode == 429
                        ? Self.parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"), now: config.now())
                        : nil
                    if let retryAfter {
                        log("attach \(config.session): handshake rejected HTTP \(http.statusCode) (Retry-After \(Self.formatDelay(retryAfter)))")
                    } else {
                        log("attach \(config.session): handshake rejected HTTP \(http.statusCode)")
                    }
                    lastClose = CloseRecord(code: nil, handshakeStatus: http.statusCode, at: Date())
                    return DialOutcome(
                        Self.disposition(handshakeStatus: http.statusCode, kind: config.kind),
                        attachedDuration: upDuration,
                        retryAfter: retryAfter
                    )
                }
                let code = ws.closeCode.rawValue
                if code != 0, !sendFailed.isSet {
                    log("attach \(config.session): closed \(code) after \(callsServed) calls")
                    lastClose = CloseRecord(code: code, handshakeStatus: nil, at: Date())
                    finishAttached(ws)
                    return DialOutcome(Self.disposition(closeCode: code, kind: config.kind), attachedDuration: upDuration)
                }
                log("attach \(config.session): socket error \(error.localizedDescription)")
                lastClose = CloseRecord(code: nil, handshakeStatus: nil, at: Date())
                finishAttached(ws)
                return DialOutcome(.redial, attachedDuration: upDuration)
            }
            clock.heard(at: Date())
            if firstFrame {
                // A dial superseded by a cancel is closed here and leaves the actor's state alone.
                guard generation.accepts(gen), !Task.isCancelled else {
                    log("attach \(config.session): stale dial closed")
                    ws.cancel(with: .goingAway, reason: nil)
                    return DialOutcome(.stop(.cancelled))
                }
                // Owner grants: attach only while this dial's binding is still the newest and the row is live.
                // A revoke or a newer bind during the handshake makes it stale.
                if let link = config.owner, let bound = binding, !link.table.isCurrent(bound, now: config.now()) {
                    log("attach \(config.session): owner grant is no longer current; not attaching")
                    ws.cancel(with: .goingAway, reason: nil)
                    return DialOutcome(ownerRefusal(link, otherwise: .replaced))
                }
                firstFrame = false
                let now = Date()
                attachedAt = now
                let recoveredAfter = reconnectAttempts
                reconnectAttempts = 0
                attachedSince = now
                lastConnectedAt = now
                callsServed = 0
                set(.attached)
                if recoveredAfter > 0 {
                    let stamp = ISO8601DateFormatter().string(from: now)
                    log("attach \(config.session): reconnected after \(recoveredAfter) attempt(s) as \(config.profile.rawValue) to \(config.runtime.host ?? "?") at \(stamp)")
                } else {
                    log("attach \(config.session): attached as \(config.profile.rawValue) to \(config.runtime.host ?? "?")")
                }
                keepalive = startKeepalive(ws, session: session, clock: clock, pingFailed: pingFailed)
            } else if let link = config.owner, let bound = binding, !link.table.isCurrent(bound, now: config.now()) {
                // Every later frame: an expired, revoked or superseded row ends the socket.
                log("attach \(config.session): owner grant is no longer current; closing")
                ws.cancel(with: .goingAway, reason: nil)
                finishAttached(ws)
                return DialOutcome(ownerRefusal(link, otherwise: .replaced), attachedDuration: attachedAt.map { Date().timeIntervalSince($0) })
            }
            let text: String
            switch message {
            case .string(let s): text = s
            case .data(let d): text = String(decoding: d, as: UTF8.self)
            @unknown default: continue
            }
            // No per-socket cap: the runtime already bounds calls in flight (64),
            // as the HTTP endpoint relies on its clients. Calls pipelined on one
            // socket may finish out of order (each reply carries its id), so a
            // caller that needs UI steps in order must wait for each reply.
            let id = UUID()
            // Admission stamp at frame receipt: taken here, synchronously, before the inflight task
            // exists, so a release that lands between receipt and the task running fences this frame.
            let admission = server.browser?.fence.stamp()
            inflight[id] = Task { [weak self] in
                guard let self else { return }
                let reply = await self.answer(text, admission: admission)
                await self.deliver(reply, to: outboxIn, binding: binding)
                await self.inflightDone(id)
            }
        }
    }

    /// The stop for an owner dial that cannot bind or attach. Expiry is read from the deadline (the grant expiry in
    /// production). A removed row is a revoke. Otherwise the row is live and the dial lost its binding.
    private func ownerRefusal(_ link: Config.OwnerLink, otherwise: Terminal) -> Disposition {
        if config.now() >= config.deadline { return .stop(.grantExpired) }
        if !link.table.ids.contains(link.id) { return .stop(.revoked) }
        return .stop(otherwise)
    }

    /// Owner grants: closes the socket within 250 ms of the row ceasing to be current (expired, revoked or superseded), without
    /// waiting for a frame. A pong or any other traffic does not extend it.
    private func watchOwnerBinding(_ ws: URLSessionWebSocketTask, binding: OwnerTable.Binding?,
                                   gone: LockedFlag) -> Task<Void, Never>? {
        guard let link = config.owner, let bound = binding else { return nil }
        let now = config.now
        return Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { return }
                if !link.table.isCurrent(bound, now: now()) {
                    _ = gone.trySet()
                    ws.cancel(with: .goingAway, reason: nil)
                    return
                }
            }
        }
    }

    /// Cancels the socket once the peer has been silent for `deadPeerAfter`. The
    /// receive loop then ends with `deadPeer` set, and the dial redials.
    private func watchDeadPeer(_ ws: URLSessionWebSocketTask, session: URLSession, clock: PeerClock,
                               deadPeer: LockedFlag) -> Task<Void, Never> {
        let after = config.deadPeerAfter
        let poll = min(0.25, after / 4)
        return Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
                if Task.isCancelled { return }
                if Self.isDeadPeer(lastHeard: clock.lastHeard, now: Date(), after: after) {
                    _ = deadPeer.trySet()
                    ws.cancel()
                    session.invalidateAndCancel()
                    return
                }
            }
        }
    }

    /// Our own ping, so the runtime hears from us even if nothing else is sent.
    /// A pong to it is proof of life for the dead-peer watch; a failed ping aborts
    /// the socket immediately instead of waiting out the full dead-peer timeout.
    private func startKeepalive(_ ws: URLSessionWebSocketTask, session: URLSession, clock: PeerClock,
                                pingFailed: LockedFlag) -> Task<Void, Never>? {
        let interval = config.keepaliveInterval
        guard interval > 0 else { return nil }
        let sessionName = config.session
        let log = self.log
        return Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                ws.sendPing { error in
                    if let error {
                        log("attach \(sessionName): keepalive ping failed: \(error.localizedDescription)")
                        if pingFailed.trySet() {
                            ws.cancel()
                            session.invalidateAndCancel()
                        }
                    } else {
                        clock.heard(at: Date())
                    }
                }
            }
        }
    }

    private func noteServed() { callsServed += 1 }

    private func inflightDone(_ id: UUID) { inflight[id] = nil }

    /// Queue one reply for the writer, unless its call was cancelled. Runs on the actor, so it cannot interleave with
    /// `cancelInflight`: a reply computed after `cancel()` never reaches the socket.
    private func deliver(_ reply: String?, to outbox: AsyncStream<String>.Continuation,
                         binding: OwnerTable.Binding?) {
        guard let reply else { return }
        // Owner grants: a reply computed after the row stopped being current is dropped, not sent.
        var stale = false
        if let link = config.owner, let bound = binding {
            stale = !link.table.isCurrent(bound, now: config.now())
        }
        if Task.isCancelled || stale {
            onDroppedReply?()
            return
        }
        outbox.yield(reply)
    }

    /// Test seam: called each time a reply is dropped because its call was cancelled.
    func setOnDroppedReply(_ hook: (@Sendable () -> Void)?) {
        onDroppedReply = hook
    }

    /// On every socket exit and on our own `cancel()`: the calls of a dead
    /// socket cannot be answered, so none of them carries into the next one.
    private func cancelInflight() {
        for t in inflight.values { t.cancel() }
        inflight.removeAll()
    }

    private func finishAttached(_ ws: URLSessionWebSocketTask) {
        // A dial that a newer one replaced must not clear that dial's state.
        guard task === ws else { return }
        attachedSince = nil
        callsServed = 0
        task = nil
    }

    /// One inbound frame → one reply (nil for notifications). Exactly the HTTP
    /// endpoint's dispatch, minus sessions and auth: the socket *is* the session,
    /// and the grant *is* the auth. No header on this socket is trusted.
    /// `admission` is the stamp the receive loop took at frame receipt. nil only for direct callers
    /// (tests), which stamp here; the receive loop always passes one.
    func answer(_ text: String, admission: UInt64? = nil) async -> String? {
        let admission = admission ?? server.browser?.fence.stamp()
        let rpc: JSONRPCRequest
        switch MCPServer.parse(Data(text.utf8)) {
        case .failure(let e):
            return encode(JSONRPCResponse(id: .null, error: e))
        case .success(let r): rpc = r
        }
        if let refusal = refuseLongExec(rpc) { return encode(refusal) }
        guard let response = await server.withBrowserConnection(key: "attach:\(config.session)", admission: admission).handle(rpc) else { return nil }
        if rpc.method == "tools/call" {
            let name = rpc.params?["name"]?.stringValue ?? "?"
            log("sandbox[\(config.session)] tools/call \(name)\(response.error != nil ? " -> rpc error" : "")")
        }
        return encode(response)
    }

    /// The longest `exec` / `osascript` timeout we accept on an openab-pty
    /// attach. The runtime fails any call that has no reply after 120 s
    /// (`REQUEST_TIMEOUT`), so a longer one could only end in an error for the
    /// caller.
    public static let maxAttachedExecTimeout: TimeInterval = 100

    /// An `exec` or `osascript` over `maxAttachedExecTimeout` on an openab-pty
    /// attach is refused as a tool error (the model sees it) pointing at
    /// `exec_start`, rather than clamped, so the caller is not surprised by a
    /// silent early kill.
    func refuseLongExec(_ rpc: JSONRPCRequest) -> JSONRPCResponse? {
        guard config.kind == .openabPty, rpc.method == "tools/call",
              let tool = rpc.params?["name"]?.stringValue, tool == "exec" || tool == "osascript",
              // A tool the profile hides must answer *unknown tool*, not a message that
              // names it (#59).
              config.profile.allows(tool),
              let asked = rpc.params?["arguments"]?["timeout_secs"]?.doubleValue,
              asked > Self.maxAttachedExecTimeout else { return nil }
        let limit = Int(Self.maxAttachedExecTimeout)
        return JSONRPCResponse(id: rpc.id ?? .null, result: ToolResult.error(
            "\(tool) timeout_secs \(Int(asked)) is over this attach's limit of \(limit) s: the runtime fails " +
            "any call still running after 120 s. For long work use exec_start, then check it with " +
            "exec_poll; never sleep inside exec.").json)
    }

    private func encode(_ r: JSONRPCResponse) -> String {
        String(decoding: (try? JSONCoding.encoder.encode(r)) ?? Data("{}".utf8), as: UTF8.self)
    }
}
