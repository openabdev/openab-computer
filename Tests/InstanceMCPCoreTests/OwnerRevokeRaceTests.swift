import Foundation
import Network
import XCTest
@testable import InstanceMCPCore

// Revoke ordering for owner grants. Every race here is forced by a gate or a hook,
// never by a sleep: a parked call or mint waits on an AsyncStream that only the test (or task cancellation) ends.

/// A tool that parks until its task is cancelled, then records the cancellation and throws.
struct HeldTool: Tool {
    final class Probe: @unchecked Sendable {
        let started = XCTestExpectation(description: "held call started")
        let cancelled = XCTestExpectation(description: "held call observed cancellation")
        /// Never yields. The continuation is kept here so the stream cannot finish on its own.
        let gate: AsyncStream<Void>
        private let keeper: AsyncStream<Void>.Continuation

        init() {
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            gate = stream
            keeper = continuation
        }
    }

    let name = "held"
    let description = "parks until cancelled"
    let inputSchema: JSONValue = ["type": "object"]
    let probe: Probe

    func call(arguments: JSONValue) async throws -> ToolResult {
        probe.started.fulfill()
        // Ends only when the calling task is cancelled.
        for await _ in probe.gate {}
        probe.cancelled.fulfill()
        throw CancellationError()
    }
}

/// Records what a revoke hook saw. The hook runs on the actor, so this is written from one place at a time.
final class HookRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var bindings: [OwnerTable.Binding?] = []

    func add(_ binding: OwnerTable.Binding?) { lock.withLock { bindings.append(binding) } }
    var all: [OwnerTable.Binding?] { lock.withLock { bindings } }
}

/// A plain ws:// runtime. After the upgrade it sends `initialize` (id 1) and one `held` call (id 2), then records every
/// id the Mac sends back and signals once the socket is gone.
final class HeldCallRuntime: @unchecked Sendable {
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "held-call-runtime")
    private let lock = NSLock()
    private var ids: [Int] = []
    private var didClose = false
    let closed = XCTestExpectation(description: "runtime saw the socket close")

    var repliedIDs: [Int] { lock.withLock { ids } }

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

    func stop() { listener.cancel() }

    private func accept(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.sendText(conn, ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                     "params": ["protocolVersion": "2025-06-18", "capabilities": [:],
                                                "clientInfo": ["name": "openab-pty", "version": "t"]]])
                self.sendText(conn, ["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                     "params": ["name": "held", "arguments": [:]]])
                self.receive(conn)
            case .failed, .cancelled:
                self.markClosed()
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func receive(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if error != nil || meta?.opcode == .close {
                self.markClosed()
                conn.cancel()
                return
            }
            if let data, let value = try? JSONCoding.decoder.decode(JSONValue.self, from: data), let id = value["id"]?.intValue {
                self.lock.withLock { self.ids.append(id) }
            }
            self.receive(conn)
        }
    }

    private func markClosed() {
        let first = lock.withLock { () -> Bool in
            if didClose { return false }
            didClose = true
            return true
        }
        if first { closed.fulfill() }
    }

    private func sendText(_ conn: NWConnection, _ value: JSONValue) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "t", metadata: [meta])
        conn.send(content: try! JSONCoding.encoder.encode(value), contentContext: ctx, isComplete: true, completion: .idempotent)
    }
}

final class OwnerRevokeRaceTests: XCTestCase {
    /// A reconnect that takes the table lock after revoke removed the row is refused. The hook runs inside revoke,
    /// after the row is gone and before anything is closed, so the reconnect here is the one that happens in that window.
    func testReconnectIsRefusedWhenRevokeRemovedTheRowFirst() async throws {
        let mgr = AttachManager(server: MCPServer(name: "t", version: "0", tools: []), ownerGate: FakeOwnerGate())
        let grant = try await mgr.createOwner(ownerRequest("s-race", secret: "fake-owner-secret-0001"), principal: "a@b")
        let table = mgr.ownerTable
        let before = table.bind(grant.id, secret: "fake-owner-secret-0001", now: Date())
        XCTAssertNotNil(before, "the row is bindable before the revoke")

        let seen = HookRecord()
        await mgr.setAfterOwnerRowRemoved { id in
            seen.add(table.bind(id, secret: "fake-owner-secret-0001", now: Date()))
        }
        await mgr.revoke(grant.id)

        XCTAssertEqual(seen.all.count, 1, "the hook ran once, inside the revoke")
        XCTAssertNil(seen.all[0], "a reconnect inside the revoke window was accepted")
        XCTAssertTrue(table.ids.isEmpty, "the row is gone")
        if let before {
            XCTAssertFalse(table.isCurrent(before, now: Date()), "the binding taken before the revoke is still current")
        }
    }

