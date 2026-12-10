import Foundation
import Network
import XCTest
@testable import InstanceMCPCore

/// Fake WebSocket relay that can drop active sessions, simulate temporary network outages
/// by refusing upgrades until restored, and exercise MCP `echo` across reconnects.
final class OutageRelayRuntime: @unchecked Sendable {
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "outage-relay-runtime")
    private var accepting = true
    private var conn: NWConnection?
    private var heldBlackholedConns: [NWConnection] = []
    private var blackholedSession: Int?
    private var _acceptedSessions = 0
    private var _rejectedAttempts = 0
    private var _echoReplies: [String] = []
    private var callSeq = 10

    var acceptedSessions: Int { queue.sync { _acceptedSessions } }
    var rejectedAttempts: Int { queue.sync { _rejectedAttempts } }
    var echoReplies: [String] { queue.sync { _echoReplies } }

    init(autoReplyPing: Bool = true) throws {
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = autoReplyPing
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        listener = try NWListener(using: params, on: .any)
        let sem = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.port = self?.listener.port?.rawValue ?? 0; sem.signal() }
            if case .failed = st { sem.signal() }
        }
        listener.newConnectionHandler = { [weak self] c in self?.handle(c) }
        listener.start(queue: queue)
        sem.wait()
    }

    func stop() {
        queue.sync {
            accepting = false
            conn?.cancel()
            conn = nil
            for c in heldBlackholedConns { c.cancel() }
            heldBlackholedConns.removeAll()
        }
        listener.cancel()
    }

    func simulateOutage() {
        queue.sync {
            accepting = false
            conn?.cancel()
            conn = nil
        }
    }

    /// Holds the active server-side socket open indefinitely without sending FIN/RST or pong frames,
    /// forcing the client to recover solely via its half-open keepalive / dead-peer detection.
    func simulateBlackhole() {
        queue.sync {
            if let c = conn {
                heldBlackholedConns.append(c)
                conn = nil
            }
            blackholedSession = _acceptedSessions
        }
    }

    func restoreRelay() {
        queue.sync {
            accepting = true
        }
    }

    private func handle(_ c: NWConnection) {
        guard accepting else {
            _rejectedAttempts += 1
            c.cancel()
            return
        }
        _acceptedSessions += 1
        let sessionIndex = _acceptedSessions
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.onReady(c, sessionIndex: sessionIndex) }
        }
        c.start(queue: queue)
    }

    private func onReady(_ c: NWConnection, sessionIndex: Int) {
        receiveLoop(c, sessionIndex: sessionIndex)
        sendText(c, ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                     "params": ["protocolVersion": "2025-06-18", "capabilities": [:],
                                "clientInfo": ["name": "openab-pty", "version": "t"]]])
    }

    private func sendText(_ c: NWConnection, _ v: JSONValue) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "t", metadata: [meta])
        c.send(content: try! JSONCoding.encoder.encode(v), contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    private func receiveLoop(_ c: NWConnection, sessionIndex: Int) {
        if blackholedSession == sessionIndex { return }
        c.receiveMessage { [weak self] data, _, _, error in
            guard let self, error == nil, let data else { return }
            if self.blackholedSession == sessionIndex { return }
            if let v = try? JSONCoding.decoder.decode(JSONValue.self, from: data),
               let id = v["id"]?.intValue {
                if id == 1 {
                    self.sendText(c, ["jsonrpc": "2.0", "method": "notifications/initialized"])
                    self.callSeq += 1
                    let cid = self.callSeq
                    self.sendText(c, [
                        "jsonrpc": "2.0",
                        "id": .number(Double(cid)),
                        "method": "tools/call",
                        "params": ["name": "echo", "arguments": ["msg": .string("session-\(sessionIndex)")]]
                    ])
                } else if let text = v["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue {
                    self._echoReplies.append(text)
                }
            }
            self.receiveLoop(c, sessionIndex: sessionIndex)
        }
    }
}

