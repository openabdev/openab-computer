import Foundation
import Network
import XCTest
@testable import InstanceMCPCore

// Owner dial wiring. The dial binds the owner row before it opens a socket, and
// attaches only while the binding is current. Races are forced by the runtime: it holds each upgraded socket silent
// until the test releases the first frame, so the test changes the table in the gap between bind and attach. No
// sleeps. Timing for the silent-peer tests comes from the client's own dead-peer watch.

/// Records values and resolves XCTestExpectations when a matching value arrives, or already has arrived.
final class Events<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [T] = []
    private var waiters: [(match: (T) -> Bool, expectation: XCTestExpectation)] = []

    var all: [T] { lock.withLock { values } }

    func record(_ value: T) {
        lock.withLock {
            values.append(value)
            waiters = waiters.filter { w in
                if w.match(value) { w.expectation.fulfill(); return false }
                return true
            }
        }
    }

    func expect(_ description: String, _ match: @escaping (T) -> Bool) -> XCTestExpectation {
        let e = XCTestExpectation(description: description)
        lock.withLock {
            if values.contains(where: match) { e.fulfill() } else { waiters.append((match, e)) }
        }
        return e
    }
}

/// A plain ws:// runtime. Each upgraded socket is recorded by its ordinal and stays silent until `sendInitialize`.
final class GatedRuntime: @unchecked Sendable {
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "gated-runtime")
    private let lock = NSLock()
    private var sockets: [NWConnection] = []
    /// The 1-based ordinal of each socket, in the order the runtime saw it upgrade.
    let dialed = Events<Int>()

    init() throws {
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: params, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state { self?.port = self?.listener.port?.rawValue ?? 0; ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
        listener.start(queue: queue)
        ready.wait()
    }

    func stop() {
        listener.cancel()
        lock.withLock { sockets.forEach { $0.cancel() } }
    }

    /// Release the first frame on socket `ordinal`. The client attaches on that frame.
    func sendInitialize(_ ordinal: Int) {
        let conn = lock.withLock { sockets[ordinal - 1] }
        let frame: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                "params": ["protocolVersion": "2025-06-18", "capabilities": [:],
                                           "clientInfo": ["name": "openab-pty", "version": "t"]]]
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "t", metadata: [meta])
        conn.send(content: try! JSONCoding.encoder.encode(frame), contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    private func accept(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            let ordinal = self.lock.withLock { () -> Int in
                self.sockets.append(conn)
                return self.sockets.count
            }
            self.dialed.record(ordinal)
        }
        conn.start(queue: queue)
        receive(conn)
    }

    /// Keeps the socket read, so the client's frames and close are consumed. Their content is not checked here.
    private func receive(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] _, _, _, error in
            guard let self, error == nil else { return }
            self.receive(conn)
        }
    }
}

private func isAttached(_ s: ReverseAttachClient.State) -> Bool { s == .attached }

private func redialSeconds(_ s: ReverseAttachClient.State) -> Double? {
    if case .waitingToRedial(let seconds) = s { return seconds }
    return nil
}

final class OwnerDialWiringTests: XCTestCase {
    private let id = "wire-grant-1"
    private let secret = "fake-owner-secret-wire-0001"

    /// A table holding one live owner row for `id`, with `secret` and expiry `expiry`.
    private func table(secret s: String, expiry: Date) -> OwnerTable {
        let t = OwnerTable()
        t.insert(OwnerTable.Row(id: id, session: "s-owner", secret: s, expiresAt: expiry))
        return t
    }