    /// A revoke that runs during the owner mint removes the pending row. The minted secret is dropped at commit, the
    /// create throws, and no client is ever built, so nothing dials.
    func testRevokeDuringMintDiscardsTheSecretAndDialsNothing() async throws {
        let minting = XCTestExpectation(description: "mint reached")
        let (gate, release) = AsyncStream<Void>.makeStream()
        let mint: @Sendable (URL, String, String, TimeInterval) async throws -> (secret: String, expiresIn: TimeInterval) = { _, _, _, _ in
            minting.fulfill()
            for await _ in gate {}   // parks until the test finishes the stream
            return (secret: "fake-minted-secret", expiresIn: 3600)
        }
        let mgr = AttachManager(server: MCPServer(name: "t", version: "0", tools: []), ownerGate: FakeOwnerGate(), mint: mint)
        let create = Task {
            try await mgr.createOwner(ownerRequest("s-mint", secret: nil, admin: "fake-admin"), principal: "a@b")
        }
        await fulfillment(of: [minting], timeout: 10)

        let pending = mgr.ownerTable.ids
        XCTAssertEqual(pending.count, 1, "the pending row exists while the mint runs")
        await mgr.revoke(pending[0])
        release.finish()

        do {
            _ = try await create.value
            XCTFail("a grant revoked during its mint was created")
        } catch let failure as AttachManager.Failure {
            XCTAssertEqual(failure, .revokedDuringCreate)
        }
        XCTAssertTrue(mgr.ownerTable.ids.isEmpty, "no row was left behind")
        let listed = await mgr.list()
        XCTAssertTrue(listed.isEmpty, "no grant was recorded")
        let clients = await mgr.clientCount
        XCTAssertEqual(clients, 0, "a client was built, so a dial could start")
    }

    /// Revoke with a call in flight: the call is cancelled, its reply is dropped on the actor, and the runtime never
    /// receives it. The held call ends only when the revoke cancels it.
    func testRevokeCancelsAnInFlightCallAndDropsItsReply() async throws {
        let runtime = try HeldCallRuntime()
        defer { runtime.stop() }
        let probe = HeldTool.Probe()
        var config = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(runtime.port)")!,
            session: "s-inflight", secret: "fake-secret", profile: .owner,
            deadline: Date().addingTimeInterval(60))
        config.keepaliveInterval = 0
        let client = ReverseAttachClient(config: config,
                                         server: MCPServer(name: "t", version: "0", tools: [HeldTool(probe: probe)]))
        let dropped = XCTestExpectation(description: "late reply dropped")
        await client.setOnDroppedReply { dropped.fulfill() }
        await client.start()

        await fulfillment(of: [probe.started], timeout: 10)
        await client.cancel()
        await fulfillment(of: [probe.cancelled, dropped, runtime.closed], timeout: 10)
        XCTAssertFalse(runtime.repliedIDs.contains(2), "the cancelled call's reply reached the runtime: \(runtime.repliedIDs)")
    }
}

/// Owner row lifetime: a grant that ends, and a row past its deadline, do not keep the secret.
final class OwnerRowLifetimeTests: XCTestCase {
    /// An ended grant is swept through the revoke path: the owner row and its secret are gone, the grant is gone,
    /// and the revoke ran, so a later DELETE finds no grant to answer for (not a 404 for a row left behind).
    func testEndedOwnerGrantIsRevokedBySweep() async throws {
        let mgr = AttachManager(server: MCPServer(name: "t", version: "0", tools: []), ownerGate: FakeOwnerGate())
        let grant = try await mgr.createOwner(ownerRequest("s-ended", secret: "fake-owner-secret-0002"), principal: "a@b")
        XCTAssertNotNil(mgr.ownerTable.bind(grant.id, secret: "fake-owner-secret-0002", now: Date()))
        let hooked = HookRecord()
        await mgr.setAfterOwnerRowRemoved { _ in hooked.add(nil) }

        await mgr.update(grant.id, state: .ended(.sessionEnded))
        await mgr.sweep()

        XCTAssertEqual(hooked.all.count, 1, "sweep went through revoke, which removed the owner row")
        XCTAssertTrue(mgr.ownerTable.ids.isEmpty, "the owner row outlived its ended grant")
        XCTAssertNil(mgr.ownerTable.bind(grant.id, secret: "fake-owner-secret-0002", now: Date()), "the secret is still bindable")
        let leftover = await mgr.get(grant.id)
        XCTAssertNil(leftover)
        let removed = await mgr.revokeIfPresent(grant.id)
        XCTAssertFalse(removed, "nothing is left to revoke")
    }

    /// the state change itself retires an ended owner grant, with no sweep call.
    func testEndedOwnerGrantIsRetiredByUpdateWithoutSweep() async throws {
        let mgr = AttachManager(server: MCPServer(name: "t", version: "0", tools: []), ownerGate: FakeOwnerGate())
        let grant = try await mgr.createOwner(ownerRequest("s-ended2", secret: "fake-owner-secret-0005"), principal: "a@b")
        await mgr.update(grant.id, state: .ended(.sessionEnded))
        XCTAssertTrue(mgr.ownerTable.ids.isEmpty, "the owner row outlived its ended grant")
        XCTAssertNil(mgr.ownerTable.bind(grant.id, secret: "fake-owner-secret-0005", now: Date()))
        let leftover = await mgr.get(grant.id)
        XCTAssertNil(leftover)
    }

    /// The production sweep drops owner rows past their deadline even when no grant owns them.
    func testSweepDropsExpiredOwnerRows() async throws {
        let mgr = AttachManager(server: MCPServer(name: "t", version: "0", tools: []), ownerGate: FakeOwnerGate())
        mgr.ownerTable.insert(OwnerTable.Row(id: "orphan-expired", session: "s", secret: "fake-owner-secret-0003",
                                             expiresAt: Date().addingTimeInterval(-1)))
        mgr.ownerTable.insert(OwnerTable.Row(id: "orphan-live", session: "s2", secret: "fake-owner-secret-0004",
                                             expiresAt: Date().addingTimeInterval(600)))
        await mgr.sweep()
        XCTAssertEqual(mgr.ownerTable.ids, ["orphan-live"])
    }
}
