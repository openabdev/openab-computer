import Foundation
import XCTest
@testable import InstanceMCPCore

// the owner binding is checked on every frame of an attached socket, not only the first.
// A fake clock moves time; the runtime (GatedRuntime) sends a further frame once the dial is attached.

private final class AttachFakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date
    init(_ t: Date) { self.t = t }
    var now: Date { lock.withLock { t } }
    func advance(to d: Date) { lock.withLock { t = d } }
}

final class OwnerAttachedFrameTests: XCTestCase {
    private let id = "frame-grant-1"
    private let secret = "fake-owner-secret-frame-0001"

    private func attached(_ runtime: GatedRuntime, table: OwnerTable, clock: AttachFakeClock, expiry: Date,
                          states: Events<ReverseAttachClient.State>) async throws -> ReverseAttachClient {
        var config = ReverseAttachClient.Config(
            runtime: URL(string: "ws://127.0.0.1:\(runtime.port)")!,
            session: "s-owner", secret: secret, profile: .owner, deadline: expiry)
        config.keepaliveInterval = 0
        config.owner = .init(table: table, id: id)
        config.now = { clock.now }
        let c = ReverseAttachClient(config: config, server: MCPServer(name: "t", version: "0", tools: []),
                                    onStateChange: { states.record($0) })
        await c.start()
        await fulfillment(of: [runtime.dialed.expect("socket 1") { $0 >= 1 }], timeout: 10)
        runtime.sendInitialize(1)
        await fulfillment(of: [states.expect("attached") { $0 == .attached }], timeout: 10)
        return c
    }

    /// The row expires after the attach. The next frame closes the socket as grant_expired.
    func testExpiryAfterAttachClosesTheSocketOnTheNextFrame() async throws {
        let runtime = try GatedRuntime(); defer { runtime.stop() }
        let start = Date()
        let expiry = start.addingTimeInterval(3600)
        let clock = AttachFakeClock(start)
        let table = OwnerTable()
        table.insert(.init(id: id, session: "s-owner", secret: secret, expiresAt: expiry))
        let states = Events<ReverseAttachClient.State>()
        let c = try await attached(runtime, table: table, clock: clock, expiry: expiry, states: states)

        clock.advance(to: expiry.addingTimeInterval(1))
        runtime.sendInitialize(1)

        await fulfillment(of: [states.expect("expired") { $0 == .ended(.grantExpired) }], timeout: 10)
        await c.cancel()
    }

    /// A newer bind supersedes the older attached socket. The next frame on the older one closes it as replaced.
    func testSupersedingBindEndsTheOlderAttachedSocket() async throws {
        let runtime = try GatedRuntime(); defer { runtime.stop() }
        let start = Date()
        let expiry = start.addingTimeInterval(3600)
        let clock = AttachFakeClock(start)
        let table = OwnerTable()
        table.insert(.init(id: id, session: "s-owner", secret: secret, expiresAt: expiry))
        let states = Events<ReverseAttachClient.State>()
        let c = try await attached(runtime, table: table, clock: clock, expiry: expiry, states: states)

        XCTAssertNotNil(table.bind(id, secret: secret, now: clock.now), "the newer bind")
        runtime.sendInitialize(1)

        await fulfillment(of: [states.expect("replaced") { $0 == .ended(.replaced) }], timeout: 10)
        await c.cancel()
    }

    /// no frame arrives after expiry. The socket still closes on its own at the row's expiry.
    func testExpiryClosesAnIdleSocketWithoutAnyFrame() async throws {
        let runtime = try GatedRuntime(); defer { runtime.stop() }
        let start = Date()
        let expiry = start.addingTimeInterval(3600)
        let clock = AttachFakeClock(start)
        let table = OwnerTable()
        table.insert(.init(id: id, session: "s-owner", secret: secret, expiresAt: expiry))
        let states = Events<ReverseAttachClient.State>()
        let c = try await attached(runtime, table: table, clock: clock, expiry: expiry, states: states)

        clock.advance(to: expiry.addingTimeInterval(1))   // no runtime frame is sent

        await fulfillment(of: [states.expect("expired idle") { $0 == .ended(.grantExpired) }], timeout: 10)
        await c.cancel()
    }
}
