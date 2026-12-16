import CryptoKit
import Darwin
import Foundation
import Network
import XCTest
@testable import InstanceMCPCore

/// A plain TCP listener scripted to answer WebSocket upgrade attempts with
/// predetermined HTTP responses (e.g. `429` with `Retry-After`, then `401`).
final class ScriptedHTTPUpgradeRuntime: @unchecked Sendable {
    struct ResponseSpec: Sendable {
        let status: Int
        let reason: String
        let headers: [(String, String)]
    }

    struct DialEvent: Sendable {
        let index: Int
        let at: Date
        let path: String
        let status: Int
    }

    private let lock = NSLock()
    private let listener: NWListener
    private let queue = DispatchQueue(label: "scripted-http-upgrade-runtime")
    private var responses: [ResponseSpec]
    private var dialEvents: [DialEvent] = []
    private(set) var port: UInt16 = 0

    init(responses: [ResponseSpec]) throws {
        self.responses = responses
        listener = try NWListener(using: .tcp, on: .any)
        let sem = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.port = self?.listener.port?.rawValue ?? 0; sem.signal() }
            if case .failed = st { sem.signal() }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
        sem.wait()
    }

    func stop() { listener.cancel() }

    var events: [DialEvent] { lock.lock(); defer { lock.unlock() }; return dialEvents }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readHead(conn, buffer: Data())
    }

    private func readHead(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                let requestLine = head.components(separatedBy: "\r\n").first ?? ""
                let parts = requestLine.split(separator: " ")
                let path = parts.count >= 2 ? String(parts[1]) : ""

                let spec: ResponseSpec = self.lock.withLock {
                    let next = self.responses.isEmpty
                        ? ResponseSpec(status: 401, reason: "Unauthorized", headers: [])
                        : self.responses.removeFirst()
                    self.dialEvents.append(DialEvent(
                        index: self.dialEvents.count + 1,
                        at: Date(),
                        path: path,
                        status: next.status
                    ))
                    return next
                }

                var raw = "HTTP/1.1 \(spec.status) \(spec.reason)\r\n"
                for (k, v) in spec.headers {
                    raw += "\(k): \(v)\r\n"
                }
                raw += "Content-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(raw.utf8), completion: .contentProcessed { _ in conn.cancel() })
                return
            }
            if isComplete || error != nil { conn.cancel(); return }
            self.readHead(conn, buffer: buf)
        }
    }
}

/// A real TCP/WebSocket server for soak testing same-`computerId` rapid reconnects:
/// enforces a per-slot cooldown with `429` + `Retry-After`, and otherwise completes
/// the WebSocket handshake (`101`) and closes with `4006` (runtime replaced) to
/// drive continuous reconnects.
final class SoakThrottlingWebSocketRuntime: @unchecked Sendable {
    struct HandshakeRecord: Sendable {
        let index: Int
        let at: Date
        let path: String
        let status: Int
        let retryAfterSeconds: TimeInterval?
    }

    private let lock = NSLock()
    private let listener: NWListener
    private let queue = DispatchQueue(label: "soak-throttling-ws-runtime")
    private let cooldownSeconds: TimeInterval
    private let retryAfterHeader: Int
    private var cooldownUntil: Date?
    private var _records: [HandshakeRecord] = []
    private(set) var port: UInt16 = 0

