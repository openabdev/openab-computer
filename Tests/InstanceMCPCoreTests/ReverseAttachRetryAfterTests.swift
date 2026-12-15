import CryptoKit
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
        XCTAssertEqual(ReverseAttachClient.parseRetryAfter("1.5", now: now), 1.5)
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("-3", now: now))
        XCTAssertNil(ReverseAttachClient.parseRetryAfter("", now: now))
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
            .init(status: 429, reason: "Too Many Requests", headers: [("Retry-After", "1.5")]),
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
        XCTAssertGreaterThanOrEqual(wallElapsed, 1.4, "switchboard dialer must honor Retry-After (elapsed=\(wallElapsed)s)")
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

        var timeWaitSamples: [(elapsed: Double, count: Int)] = []
        let start = Date()
        timeWaitSamples.append((0.0, Self.countTimeWaitSockets(port: runtime.port)))

        await client.start()
        while Date().timeIntervalSince(start) < soakSeconds {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let elapsed = Date().timeIntervalSince(start)
            timeWaitSamples.append((elapsed, Self.countTimeWaitSockets(port: runtime.port)))
        }
        await client.cancel()
        timeWaitSamples.append((Date().timeIntervalSince(start), Self.countTimeWaitSockets(port: runtime.port)))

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

        XCTAssertGreaterThanOrEqual(count101, 1, "expected at least one 101 upgrade")
        XCTAssertGreaterThanOrEqual(count429, 1, "expected at least one 429 throttle response")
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

    private static func countTimeWaitSockets(port: UInt16) -> Int {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/netstat")
        proc.arguments = ["-an", "-p", "tcp"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return 0
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        let dotPort = ".\(port) "
        let colonPort = ":\(port) "
        return output
            .components(separatedBy: "\n")
            .filter { line in
                line.contains("TIME_WAIT") && (line.contains(dotPort) || line.contains(colonPort))
            }
            .count
    }
}

private final class LockedArray<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func append(_ item: T) { lock.lock(); items.append(item); lock.unlock() }
    func snapshot() -> [T] { lock.lock(); defer { lock.unlock() }; return items }
}