/// Dead-peer deadline and jittered redial ( step 7, plan §5). The pure
/// rules take the time and the random draw as arguments, so they run on a fake
/// clock. The socket tests use a silent fake runtime with millisecond timers.
final class ReverseAttachRedialTests: XCTestCase {
    /// Polls `condition` every 20 ms until it holds or `seconds` pass.
    private func pollUntil(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func redialClient(port: UInt16, deadPeerAfter: TimeInterval, initialBackoff: TimeInterval,
                              deadline: TimeInterval, states: StateSink) -> ReverseAttachClient {
        var cfg = ReverseAttachClient.Config(runtime: URL(string: "ws://127.0.0.1:\(port)")!, session: "laptop",
                                             secret: "s", profile: .owner,
                                             deadline: Date().addingTimeInterval(deadline))
        cfg.keepaliveInterval = 0          // no pings of ours: silence is the peer's
        cfg.deadPeerAfter = deadPeerAfter
        cfg.initialBackoff = initialBackoff
        let server = MCPServer(name: "t", version: "0", tools: [EchoTool(), SlowTool(seconds: 0)])
        return ReverseAttachClient(config: cfg, server: server, onStateChange: { states.push($0) })
    }

    // MARK: fake clock

    func testSilenceIsDeadOnlyOnceTheDeadlinePasses() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
        XCTAssertFalse(ReverseAttachClient.isDeadPeer(lastHeard: t0, now: t0.addingTimeInterval(59.9), after: 60))
        XCTAssertTrue(ReverseAttachClient.isDeadPeer(lastHeard: t0, now: t0.addingTimeInterval(60), after: 60))
        // A frame at 50 s moves the deadline to 110 s.
        let heard = t0.addingTimeInterval(50)
        XCTAssertFalse(ReverseAttachClient.isDeadPeer(lastHeard: heard, now: t0.addingTimeInterval(100), after: 60))
        XCTAssertTrue(ReverseAttachClient.isDeadPeer(lastHeard: heard, now: t0.addingTimeInterval(110), after: 60))
    }

    func testRedialWaitIsWithinHalfToAllOfTheBackoff() {
        for backoff in [1.0, 2.0, 30.0] {
            XCTAssertEqual(ReverseAttachClient.redialDelay(backoff, unit: 0), backoff * 0.5, accuracy: 1e-9)
            XCTAssertEqual(ReverseAttachClient.redialDelay(backoff, unit: 1), backoff, accuracy: 1e-9)
            for _ in 0..<1000 {
                let wait = ReverseAttachClient.redialDelay(backoff, unit: Double.random(in: 0...1))
                XCTAssertTrue(wait >= backoff * 0.5 && wait <= backoff, "\(wait) outside [\(backoff * 0.5), \(backoff)]")
            }
        }
    }

    func testAStaleDialGenerationIsRefused() {
        var generation = DialGeneration()
        let first = generation.next()
        XCTAssertTrue(generation.accepts(first))
        let second = generation.next()
        XCTAssertFalse(generation.accepts(first), "the older dial must not take effect")
        XCTAssertTrue(generation.accepts(second))
        generation.supersede()    // what cancel() does
        XCTAssertFalse(generation.accepts(second), "a cancel supersedes the dial in flight")
    }

    // MARK: fake socket: a peer that goes silent after the handshake

    /// Silence past the deadline drops the socket, and the redial is scheduled
    /// inside [backoff × 0.5, backoff].
    func testSilentPeerIsDroppedAndRedialedInsideTheJitterWindow() async throws {
        let runtime = try LivenessRuntime(pingInterval: nil)   // never pings, never answers again
        defer { runtime.stop() }
        let states = StateSink()
        let client = redialClient(port: runtime.port, deadPeerAfter: 0.3, initialBackoff: 0.4,
                                  deadline: 30, states: states)
        await client.start()
        let redialed = await pollUntil(5) { runtime.connections >= 2 }
        XCTAssertTrue(redialed, "no redial after the peer went silent: \(states.all)")
        let waits = states.all.compactMap { s -> Double? in
            if case .waitingToRedial(let w) = s { return w }
            return nil
        }
        let first = try XCTUnwrap(waits.first, "\(states.all)")
        XCTAssertTrue(first >= 0.2 - 1e-9 && first <= 0.4 + 1e-9, "first redial wait \(first) outside [0.2, 0.4]")
        await client.cancel()
    }