    init(cooldownSeconds: TimeInterval = 2.0, retryAfterHeader: Int = 2) throws {
        self.cooldownSeconds = cooldownSeconds
        self.retryAfterHeader = retryAfterHeader
        listener = try NWListener(using: .tcp, on: .any)
        let sem = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.port = self?.listener.port?.rawValue ?? 0; sem.signal() }
            if case .failed = st { sem.signal() }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
        sem.wait()
    }

    func stop() { listener.cancel() }

    var records: [HandshakeRecord] { lock.lock(); defer { lock.unlock() }; return _records }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readHead(conn, buffer: Data())
    }

    private func readHead(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                let lines = head.components(separatedBy: "\r\n")
                let requestLine = lines.first ?? ""
                let parts = requestLine.split(separator: " ")
                let path = parts.count >= 2 ? String(parts[1]) : ""
                let wsKey = lines
                    .first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                    .map { String($0.dropFirst("sec-websocket-key:".count)).trimmingCharacters(in: .whitespaces) }

                let now = Date()
                let isThrottled: Bool = self.lock.withLock {
                    if let until = self.cooldownUntil, now < until {
                        self._records.append(HandshakeRecord(
                            index: self._records.count + 1,
                            at: now,
                            path: path,
                            status: 429,
                            retryAfterSeconds: TimeInterval(self.retryAfterHeader)
                        ))
                        return true
                    } else {
                        self.cooldownUntil = now.addingTimeInterval(self.cooldownSeconds)
                        self._records.append(HandshakeRecord(
                            index: self._records.count + 1,
                            at: now,
                            path: path,
                            status: 101,
                            retryAfterSeconds: nil
                        ))
                        return false
                    }
                }

                if isThrottled {
                    let reply = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: \(self.retryAfterHeader)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
                    return
                }

                let acceptValue = Self.webSocketAccept(for: wsKey ?? "")
                let upgrade = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(acceptValue)\r\n\r\n"
                conn.send(content: Data(upgrade.utf8), completion: .contentProcessed { [weak self] sendErr in
                    guard sendErr == nil else { conn.cancel(); return }
                    // Close shortly after upgrade with 4006 (runtime replaced) to trigger rapid redial.
                    self?.queue.asyncAfter(deadline: .now() + 0.03) {
                        let closeFrame = Data([0x88, 0x02, 0x0F, 0xA6]) // FIN + Close, len 2, code 4006
                        conn.send(content: closeFrame, completion: .contentProcessed { _ in
                            conn.cancel()
                        })
                    }
                })
                return
            }
            if isComplete || error != nil { conn.cancel(); return }
            self.readHead(conn, buffer: buf)
        }
    }

    private static func webSocketAccept(for key: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        return Data(digest).base64EncodedString()
    }
}

