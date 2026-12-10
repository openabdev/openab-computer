import Foundation
import XCTest
@testable import InstanceMCPCore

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
}