    /// The grant expires inside the backoff: nothing is scheduled and nothing dials.
    func testExpiryDuringTheBackoffGivesNoRedial() async throws {
        let runtime = try LivenessRuntime(pingInterval: nil)
        defer { runtime.stop() }
        let states = StateSink()
        let client = redialClient(port: runtime.port, deadPeerAfter: 0.3, initialBackoff: 5,
                                  deadline: 1.0, states: states)
        await client.start()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        let final_ = await client.state
        XCTAssertEqual(final_, .ended(.deadline), "\(states.all)")
        XCTAssertEqual(runtime.connections, 1, "a redial after expiry: \(states.all)")
        let scheduled = states.all.contains { if case .waitingToRedial = $0 { return true }; return false }
        XCTAssertFalse(scheduled, "a redial was scheduled past expiry: \(states.all)")
    }

    func testNetworkOutageAutoReconnectsWithBackoffLogsAndFreshSessionState() async throws {
        let relay = try OutageRelayRuntime()
        defer { relay.stop() }
        let states = StateSink()
        let logs = LogSink()
        var cfg = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(relay.port)")!,
            session: "router-drop",
            secret: "s",
            profile: .owner,
            deadline: Date().addingTimeInterval(30)
        )
        cfg.initialBackoff = 0.08
        cfg.maxBackoff = 0.25
        cfg.keepaliveInterval = 0
        cfg.deadPeerAfter = 10
        let server = MCPServer(name: "t", version: "0", tools: [EchoTool()])
        let client = ReverseAttachClient(
            config: cfg, server: server,
            onStateChange: { states.push($0) },
            log: { logs.append($0) }
        )
        await client.start()
        let attachedFirst = await pollUntil(5) { relay.echoReplies == ["session-1"] }
        XCTAssertTrue(attachedFirst, "initial attach failed: \(logs.all)")

        // Drop active socket & refuse incoming connects long enough for multiple backoff retries.
        relay.simulateOutage()
        let retriedMultiple = await pollUntil(5) { relay.rejectedAttempts >= 2 }
        XCTAssertTrue(retriedMultiple, "expected >= 2 rejected redial attempts during outage: \(logs.all)")

        relay.restoreRelay()
        let reconnected = await pollUntil(6) { relay.echoReplies.contains("session-2") }
        XCTAssertTrue(reconnected, "did not auto-reconnect after relay recovery: \(logs.all)")
        let deadlineReached = await pollUntil(2) {
            logs.all.contains(where: { $0.contains("reconnected after ") })
        }
        XCTAssertTrue(deadlineReached, "missing reconnect log: \(logs.all)")