final class ReverseAttachRetryAfterTests: XCTestCase {
    func testParseRetryAfterDelaySecondsAndHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertEqual(ReverseAttachClient.parseRetryAfter("5", now: now), 5.0)
        XCTAssertEqual(ReverseAttachClient.parseRetryAfter("  12  ", now: now), 12.0)
        XCTAssertEqual(ReverseAttachClient.parseRetryAfter("0", now: now), 0.0)
        // RFC 9110 delay-seconds is 1*DIGIT (ASCII digits only); non-digit forms must return nil.
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("1.5", now: now))
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("1e-3", now: now))
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("+2", now: now))
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("-3", now: now))
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("", now: now))
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("   ", now: now))
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("1_0", now: now))
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("٢", now: now))
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("not-a-date", now: now))
        XCTAssertNil(ReverseAttachClient.parseRetryAfter(nil, now: now))

        let future = now.addingTimeInterval(42)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let httpDate = formatter.string(from: future)
        let parsedFuture = ReverseAttachClient.parseRetryAfter(httpDate, now: now)
        XCTAssertNotNil(parsedFuture)
        XCTAssertEqual(parsedFuture ?? -1, 42.0, accuracy: 1.0)

        let pastDate = formatter.string(from: now.addingTimeInterval(-10))
        XCTAssertEqual(ReverseAttachClient.parseRetryAfter(pastDate, now: now), 0.0)
    }

    func testEffectiveRedialDelayNeverRedialsEarlierThanRetryAfter() {
        XCTAssertEqual(ReverseAttachClient.effectiveRedialDelay(scheduled: 0.6, retryAfter: 5.0), 5.0)
        XCTAssertEqual(ReverseAttachClient.effectiveRedialDelay(scheduled: 8.0, retryAfter: 5.0), 8.0)
        XCTAssertEqual(ReverseAttachClient.effectiveRedialDelay(scheduled: 0.6, retryAfter: nil), 0.6)
        XCTAssertEqual(ReverseAttachClient.effectiveRedialDelay(scheduled: 0.6, retryAfter: 0.0), 0.6)
        XCTAssertEqual(
            ReverseAttachClient.effectiveRedialDelay(scheduled: 0.6, retryAfter: 1e22),
            ReverseAttachClient.maxRedialDelaySeconds
        )
    }

    func testHugeRetryAfterClampsWithoutOverflowAndFormatDelayIsSafe() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let huge = ReverseAttachClient.parseRetryAfter("10000000000000000000000", now: now)
        XCTAssertEqual(huge, ReverseAttachClient.maxRedialDelaySeconds)

        let overflowDouble = ReverseAttachClient.parseRetryAfter(String(repeating: "9", count: 400), now: now)
        XCTAssertEqual(overflowDouble, ReverseAttachClient.maxRedialDelaySeconds)

        // formatDelay must never trap on any finite or non-finite Double.
        XCTAssertEqual(ReverseAttachClient.formatDelay(1e22), String(format: "%.0fs", 1e22))
        XCTAssertEqual(ReverseAttachClient.formatDelay(Double(Int.max)), String(format: "%.0fs", Double(Int.max)))
        XCTAssertEqual(ReverseAttachClient.formatDelay(.infinity), "inf")
        XCTAssertEqual(ReverseAttachClient.formatDelay(-5.0), "0.0s")
        XCTAssertEqual(ReverseAttachClient.formatDelay(ReverseAttachClient.maxRedialDelaySeconds), "31536000s")
    }

    func testClientHonorsRetryAfterOn429BeforeRedialing() async throws {
        let runtime = try ScriptedHTTPUpgradeRuntime(responses: [
            .init(status: 429, reason: "Too Many Requests", headers: [("Retry-After", "2")]),
            .init(status: 401, reason: "Unauthorized", headers: []),
        ])
        defer { runtime.stop() }

        var config = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(runtime.port)")!,
            session: "s",
            secret: "right",
            profile: .owner,
            deadline: Date().addingTimeInterval(15),
            computerId: "cid-429"
        )
        // Tiny backoff so any failure to honor Retry-After would redial in <0.1s.
        config.initialBackoff = 0.05
        config.maxBackoff = 0.1

        let states = LockedArray<ReverseAttachClient.State>()
        let client = ReverseAttachClient(
            config: config,
            server: MCPServer(name: "t", version: "0", tools: [EchoTool()]),
            onStateChange: { states.append($0) }
        )
        await client.start()

        var state = await client.state
        for _ in 0..<200 {
            if case .ended = state { break }
            try await Task.sleep(nanoseconds: 50_000_000)
            state = await client.state
        }

        XCTAssertEqual(state, .ended(.handshakeRejected(401)))
        let events = runtime.events
        XCTAssertEqual(events.map(\.status), [429, 401])
        XCTAssertEqual(events.map(\.path), ["/tools/attach/s/cid-429", "/tools/attach/s/cid-429"])

        let waitSeconds = states.snapshot().compactMap { s -> Double? in
            if case .waitingToRedial(let sec) = s { return sec }
            return nil
        }
        XCTAssertEqual(waitSeconds.count, 1)
        XCTAssertGreaterThanOrEqual(waitSeconds[0], 2.0, "scheduled wait must honor Retry-After: 2")

        let wallElapsed = events[1].at.timeIntervalSince(events[0].at)
        XCTAssertGreaterThanOrEqual(wallElapsed, 1.9, "real dialer must not redial before Retry-After elapses (elapsed=\(wallElapsed)s)")
    }

    func testRetryAfterPastDeadlineStopsWithoutRedialing() async throws {
        let runtime = try ScriptedHTTPUpgradeRuntime(responses: [
            .init(status: 429, reason: "Too Many Requests", headers: [("Retry-After", "30")]),
        ])
        defer { runtime.stop() }

        var config = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(runtime.port)")!,
            session: "s",
            secret: "right",
            profile: .owner,
            deadline: Date().addingTimeInterval(2.0),
            computerId: "cid-deadline"
        )
        config.initialBackoff = 0.05
        config.maxBackoff = 0.1

        let client = ReverseAttachClient(
            config: config,
            server: MCPServer(name: "t", version: "0", tools: [EchoTool()])
        )
        await client.start()

        var state = await client.state
        for _ in 0..<100 {
            if case .ended = state { break }
            try await Task.sleep(nanoseconds: 50_000_000)
            state = await client.state
        }

        XCTAssertEqual(state, .ended(.deadline))
        XCTAssertEqual(runtime.events.count, 1, "must not redial when Retry-After exceeds remaining deadline")
    }

    func testSwitchboardModeAlsoHonorsRetryAfterOn429() async throws {
        let runtime = try ScriptedHTTPUpgradeRuntime(responses: [
            .init(status: 429, reason: "Too Many Requests", headers: [("Retry-After", "2")]),
            .init(status: 403, reason: "Forbidden", headers: []),
        ])
        defer { runtime.stop() }

        var config = ReverseAttachClient.Config.switchboard(
            url: URL(string: "ws://127.0.0.1:\(runtime.port)/vm/attach")!,
            secret: "s",
            profile: .owner
        )
        config.initialBackoff = 0.05
        config.maxBackoff = 0.1
        config.credentialRetry = 10

        let states = LockedArray<ReverseAttachClient.State>()
        let client = ReverseAttachClient(
            config: config,
            server: MCPServer(name: "t", version: "0", tools: [EchoTool()]),
            onStateChange: { states.append($0) }
        )
        await client.start()

        for _ in 0..<100 {
            if runtime.events.count >= 2 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        await client.cancel()

        let events = runtime.events
        XCTAssertGreaterThanOrEqual(events.count, 2)
        let wallElapsed = events[1].at.timeIntervalSince(events[0].at)
        XCTAssertGreaterThanOrEqual(wallElapsed, 1.9, "switchboard dialer must honor Retry-After (elapsed=\(wallElapsed)s)")
    }

    func testHugeRetryAfterWithDistantFutureDeadlineAdvertisedWaitEqualsActualWait() async throws {
        let runtime = try ScriptedHTTPUpgradeRuntime(responses: [
            .init(status: 429, reason: "Too Many Requests", headers: [("Retry-After", "10000000000000000000000")]),
            .init(status: 401, reason: "Unauthorized", headers: []),
        ])
        defer { runtime.stop() }

        var config = ReverseAttachClient.Config.switchboard(
            url: URL(string: "ws://127.0.0.1:\(runtime.port)/vm/attach")!,
            secret: "s",
            profile: .owner
        )
        config.initialBackoff = 0.05
        config.maxBackoff = 0.1
        config.deadline = .distantFuture

        let states = LockedArray<ReverseAttachClient.State>()
        let logs = LockedArray<String>()
        let client = ReverseAttachClient(
            config: config,
            server: MCPServer(name: "t", version: "0", tools: [EchoTool()]),
            onStateChange: { states.append($0) },
            log: { logs.append($0) }
        )
        await client.start()

        for _ in 0..<100 {
            let hasWaiting = states.snapshot().contains {
                if case .waitingToRedial = $0 { return true }
                return false
            }
            if hasWaiting && !logs.snapshot().isEmpty { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        // Let a short window pass to confirm the client stays in waitingToRedial rather than redialing early.
        try await Task.sleep(nanoseconds: 200_000_000)
        let currentState = await client.state
        await client.cancel()

        let advertisedWaits = states.snapshot().compactMap { state -> TimeInterval? in
            if case .waitingToRedial(let sec) = state { return sec }
            return nil
        }
        XCTAssertEqual(advertisedWaits, [ReverseAttachClient.maxRedialDelaySeconds])
        XCTAssertEqual(currentState, .waitingToRedial(seconds: ReverseAttachClient.maxRedialDelaySeconds))
        XCTAssertEqual(runtime.events.count, 1, "client must remain waiting for the clamped delay, not redial early")

        let expectedFormatted = ReverseAttachClient.formatDelay(ReverseAttachClient.maxRedialDelaySeconds)
        let redialLogs = logs.snapshot().filter { $0.contains("redial attempt #1") }
        XCTAssertEqual(redialLogs.count, 1)
        XCTAssertTrue(redialLogs[0].contains("in \(expectedFormatted)"), "log must advertise exact clamped wait: \(redialLogs[0])")
        XCTAssertTrue(redialLogs[0].contains("Retry-After \(expectedFormatted)"), "log must advertise exact clamped Retry-After: \(redialLogs[0])")
    }

    func testInvalidRetryAfterFallsBackToLocalBackoff() async throws {
        let runtime = try ScriptedHTTPUpgradeRuntime(responses: [
            .init(status: 429, reason: "Too Many Requests", headers: [("Retry-After", "1e-3")]),
            .init(status: 401, reason: "Unauthorized", headers: []),
        ])
        defer { runtime.stop() }

        var config = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(runtime.port)")!,
            session: "s",
            secret: "right",
            profile: .owner,
            deadline: Date().addingTimeInterval(15),
            computerId: "cid-invalid-ra"
        )
        config.initialBackoff = 0.4
        config.maxBackoff = 0.4

        let states = LockedArray<ReverseAttachClient.State>()
        let client = ReverseAttachClient(
            config: config,
            server: MCPServer(name: "t", version: "0", tools: [EchoTool()]),
            onStateChange: { states.append($0) }
        )
        await client.start()

        var state = await client.state
        for _ in 0..<100 {
            if case .ended = state { break }
            try await Task.sleep(nanoseconds: 50_000_000)
            state = await client.state
        }

        XCTAssertEqual(state, .ended(.handshakeRejected(401)))
        let waitSeconds = states.snapshot().compactMap { s -> Double? in
            if case .waitingToRedial(let sec) = s { return sec }
            return nil
        }
        XCTAssertEqual(waitSeconds.count, 1)
        // redialDelay(0.4, unit: 0...1) is in [0.2, 0.4]; 1e-3 must be ignored.
        XCTAssertGreaterThanOrEqual(waitSeconds[0], 0.2)
    }

    func testTimeWaitOracleDetectsGracefulLoopbackCloseAndRejectsBadOutput() throws {
        // Negative controls: unparseable output must throw, not return 0.
        XCTAssertThrowsError(try Self.parseNetstatTimeWaitCount(output: "", port: 12345))
        XCTAssertThrowsError(try Self.parseNetstatTimeWaitCount(output: "garbage output without header", port: 12345))
        XCTAssertThrowsError(try Self.parseSysctlPcbCount(output: ""))
        XCTAssertThrowsError(try Self.parseSysctlPcbCount(output: "not-an-int"))

        let cleanHeader = "Active Internet connections (including servers)\nProto Recv-Q Send-Q  Local Address          Foreign Address        (state)\n"
        XCTAssertEqual(try Self.parseNetstatTimeWaitCount(output: cleanHeader, port: 12345), 0)
        XCTAssertEqual(try Self.parseSysctlPcbCount(output: "95\n"), 95)

        // Positive control: graceful loopback closes from client side must produce real TIME_WAIT
        // sockets visible to the oracle (either per-port netstat or sysctl TCP PCB count).
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenFD, 0)
        defer { Darwin.close(listenFD) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindResult, 0)
        XCTAssertEqual(Darwin.listen(listenFD, 16), 0)

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &boundLen)
            }
        }
        XCTAssertEqual(nameResult, 0)
        let boundPort = UInt16(bigEndian: boundAddr.sin_port)
        XCTAssertGreaterThan(boundPort, 0)

        let baseline = try Self.sampleSocketOracle(port: boundPort)
        if case .netstatPortTimeWait(let count) = baseline {
            XCTAssertEqual(count, 0)
        }

        for _ in 0..<10 {
            let clientFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(clientFD, 0)
            var serverAddr = boundAddr
            let connectResult = withUnsafePointer(to: &serverAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(clientFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            XCTAssertEqual(connectResult, 0)

            let acceptedFD = Darwin.accept(listenFD, nil, nil)
            XCTAssertGreaterThanOrEqual(acceptedFD, 0)

            // Active close from clientFD puts client endpoint into TIME_WAIT once peer closes.
            Darwin.close(clientFD)
            var buf = [UInt8](repeating: 0, count: 16)
            _ = Darwin.read(acceptedFD, &buf, buf.count)
            Darwin.close(acceptedFD)
        }

        var observedDelta = 0
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            let sample = try Self.sampleSocketOracle(port: boundPort)
            observedDelta = Self.oracleDelta(sample: sample, baseline: baseline)
            if observedDelta >= 5 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertGreaterThanOrEqual(
            observedDelta,
            5,
            "TIME_WAIT oracle failed to observe 10 graceful loopback closes on port \(boundPort)"
        )
    }

    /// Regression soak with the real dialer: same-`computerId` rapid reconnect loop.
    /// Defaults to 5s in normal `swift test`; set `OAB_SOAK_SECONDS=60` for the full 60s soak.
    /// Records handshake statuses, wait times after 429, and `netstat` TIME_WAIT counts.
    func testSameIdRapidReconnectSoakNoTimeWaitStorm() async throws {
        let soakSeconds = Double(ProcessInfo.processInfo.environment["OAB_SOAK_SECONDS"] ?? "") ?? 5.0
        let retryAfter = 2
        let runtime = try SoakThrottlingWebSocketRuntime(cooldownSeconds: 2.0, retryAfterHeader: retryAfter)
        defer { runtime.stop() }

        var config = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(runtime.port)")!,
            session: "soak",
            secret: "secret",
            profile: .owner,
            deadline: Date().addingTimeInterval(soakSeconds + 15),
            computerId: "soak-same-id"
        )
        config.initialBackoff = 0.2
        config.maxBackoff = 0.5

        let waitTimes = LockedArray<Double>()
        let client = ReverseAttachClient(
            config: config,
            server: MCPServer(name: "t", version: "0", tools: [EchoTool()]),
            onStateChange: { state in
                if case .waitingToRedial(let sec) = state {
                    waitTimes.append(sec)
                }
            }
        )

        let baselineSample = try Self.sampleSocketOracle(port: runtime.port)
        var timeWaitSamples: [(elapsed: Double, count: Int)] = []
        let start = Date()
        timeWaitSamples.append((0.0, Self.oracleDelta(sample: baselineSample, baseline: baselineSample)))

        await client.start()
        while Date().timeIntervalSince(start) < soakSeconds {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let elapsed = Date().timeIntervalSince(start)
            let sample = try Self.sampleSocketOracle(port: runtime.port)
            timeWaitSamples.append((elapsed, Self.oracleDelta(sample: sample, baseline: baselineSample)))
        }
        let stateBeforeCancel = await client.state
        if case .ended = stateBeforeCancel {
            XCTFail("client ended early during soak: \(stateBeforeCancel)")
        }
        await client.cancel()
        let endSample = try Self.sampleSocketOracle(port: runtime.port)
        timeWaitSamples.append((Date().timeIntervalSince(start), Self.oracleDelta(sample: endSample, baseline: baselineSample)))

        let records = runtime.records
        let statuses = records.map(\.status)
        let count101 = statuses.filter { $0 == 101 }.count
        let count429 = statuses.filter { $0 == 429 }.count

        var post429Deltas: [TimeInterval] = []
        for i in 0..<(records.count - 1) where records[i].status == 429 {
            post429Deltas.append(records[i + 1].at.timeIntervalSince(records[i].at))
        }

        let maxTimeWait = timeWaitSamples.map(\.count).max() ?? 0
        let endTimeWait = timeWaitSamples.last?.count ?? 0

        print("""
        [SOAK] duration=\(String(format: "%.1f", soakSeconds))s port=\(runtime.port) \
        total_dials=\(records.count) 101=\(count101) 429=\(count429) \
        post_429_deltas_s=\(post429Deltas.map { String(format: "%.2f", $0) }) \
        scheduled_waits_s=\(waitTimes.snapshot().map { String(format: "%.2f", $0) }) \
        time_wait_samples=\(timeWaitSamples.map { "\(String(format: "%.1f", $0.elapsed))s:\($0.count)" }) \
        max_time_wait=\(maxTimeWait) end_time_wait=\(endTimeWait)
        """)

        let minExpectedDials = max(3, Int(soakSeconds / 3.0))
        XCTAssertGreaterThanOrEqual(records.count, minExpectedDials, "expected at least \(minExpectedDials) dials during \(soakSeconds)s soak")
        XCTAssertGreaterThanOrEqual(count101, 1, "expected at least one 101 upgrade")
        XCTAssertGreaterThanOrEqual(count429, 1, "expected at least one 429 throttle response")
        XCTAssertFalse(post429Deltas.isEmpty, "expected at least one post-429 redial delta")
        XCTAssertTrue(records.allSatisfy { $0.path == "/tools/attach/soak/soak-same-id" }, "all dials must use same computerId path")

        for delta in post429Deltas {
            XCTAssertGreaterThanOrEqual(
                delta,
                Double(retryAfter) - 0.1,
                "immediate redial after 429 detected: delta=\(delta)s < Retry-After=\(retryAfter)s"
            )
        }
        XCTAssertLessThan(maxTimeWait, 50, "TIME_WAIT storm detected: max TIME_WAIT=\(maxTimeWait)")
    }

    private enum TimeWaitMeasurementError: Error, CustomStringConvertible {
        case launchFailed(String)
        case nonZeroExit(String, Int32, String)
        case unparseableOutput(String)

        var description: String {
            switch self {
            case .launchFailed(let msg): return "socket oracle launch failed: \(msg)"
            case .nonZeroExit(let tool, let code, let err): return "\(tool) exited \(code): \(err)"
            case .unparseableOutput(let msg): return "socket oracle output unparseable: \(msg)"
            }
        }
    }

    private enum SocketOracleSample: Sendable {
        case netstatPortTimeWait(Int)
        case sysctlTcpPcbCount(Int)
    }

    private static func oracleDelta(sample: SocketOracleSample, baseline: SocketOracleSample) -> Int {
        switch (sample, baseline) {
        case (.netstatPortTimeWait(let count), _):
            return count
        case (.sysctlTcpPcbCount(let current), .sysctlTcpPcbCount(let base)):
            return max(0, current - base)
        case (.sysctlTcpPcbCount(let current), _):
            return current
        }
    }

    private static func sampleSocketOracle(port: UInt16) throws -> SocketOracleSample {
        let (status, out, err) = try runTool("/usr/sbin/netstat", arguments: ["-an", "-p", "tcp"])
        guard status == 0 else {
            throw TimeWaitMeasurementError.nonZeroExit("netstat", status, err)
        }
        if !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .netstatPortTimeWait(try parseNetstatTimeWaitCount(output: out, port: port))
        }
        // Under Xcode/xctest on newer macOS, `netstat -an -p tcp` can emit empty output
        // when `net.inet.tcp.pcblist_n` is restricted; fall back to `sysctl net.inet.tcp.pcbcount`.
        let (sysStatus, sysOut, sysErr) = try runTool("/usr/sbin/sysctl", arguments: ["-n", "net.inet.tcp.pcbcount"])
        guard sysStatus == 0 else {
            throw TimeWaitMeasurementError.nonZeroExit("sysctl", sysStatus, sysErr)
        }
        return .sysctlTcpPcbCount(try parseSysctlPcbCount(output: sysOut))
    }

    private static func runTool(_ path: String, arguments: [String]) throws -> (Int32, String, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            throw TimeWaitMeasurementError.launchFailed("\(path): \(error.localizedDescription)")
        }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let out = String(decoding: data, as: UTF8.self)
        let err = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (proc.terminationStatus, out, err)
    }

    static func parseNetstatTimeWaitCount(output: String, port: UInt16) throws -> Int {
        let lines = output.components(separatedBy: "\n")
        let hasHeader = lines.contains { $0.contains("Proto") && $0.contains("Local Address") }
        guard hasHeader else {
            throw TimeWaitMeasurementError.unparseableOutput("missing Proto/Local Address header")
        }
        let dotPort = ".\(port) "
        let colonPort = ":\(port) "
        return lines.filter { line in
            line.contains("TIME_WAIT") && (line.contains(dotPort) || line.contains(colonPort))
        }.count
    }

    static func parseSysctlPcbCount(output: String) throws -> Int {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let count = Int(trimmed), count >= 0 else {
            throw TimeWaitMeasurementError.unparseableOutput("invalid pcbcount: \(trimmed)")
        }
        return count
    }
}

private final class LockedArray<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    func snapshot() -> [T] { lock.lock(); defer { lock.unlock() }; return items }
}
