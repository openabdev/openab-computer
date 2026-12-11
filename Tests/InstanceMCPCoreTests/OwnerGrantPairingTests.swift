import Foundation
import XCTest
@testable import InstanceMCPCore

/// Tests for standalone owner-grant pairing codes and identity-based `OwnerRuntimePolicy` (#332).
final class OwnerGrantPairingTests: XCTestCase {
    private func testServer() -> MCPServer {
        MCPServer(name: "test", version: "0.0.1", tools: ToolCatalog.local(agentVersion: "0.0.1"))
    }

    func testPairingCodeRequiresPresenceGate() async {
        let gate = FakeOwnerGate(.denied)
        let mgr = AttachManager(server: testServer(), ownerGate: gate)
        do {
            _ = try await mgr.createOwnerPairingCode(ttl: 3600)
            XCTFail("expected presence refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .notAuthorized(.denied))
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertEqual(gate.callCount, 1)
    }

    func testPairingCodeIsSingleUseAndExpires() async throws {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let lock = NSLock()
        let clock: @Sendable () -> Date = {
            lock.lock(); defer { lock.unlock() }
            return now
        }
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(server: testServer(), ownerGate: gate,
                                tailnetHostVerifier: { _ in true }, clock: clock)

        // Expired code is refused.
        let expiring = try await mgr.createOwnerPairingCode(ttl: 3600, codeTTL: 60)
        lock.lock(); now = now.addingTimeInterval(61); lock.unlock()
        let req = AttachManager.Request(runtime: "wss://sb.tailnet-0000.ts.net/tools/attach",
                                        session: "b5-agy", profile: .owner, ttl: 3600,
                                        secret: "sec-1", adminCredential: nil)
        do {
            _ = try await mgr.redeemOwnerPairingCode(expiring.code, request: req, principal: "tailnet-node:p1")
            XCTFail("expected expired code refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .pairingCodeInvalid)
        }

        // Fresh code succeeds once, then replay is refused.
        let fresh = try await mgr.createOwnerPairingCode(ttl: 3600, codeTTL: 600)
        let grant = try await mgr.redeemOwnerPairingCode(fresh.code, request: req, principal: "tailnet-node:p1")
        XCTAssertEqual(grant.profile, .owner)
        XCTAssertEqual(grant.session, "b5-agy")
        await mgr.revoke(grant.id)

        do {
            _ = try await mgr.redeemOwnerPairingCode(fresh.code, request: req, principal: "tailnet-node:p1")
            XCTFail("expected replay refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .pairingCodeInvalid)
        }
    }

    func testMagicDNSRuntimeRequiresVerifiedTailnetPeer() async throws {
        let gate = FakeOwnerGate(.allowed)
        let req = AttachManager.Request(runtime: "wss://sb.tailnet-0000.ts.net/tools/attach",
                                        session: "b5-agy", profile: .owner, ttl: 3600,
                                        secret: "sec-1", adminCredential: nil)

        let unverifiedMgr = AttachManager(server: testServer(), ownerGate: gate,
                                          tailnetHostVerifier: { _ in false })
        let code1 = try await unverifiedMgr.createOwnerPairingCode(ttl: 3600)
        do {
            _ = try await unverifiedMgr.redeemOwnerPairingCode(code1.code, request: req, principal: "tailnet-node:p1")
            XCTFail("expected unverified MagicDNS host refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .badRequest(OwnerRuntimePolicy.refusalMessage))
        }

        let verifiedMgr = AttachManager(server: testServer(), ownerGate: gate,
                                        tailnetHostVerifier: { host in host == "sb.tailnet-0000.ts.net" })
        let code2 = try await verifiedMgr.createOwnerPairingCode(ttl: 3600)
        let grant = try await verifiedMgr.redeemOwnerPairingCode(code2.code, request: req, principal: "tailnet-node:p1")
        XCTAssertEqual(grant.profile, .owner)
        await verifiedMgr.revoke(grant.id)
    }

    func testEndpointPairingRedemptionRequiresDirectTailnetWhoIs() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(server: testServer(), ownerGate: gate,
                                tailnetHostVerifier: { host in host == "sb.tailnet-0000.ts.net" })
        let pairing = try await mgr.createOwnerPairingCode(ttl: 3600, sessionHint: "b5-agy")
        let endpoint = MCPHTTPEndpoint(path: "/mcp", server: testServer(),
                                       auth: AuthPolicy(bearerToken: "secret-token"),
                                       attach: mgr)
        let payload: [String: Any] = [
            "pairing_code": pairing.code,
            "runtime": "wss://sb.tailnet-0000.ts.net/tools/attach",
            "session": "b5-agy",
            "ttl_secs": 3600,
            "secret": "sec-2"
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let httpReq = HTTPRequest(method: "POST", path: "/attach",
                                  headers: ["content-type": "application/json"], body: body)

        // Non-direct or missing peerNode must fail closed with 403.
        let nonDirect = await endpoint.handle(httpReq, remoteIsLoopback: false, direct: false, peerNode: nil)
        XCTAssertEqual(nonDirect.status, 403)
        let noWhoIs = await endpoint.handle(httpReq, remoteIsLoopback: false, direct: true, peerNode: nil)
        XCTAssertEqual(noWhoIs.status, 403)

        // Direct listener with verified peerNode succeeds without bearer token.
        let ok = await endpoint.handle(httpReq, remoteIsLoopback: false, direct: true, peerNode: "b5-agy")
        XCTAssertEqual(ok.status, 202)
        if let id = (try? JSONSerialization.jsonObject(with: ok.body) as? [String: Any])?["id"] as? String {
            await mgr.revoke(id)
        }
    }
}