    /// An owner dial against `runtime`. Its deadline is the row's expiry, as `AttachManager` sets it.
    private func client(_ runtime: GatedRuntime, table: OwnerTable, secret: String, expiry: Date,
                        states: Events<ReverseAttachClient.State>,
                        tune: (inout ReverseAttachClient.Config) -> Void = { _ in }) throws -> ReverseAttachClient {
        var config = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(runtime.port)")!,
            session: "s-owner", secret: secret, profile: .owner, deadline: expiry)
        config.keepaliveInterval = 0
        config.owner = .init(table: table, id: id)
        tune(&config)
        return ReverseAttachClient(config: config,
                                   server: MCPServer(name: "t", version: "0", tools: []),
                                   onStateChange: { states.record($0) })
    }

    /// Reconnect with the presented secret while the row is live: the dial binds, and attaches once the first frame arrives.
    func testReconnectWithTheRightSecretWhileUnexpiredAttaches() async throws {
        let runtime = try GatedRuntime(); defer { runtime.stop() }
        let expiry = Date().addingTimeInterval(3600)
        let table = table(secret: secret, expiry: expiry)
        let states = Events<ReverseAttachClient.State>()
        let c = try client(runtime, table: table, secret: secret, expiry: expiry, states: states)

        await c.start()
        await fulfillment(of: [runtime.dialed.expect("socket 1") { $0 >= 1 }], timeout: 10)
        runtime.sendInitialize(1)
        await fulfillment(of: [states.expect("attached") { isAttached($0) }], timeout: 10)

        let state = await c.state
        XCTAssertEqual(state, .attached)
        XCTAssertEqual(table.ids, [id], "the row is still there after the attach")
        await c.cancel()
    }

    /// A wrong or empty secret is refused by the bind: the dial never opens a socket.
    func testWrongOrEmptySecretIsRefusedBeforeAnySocketOpens() async throws {
        let runtime = try GatedRuntime(); defer { runtime.stop() }
        let expiry = Date().addingTimeInterval(3600)
        for presented in ["fake-wrong-secret-0002", ""] {
            let table = table(secret: secret, expiry: expiry)
            let states = Events<ReverseAttachClient.State>()
            let c = try client(runtime, table: table, secret: presented, expiry: expiry, states: states)

            await c.start()
            await fulfillment(of: [states.expect("refused") {
                if case .ended = $0 { return true }
                return false
            }], timeout: 10)

            XCTAssertEqual(states.all.last, .ended(.handshakeRejected(401)), "presented \"\(presented.count) bytes\"")
            XCTAssertFalse(states.all.contains(.attached), "a wrong secret attached")
            XCTAssertTrue(runtime.dialed.all.isEmpty, "a refused bind still opened a socket")
            await c.cancel()
        }
    }

    /// The row has expired while the grant deadline is still ahead, so the table refuses the bind. The deadline and the row
    /// are set apart on purpose: in production both are the same expiry, and the run loop stops on the deadline first.
    /// The terminal is the generic refusal (401) here, not grant_expired, because the deadline has not passed.
    func testReconnectAfterExpiryIsRefused() async throws {
        let runtime = try GatedRuntime(); defer { runtime.stop() }
        let table = table(secret: secret, expiry: Date().addingTimeInterval(-1))
        let states = Events<ReverseAttachClient.State>()
        let c = try client(runtime, table: table, secret: secret, expiry: Date().addingTimeInterval(3600), states: states)

        await c.start()
        await fulfillment(of: [states.expect("refused") {
            if case .ended = $0 { return true }
            return false
        }], timeout: 10)

        XCTAssertEqual(states.all.last, .ended(.handshakeRejected(401)))
        XCTAssertFalse(states.all.contains(.attached), "an expired row attached")
        XCTAssertTrue(runtime.dialed.all.isEmpty, "an expired row still opened a socket")
        await c.cancel()
    }

    /// Revoke removes the row first. The dial already bound and is waiting for its first frame. When the frame arrives,
    /// the binding is no longer current: the dial stops as revoked and never attaches.
    func testRevokeWhileTheDialIsInProgressDoesNotAttach() async throws {
        let runtime = try GatedRuntime(); defer { runtime.stop() }
        let expiry = Date().addingTimeInterval(3600)
        let table = table(secret: secret, expiry: expiry)
        let states = Events<ReverseAttachClient.State>()
        let c = try client(runtime, table: table, secret: secret, expiry: expiry, states: states)

        await c.start()
        await fulfillment(of: [runtime.dialed.expect("socket 1") { $0 >= 1 }], timeout: 10)
        XCTAssertNotNil(table.remove(id), "revoke's first step removes the row")
        runtime.sendInitialize(1)

        await fulfillment(of: [states.expect("stopped as revoked") { $0 == .ended(.revoked) }], timeout: 10)
        XCTAssertFalse(states.all.contains(.attached), "a revoked dial attached")
        await c.cancel()
    }

    /// A newer bind takes the row's generation while the older dial waits for its first frame. The older dial is stale:
    /// it stops as replaced and never attaches.
    func testNewerBindMakesTheOlderDialStaleAndItDoesNotAttach() async throws {
        let runtime = try GatedRuntime(); defer { runtime.stop() }
        let expiry = Date().addingTimeInterval(3600)
        let table = table(secret: secret, expiry: expiry)
        let states = Events<ReverseAttachClient.State>()
        let c = try client(runtime, table: table, secret: secret, expiry: expiry, states: states)

        await c.start()
        await fulfillment(of: [runtime.dialed.expect("socket 1") { $0 >= 1 }], timeout: 10)
        XCTAssertNotNil(table.bind(id, secret: secret, now: Date()), "the newer reconnect binds")
        runtime.sendInitialize(1)

        await fulfillment(of: [states.expect("stopped as replaced") { $0 == .ended(.replaced) }], timeout: 10)
        XCTAssertFalse(states.all.contains(.attached), "a stale dial attached")
        await c.cancel()
    }

    /// A peer that goes silent after attach is dropped by the dead-peer watch, and the redial waits in [backoff/2, backoff].
    func testSilentPeerRedialsWithJitteredBackoff() async throws {
        let runtime = try GatedRuntime(); defer { runtime.stop() }
        let expiry = Date().addingTimeInterval(3600)
        let table = table(secret: secret, expiry: expiry)
        let states = Events<ReverseAttachClient.State>()
        let c = try client(runtime, table: table, secret: secret, expiry: expiry, states: states) {
            $0.deadPeerAfter = 0.2
            $0.initialBackoff = 1
        }

        await c.start()
        await fulfillment(of: [runtime.dialed.expect("socket 1") { $0 >= 1 }], timeout: 10)
        runtime.sendInitialize(1)
        await fulfillment(of: [states.expect("attached") { isAttached($0) }], timeout: 10)

        // The runtime sends nothing more, so the watch closes the socket and the loop schedules a redial.
        await fulfillment(of: [states.expect("redial scheduled") { redialSeconds($0) != nil }], timeout: 10)
        let scheduled = states.all.compactMap(redialSeconds).first ?? -1
        XCTAssertTrue((0.5...1.0).contains(scheduled), "redial wait \(scheduled) is outside [backoff/2, backoff] = [0.5, 1.0]")

        // The redial goes through the same bind and opens a second socket.
        await fulfillment(of: [runtime.dialed.expect("socket 2") { $0 >= 2 }], timeout: 10)
        await c.cancel()
    }

    /// The same silent peer, with the grant expiring before the backoff would end. No redial is scheduled, and the dial
    /// stops as deadline.
    func testSilentPeerStopsRedialingAtExpiry() async throws {
        let runtime = try GatedRuntime(); defer { runtime.stop() }
        let expiry = Date().addingTimeInterval(2)
        let table = table(secret: secret, expiry: expiry)
        let states = Events<ReverseAttachClient.State>()
        let c = try client(runtime, table: table, secret: secret, expiry: expiry, states: states) {
            $0.deadPeerAfter = 0.2
            $0.initialBackoff = 60
        }

        await c.start()
        await fulfillment(of: [runtime.dialed.expect("socket 1") { $0 >= 1 }], timeout: 10)
        runtime.sendInitialize(1)
        await fulfillment(of: [states.expect("attached") { isAttached($0) }], timeout: 10)

        await fulfillment(of: [states.expect("stopped at expiry") { $0 == .ended(.deadline) }], timeout: 10)
        XCTAssertFalse(states.all.contains { redialSeconds($0) != nil }, "a redial was scheduled past expiry")
        XCTAssertEqual(runtime.dialed.all, [1], "a redial opened a socket past expiry")
    }
}