        let snap = await client.snapshot()
        XCTAssertEqual(snap.reconnectAttempts, 0, "reconnectAttempts should reset after successful attach")
        XCTAssertNotNil(snap.lastConnectedAt)
        let lines = logs.all
        XCTAssertTrue(lines.contains(where: { $0.contains("redial attempt #1") }), "\(lines)")
        XCTAssertTrue(lines.contains(where: { $0.contains("redial attempt #2") }), "\(lines)")
        XCTAssertTrue(lines.contains(where: { $0.contains("reconnected after ") }), "\(lines)")
        await client.cancel()
    }

    func testBackoffEscalatesToCapAndDoesNotResetOnFailedDialPastStableAfter() async throws {
        let relay = try OutageRelayRuntime()
        defer { relay.stop() }
        relay.simulateOutage()
        let states = StateSink()
        var cfg = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(relay.port)")!,
            session: "cap-check",
            secret: "s",
            profile: .observe,
            deadline: Date().addingTimeInterval(30)
        )
        cfg.initialBackoff = 0.04
        cfg.maxBackoff = 0.12
        cfg.stableAfter = 0.05  // shorter than total failed outage to verify failed dials don't reset backoff
        cfg.keepaliveInterval = 0
        let client = ReverseAttachClient(
            config: cfg,
            server: MCPServer(name: "t", version: "0", tools: [EchoTool()]),
            onStateChange: { states.push($0) }
        )
        await client.start()
        let collected = await pollUntil(5) {
            states.all.filter { if case .waitingToRedial = $0 { return true }; return false }.count >= 4
        }
        await client.cancel()
        XCTAssertTrue(collected, "expected >=4 backoff waits: \(states.all)")

        let waits = states.all.compactMap { s -> Double? in
            if case .waitingToRedial(let w) = s { return w }
            return nil
        }
        // Step 1: [0.02, 0.04], Step 2: [0.04, 0.08], Step 3 & 4 capped at [0.06, 0.12].
        XCTAssertTrue(waits[0] <= 0.04 + 1e-9, "waits=\(waits)")
        XCTAssertTrue(waits[2] >= 0.06 - 1e-9 && waits[2] <= 0.12 + 1e-9, "waits=\(waits)")
        XCTAssertTrue(waits[3] >= 0.06 - 1e-9 && waits[3] <= 0.12 + 1e-9, "waits=\(waits)")
    }

    func testNormalShutdownDoesNotTriggerReconnectLoop() async throws {
        let relay = try OutageRelayRuntime()
        defer { relay.stop() }
        let logs = LogSink()
        var cfg = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(relay.port)")!,
            session: "clean-stop",
            secret: "s",
            profile: .observe,
            deadline: Date().addingTimeInterval(30)
        )
        cfg.initialBackoff = 0.05
        cfg.keepaliveInterval = 0
        let client = ReverseAttachClient(
            config: cfg,
            server: MCPServer(name: "t", version: "0", tools: [EchoTool()]),
            log: { logs.append($0) }
        )
        await client.start()
        let ready = await pollUntil(5) { relay.echoReplies == ["session-1"] }
        XCTAssertTrue(ready)

        await client.cancel()
        let state = await client.state
        XCTAssertEqual(state, .ended(.cancelled))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(relay.acceptedSessions, 1)
        XCTAssertFalse(logs.all.contains(where: { $0.contains("redial attempt") }), "\(logs.all)")
        XCTAssertTrue(logs.all.contains(where: { $0.contains("shutting down; stopping reconnect loop") }), "\(logs.all)")
    }

    func testBlackholedHalfOpenSocketAutoReconnectsWithoutFINOrRST() async throws {
        let relay = try OutageRelayRuntime(autoReplyPing: false)
        defer { relay.stop() }
        let logs = LogSink()
        var cfg = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(relay.port)")!,
            session: "blackhole-drop",
            secret: "s",
            profile: .owner,
            deadline: Date().addingTimeInterval(30)
        )
        cfg.initialBackoff = 0.08
        cfg.maxBackoff = 0.25
        cfg.keepaliveInterval = 0.12
        cfg.deadPeerAfter = 0.40
        let client = ReverseAttachClient(
            config: cfg,
            server: MCPServer(name: "t", version: "0", tools: [EchoTool()]),
            log: { logs.append($0) }
        )
        await client.start()
        let firstReady = await pollUntil(5) { relay.echoReplies == ["session-1"] }
        XCTAssertTrue(firstReady, "initial attach failed: \(logs.all)")

        // Blackhole session 1 without sending FIN, RST, or pong replies.
        relay.simulateBlackhole()
        let recovered = await pollUntil(6) { relay.echoReplies.contains("session-2") }
        XCTAssertTrue(recovered, "did not detect silent half-open socket and reconnect: \(logs.all)")
        let logged = await pollUntil(2) { logs.all.contains(where: { $0.contains("reconnected after ") }) }
        XCTAssertTrue(logged, "missing reconnect log: \(logs.all)")

        let snap = await client.snapshot()
        XCTAssertEqual(snap.reconnectAttempts, 0)
        XCTAssertNotNil(snap.lastConnectedAt)
        let lines = logs.all
        XCTAssertTrue(lines.contains(where: { $0.contains("silent for ") || $0.contains("keepalive ping failed") }), "\(lines)")
        XCTAssertTrue(lines.contains(where: { $0.contains("redial attempt #1") }), "\(lines)")
        await client.cancel()
    }
}
