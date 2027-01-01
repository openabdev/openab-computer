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
        let req = AttachManager.Request(runtime: "wss://sb.example.ts.net/tools/attach",
                                        session: "b5-agy", profile: .owner, ttl: 3600,
                                        secret: "sec-1", adminCredential: nil, legacySlot: true)
        do {
            _ = try await mgr.redeemOwnerPairingCode(expiring.code, request: req, principal: "tailnet-node:peer-1")
            XCTFail("expected expired code refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .pairingCodeInvalid)
        }

        // Fresh code succeeds once, then replay is refused.
        let fresh = try await mgr.createOwnerPairingCode(ttl: 3600, codeTTL: 600)
        let grant = try await mgr.redeemOwnerPairingCode(fresh.code, request: req, principal: "tailnet-node:peer-1")
        XCTAssertEqual(grant.profile, .owner)
        XCTAssertEqual(grant.session, "b5-agy")
        await mgr.revoke(grant.id)

        do {
            _ = try await mgr.redeemOwnerPairingCode(fresh.code, request: req, principal: "tailnet-node:peer-1")
            XCTFail("expected replay refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .pairingCodeInvalid)
        }
    }

    func testMagicDNSRuntimeRequiresVerifiedTailnetPeer() async throws {
        let gate = FakeOwnerGate(.allowed)
        let req = AttachManager.Request(runtime: "wss://sb.example.ts.net/tools/attach",
                                        session: "b5-agy", profile: .owner, ttl: 3600,
                                        secret: "sec-1", adminCredential: nil, legacySlot: true)

        let unverifiedMgr = AttachManager(server: testServer(), ownerGate: gate,
                                          tailnetHostVerifier: { _ in false })
        let code1 = try await unverifiedMgr.createOwnerPairingCode(ttl: 3600)
        do {
            _ = try await unverifiedMgr.redeemOwnerPairingCode(code1.code, request: req, principal: "tailnet-node:peer-1")
            XCTFail("expected unverified MagicDNS host refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .badRequest(OwnerRuntimePolicy.refusalMessage))
        }

        let verifiedMgr = AttachManager(server: testServer(), ownerGate: gate,
                                        tailnetHostVerifier: { host in host == "sb.example.ts.net" })
        let code2 = try await verifiedMgr.createOwnerPairingCode(ttl: 3600)
        let grant = try await verifiedMgr.redeemOwnerPairingCode(code2.code, request: req, principal: "tailnet-node:peer-1")
        XCTAssertEqual(grant.profile, .owner)
        await verifiedMgr.revoke(grant.id)
    }

    func testEndpointPairingRedemptionRequiresDirectTailnetWhoIs() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(server: testServer(), ownerGate: gate,
                                tailnetHostVerifier: { host in host == "sb.example.ts.net" })
        let pairing = try await mgr.createOwnerPairingCode(ttl: 3600, sessionHint: "b5-agy")
        let endpoint = MCPHTTPEndpoint(path: "/mcp", server: testServer(),
                                       auth: AuthPolicy(bearerToken: "secret-token"),
                                       attach: mgr)
        let payload: [String: Any] = [
            "pairing_code": pairing.code,
            "runtime": "wss://sb.example.ts.net/tools/attach",
            "session": "b5-agy",
            "ttl_secs": 3600,
            "secret": "sec-2",
            "legacy_slot": true
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let httpReq = HTTPRequest(method: "POST", path: "/attach",
                                  headers: ["content-type": "application/json"], body: body)

        // Non-direct or missing peerNode must fail closed with 403.
        let nonDirect = await endpoint.handle(httpReq, remoteIsLoopback: false, direct: false, peerIdentity: nil)
        XCTAssertEqual(nonDirect.status, 403)
        let noWhoIs = await endpoint.handle(httpReq, remoteIsLoopback: false, direct: true, peerIdentity: nil)
        XCTAssertEqual(noWhoIs.status, 403)

        // Direct listener with verified peerNode succeeds without bearer token.
        let ok = await endpoint.handle(httpReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "b5-agy", user: nil, tags: []))
        XCTAssertEqual(ok.status, 202)
        if let id = (try? JSONSerialization.jsonObject(with: ok.body) as? [String: Any])?["id"] as? String {
            await mgr.revoke(id)
        }
    }

    func testSessionHintMismatchDoesNotConsumePairingCode() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(server: testServer(), ownerGate: gate,
                                tailnetHostVerifier: { host in host == "sb.example.ts.net" })
        let pairing = try await mgr.createOwnerPairingCode(ttl: 3600, sessionHint: "b5-agy")

        let mismatched = AttachManager.Request(runtime: "wss://sb.example.ts.net/tools/attach",
                                               session: "e2e-338", profile: .owner, ttl: 3600,
                                               secret: "sec-1", adminCredential: nil, legacySlot: true)
        do {
            _ = try await mgr.redeemOwnerPairingCode(pairing.code, request: mismatched, principal: "tailnet-node:peer-1")
            XCTFail("expected session mismatch refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .badRequest("session does not match pairing code"))
        }

        // Retrying the same pairing code with the matching session must succeed.
        let matched = AttachManager.Request(runtime: "wss://sb.example.ts.net/tools/attach",
                                            session: "b5-agy", profile: .owner, ttl: 3600,
                                            secret: "sec-1", adminCredential: nil, legacySlot: true)
        let grant = try await mgr.redeemOwnerPairingCode(pairing.code, request: matched, principal: "tailnet-node:peer-1")
        XCTAssertEqual(grant.profile, .owner)
        XCTAssertEqual(grant.session, "b5-agy")
        await mgr.revoke(grant.id)

        // Single-use semantics remain intact once the grant has been created.
        do {
            _ = try await mgr.redeemOwnerPairingCode(pairing.code, request: matched, principal: "tailnet-node:peer-1")
            XCTFail("expected replay refusal after grant creation")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .pairingCodeInvalid)
        }
    }

    func testPreGrantValidationFailureDoesNotConsumePairingCode() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(server: testServer(), ownerGate: gate,
                                tailnetHostVerifier: { host in host == "sb.example.ts.net" })
        let pairing = try await mgr.createOwnerPairingCode(ttl: 3600)

        let badRuntime = AttachManager.Request(runtime: "http://sb.example.ts.net/tools/attach",
                                               session: "b5-agy", profile: .owner, ttl: 3600,
                                               secret: "sec-1", adminCredential: nil, legacySlot: true)
        do {
            _ = try await mgr.redeemOwnerPairingCode(pairing.code, request: badRuntime, principal: "tailnet-node:peer-1")
            XCTFail("expected invalid runtime refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .badRequest("runtime must be a ws:// or wss:// URL"))
        }

        let missingAuth = AttachManager.Request(runtime: "wss://sb.example.ts.net/tools/attach",
                                                session: "b5-agy", profile: .owner, ttl: 3600,
                                                secret: nil, adminCredential: nil)
        do {
            _ = try await mgr.redeemOwnerPairingCode(pairing.code, request: missingAuth, principal: "tailnet-node:peer-1")
            XCTFail("expected missing secret/credential refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .badRequest("provide exactly one of secret or admin_credential"))
        }

        let valid = AttachManager.Request(runtime: "wss://sb.example.ts.net/tools/attach",
                                          session: "b5-agy", profile: .owner, ttl: 3600,
                                          secret: "sec-1", adminCredential: nil, legacySlot: true)
        let grant = try await mgr.redeemOwnerPairingCode(pairing.code, request: valid, principal: "tailnet-node:peer-1")
        XCTAssertEqual(grant.profile, .owner)
        await mgr.revoke(grant.id)

        do {
            _ = try await mgr.redeemOwnerPairingCode(pairing.code, request: valid, principal: "tailnet-node:peer-1")
            XCTFail("expected replay refusal after grant creation")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .pairingCodeInvalid)
        }
    }

    func testEndpointSessionMismatchAllowsRetryWithMatchingSession() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(server: testServer(), ownerGate: gate,
                                tailnetHostVerifier: { host in host == "sb.example.ts.net" })
        let pairing = try await mgr.createOwnerPairingCode(ttl: 3600, sessionHint: "b5-agy")
        let endpoint = MCPHTTPEndpoint(path: "/mcp", server: testServer(),
                                       auth: AuthPolicy(bearerToken: "secret-token"),
                                       attach: mgr)

        func makeAttachRequest(session: String) throws -> HTTPRequest {
            let payload: [String: Any] = [
                "pairing_code": pairing.code,
                "runtime": "wss://sb.example.ts.net/tools/attach",
                "session": session,
                "ttl_secs": 3600,
                "secret": "sec-2",
                "legacy_slot": true
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            return HTTPRequest(method: "POST", path: "/attach",
                               headers: ["content-type": "application/json"], body: body)
        }

        let mismatchResp = await endpoint.handle(try makeAttachRequest(session: "e2e-338"),
                                                 remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "b5-agy", user: nil, tags: []))
        XCTAssertEqual(mismatchResp.status, 400)

        let matchResp = await endpoint.handle(try makeAttachRequest(session: "b5-agy"),
                                              remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "b5-agy", user: nil, tags: []))
        XCTAssertEqual(matchResp.status, 202)
        let matchJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: matchResp.body) as? [String: Any])
        let id = try XCTUnwrap(matchJSON["id"] as? String)
        XCTAssertEqual(matchJSON["profile"] as? String, "owner")
        XCTAssertEqual(matchJSON["session"] as? String, "b5-agy")
        let stored = await mgr.get(id)
        XCTAssertNotNil(stored)
        await mgr.revoke(id)

        let replayResp = await endpoint.handle(try makeAttachRequest(session: "b5-agy"),
                                               remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "b5-agy", user: nil, tags: []))
        XCTAssertEqual(replayResp.status, 403)
    }

    func testConcurrentRedemptionOfSamePairingCodeIsRejected() async throws {
        let verifierGate = VerifierGate()
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(server: testServer(), ownerGate: gate,
                                tailnetHostVerifier: { host in await verifierGate.verify(host) })
        let pairing = try await mgr.createOwnerPairingCode(ttl: 3600)
        let req = AttachManager.Request(runtime: "wss://sb.example.ts.net/tools/attach",
                                        session: "b5-agy", profile: .owner, ttl: 3600,
                                        secret: "sec-1", adminCredential: nil, legacySlot: true)

        let firstTask = Task {
            try await mgr.redeemOwnerPairingCode(pairing.code, request: req, principal: "tailnet-node:peer-1")
        }
        await verifierGate.waitUntilStarted()

        do {
            _ = try await mgr.redeemOwnerPairingCode(pairing.code, request: req, principal: "tailnet-node:peer-2")
            XCTFail("expected concurrent redemption refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .pairingCodeInvalid)
        }

        await verifierGate.release(returning: true)
        let grant = try await firstTask.value
        XCTAssertEqual(grant.profile, .owner)
        XCTAssertEqual(grant.session, "b5-agy")
        let stored = await mgr.get(grant.id)
        XCTAssertNotNil(stored)
        await mgr.revoke(grant.id)

        do {
            _ = try await mgr.redeemOwnerPairingCode(pairing.code, request: req, principal: "tailnet-node:peer-1")
            XCTFail("expected replay refusal after grant creation")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .pairingCodeInvalid)
        }
    }

    func testAsyncAdmitFailureClearsInFlightPairingCodeAndAllowsRetry() async throws {
        let verifier = ToggleVerifier(allow: false)
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(server: testServer(), ownerGate: gate,
                                tailnetHostVerifier: { host in await verifier.verify(host) })
        let pairing = try await mgr.createOwnerPairingCode(ttl: 3600)
        let req = AttachManager.Request(runtime: "wss://sb.example.ts.net/tools/attach",
                                        session: "b5-agy", profile: .owner, ttl: 3600,
                                        secret: "sec-1", adminCredential: nil, legacySlot: true)

        do {
            _ = try await mgr.redeemOwnerPairingCode(pairing.code, request: req, principal: "tailnet-node:peer-1")
            XCTFail("expected unverified tailnet host refusal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .badRequest(OwnerRuntimePolicy.refusalMessage))
        }

        await verifier.setAllow(true)
        let grant = try await mgr.redeemOwnerPairingCode(pairing.code, request: req, principal: "tailnet-node:peer-1")
        XCTAssertEqual(grant.profile, .owner)
        XCTAssertEqual(grant.session, "b5-agy")
        let stored = await mgr.get(grant.id)
        XCTAssertNotNil(stored)
        await mgr.revoke(grant.id)
    }

    func testAdminCredentialPathValidatesOwnerRuntimeOnce() async throws {
        let gate = FakeOwnerGate(.allowed)
        let verifier = CountingVerifier(allow: true)
        let mgr = AttachManager(
            server: testServer(),
            ownerGate: gate,
            mint: { _, _, _, ttl in ("minted-sec", min(ttl, 3600)) },
            tailnetHostVerifier: { host in await verifier.verify(host) }
        )
        let req = AttachManager.Request(
            runtime: "wss://sb.example.ts.net/tools/attach",
            session: "b5-agy",
            profile: .owner,
            ttl: 3600,
            secret: nil,
            adminCredential: "adm-tok",
            legacySlot: true
        )
        let grant = try await mgr.createOwner(req, principal: "local")
        let callCount = await verifier.callCount()
        XCTAssertEqual(callCount, 1)
        await mgr.revoke(grant.id)
    }

    func testControlledClockSweepsExpiredGrantAndEndpointClampsTTL() async throws {
        let start = Date()
        let clock = MutableClock(now: start)
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(
            server: testServer(),
            ownerGate: gate,
            tailnetHostVerifier: { host in host == "sb.example.ts.net" },
            clock: { clock.now() }
        )
        let pairing = try await mgr.createOwnerPairingCode(ttl: 300, sessionHint: "mac")
        let endpoint = MCPHTTPEndpoint(
            path: "/mcp",
            server: testServer(),
            auth: AuthPolicy(bearerToken: "secret-token"),
            attach: mgr
        )
        let payload: [String: Any] = [
            "pairing_code": pairing.code,
            "runtime": "wss://sb.example.ts.net/tools/attach",
            "session": "mac",
            "ttl_secs": 3600,
            "secret": "sec-1",
            "legacy_slot": true
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let httpReq = HTTPRequest(
            method: "POST",
            path: "/attach",
            headers: ["content-type": "application/json"],
            body: body
        )
        let resp = await endpoint.handle(httpReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "b5-agy", user: nil, tags: []))
        XCTAssertEqual(resp.status, 202)
        let live = await mgr.liveGrants()
        XCTAssertEqual(live.count, 1)
        XCTAssertEqual(live.first?.expiresAt, start.addingTimeInterval(300))

        clock.advance(by: 301)
        await mgr.sweep()
        let afterSweep = await mgr.liveGrants()
        XCTAssertTrue(afterSweep.isEmpty)
    }

    func testEndpointPairingRedemptionIgnoresLoginAllowlist() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(
            server: testServer(),
            ownerGate: gate,
            tailnetHostVerifier: { host in host == "sb.example.ts.net" }
        )
        let pairing = try await mgr.createOwnerPairingCode(ttl: 3600, sessionHint: "mac")
        let endpoint = MCPHTTPEndpoint(
            path: "/mcp",
            server: testServer(),
            auth: AuthPolicy(allowedLogins: ["alice@example.com"], bearerToken: "secret-token"),
            attach: mgr
        )
        let payload: [String: Any] = [
            "pairing_code": pairing.code,
            "runtime": "wss://sb.example.ts.net/tools/attach",
            "session": "mac",
            "ttl_secs": 3600,
            "secret": "sec-2",
            "legacy_slot": true
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)

        // Verified direct peer succeeds even when allowedLogins is set and no tailscale-user-login header is present.
        let ok = await endpoint.handle(
            HTTPRequest(method: "POST", path: "/attach", headers: ["content-type": "application/json"], body: body),
            remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "b5-agy", user: nil, tags: [])
        )
        XCTAssertEqual(ok.status, 202)
        if let id = (try? JSONSerialization.jsonObject(with: ok.body) as? [String: Any])?["id"] as? String {
            await mgr.revoke(id)
        }
    }

    func testControlledClockPersistIncludesHistoricalAnchorAndDropsExpired() async throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = MutableClock(now: start)
        let store = MemoryGrantStore()
        let mgr = AttachManager(
            server: testServer(),
            ownerGate: FakeOwnerGate(.allowed),
            store: store,
            clock: { clock.now() }
        )
        let endpoint = MCPHTTPEndpoint(
            path: "/mcp",
            server: testServer(),
            auth: AuthPolicy(bearerToken: "secret-token"),
            attach: mgr
        )
        let mintResp = await endpoint.handle(
            HTTPRequest(
                method: "POST",
                path: "/auth/token",
                headers: ["authorization": "Bearer secret-token"],
                body: Data()
            ),
            remoteIsLoopback: true
        )
        XCTAssertEqual(mintResp.status, 200)
        let mintObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: mintResp.body) as? [String: Any])
        let sessionToken = try XCTUnwrap(mintObj["token"] as? String)
        func attachObserve(session: String, ttl: Int) async throws -> String {
            let body = try JSONSerialization.data(withJSONObject: [
                "runtime": "wss://127.0.0.1:9/tools/attach",
                "session": session,
                "profile": "observe",
                "ttl_secs": ttl,
                "secret": "sec-\(session)",
                "legacy_slot": true,
            ])
            let resp = await endpoint.handle(
                HTTPRequest(
                    method: "POST",
                    path: "/attach",
                    headers: ["content-type": "application/json", "authorization": "Bearer \(sessionToken)"],
                    body: body
                ),
                remoteIsLoopback: true
            )
            XCTAssertEqual(resp.status, 202)
            let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: resp.body) as? [String: Any])
            return try XCTUnwrap(obj["id"] as? String)
        }

        // At historical anchor (2023), persist() must retain the grant relative to clock(), not wall-clock Date().
        let id1 = try await attachObserve(session: "s1", ttl: 60)
        XCTAssertEqual(store.latest().map(\.session), ["s1"])

        // Advance past id1's deadline and trigger persist() via a second grant: id1 is excluded, id2 is persisted.
        clock.advance(by: 61)
        let id2 = try await attachObserve(session: "s2", ttl: 60)
        XCTAssertEqual(store.latest().map(\.session), ["s2"])

        await mgr.revoke(id1)
        await mgr.revoke(id2)
    }

    // ER-SEC-1 (#335): optional redeemer binding rejects a different WhoIs peer with 403
    // before grant creation, OwnerTable insertion, or event emission, and preserves the code
    // for the bound peer's positive control (202).
    func testERSEC1OptionalRedeemerBindingMatrix() async throws {
        let notifier = RecordingGrantNotifier()
        let mgr = AttachManager(
            server: MCPServer(name: "t", version: "0", tools: []),
            ownerGate: FakeOwnerGate(.allowed),
            notifier: notifier,
            mint: { _, _, _, ttl in ("secret-er-sec-1", ttl) },
            tailnetHostVerifier: { host in host == "approved.ts.net" }
        )
        let endpoint = MCPHTTPEndpoint(
            server: MCPServer(name: "t", version: "0", tools: []),
            auth: AuthPolicy(bearerToken: "tok"),
            attach: mgr
        )

        let pairing = try await mgr.createOwnerPairingCode(
            ttl: 3600,
            sessionHint: "b5-agy",
            expectedPrincipal: "tailnet-node:peer-b5"
        )

        // Negative control: different WhoIs peer with correct code + hint and non-approved runtime -> 403,
        // no OwnerTable insertion, no grant event, code remains unconsumed.
        let evilBody = try JSONSerialization.data(withJSONObject: [
            "pairing_code": pairing.code,
            "runtime": "wss://unapproved.example/ws",
            "session": "b5-agy",
            "secret": "evil-secret",
            "legacy_slot": true,
            "ttl_secs": 3600,
        ])
        let evilReq = HTTPRequest(
            method: "POST",
            path: "/attach",
            headers: [
                "content-type": "application/json",
                "tailscale-user-login": "tailnet-node:peer-evil",
            ],
            body: evilBody
        )
        let evilResp = await endpoint.handle(evilReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "peer-evil", user: nil, tags: []))
        XCTAssertEqual(evilResp.status, 403)
        let evilGrants = await mgr.list()
        XCTAssertTrue(evilGrants.isEmpty)
        XCTAssertTrue(notifier.recorded.isEmpty)

        // Positive control: correctly bound peer + approved runtime -> 202, OwnerTable row & grant event created.
        let goodBody = try JSONSerialization.data(withJSONObject: [
            "pairing_code": pairing.code,
            "runtime": "wss://approved.ts.net/ws",
            "session": "b5-agy",
            "secret": "good-secret",
            "legacy_slot": true,
            "ttl_secs": 3600,
        ])
        let goodReq = HTTPRequest(
            method: "POST",
            path: "/attach",
            headers: [
                "content-type": "application/json",
                "tailscale-user-login": "tailnet-node:peer-b5",
            ],
            body: goodBody
        )
        let goodResp = await endpoint.handle(goodReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "peer-b5", user: nil, tags: []))
        XCTAssertEqual(goodResp.status, 202)
        let goodGrants = await mgr.list()
        XCTAssertEqual(goodGrants.count, 1)
        XCTAssertEqual(notifier.recorded.count, 1)
        if let row = goodGrants.first {
            await mgr.revoke(row.id)
        }
    }

    func testEmptyOrWhitespaceExpectedPrincipalIsRejected() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(server: testServer(), ownerGate: gate)
        for bad in ["", "   ", "\n\t "] {
            do {
                _ = try await mgr.createOwnerPairingCode(ttl: 3600, expectedPrincipal: bad)
                XCTFail("expected badRequest for empty/whitespace expectedPrincipal")
            } catch let f as AttachManager.Failure {
                XCTAssertEqual(f, .badRequest("expected_principal must not be empty"))
            }
        }
    }

    func testUIAndCLIInputWiringBearerDefaultWhitespaceRejectionAndBoundRedemption() async throws {
        let gate = FakeOwnerGate(.allowed)
        let verifier = ToggleVerifier(allow: true)
        let mgr = AttachManager(
            server: testServer(),
            ownerGate: gate,
            mint: { _, _, _, ttl in ("secret-431", ttl) },
            tailnetHostVerifier: { host in await verifier.verify(host) }
        )
        let endpoint = MCPHTTPEndpoint(
            server: testServer(),
            auth: AuthPolicy(bearerToken: "tok"),
            attach: mgr
        )

        // 1) Empty UI field -> bearer default (expectedPrincipal == nil).
        let uiBearer = OwnerPairingCodeInput(rawSession: "", rawExpectedPrincipal: "", duration: 3600)
        XCTAssertNil(uiBearer.expectedPrincipal)
        let bearerCode = try await mgr.createOwnerPairingCode(
            ttl: uiBearer.duration,
            sessionHint: uiBearer.sessionHint,
            expectedPrincipal: uiBearer.expectedPrincipal
        )
        XCTAssertNil(bearerCode.expectedPrincipal)
        let bearerBody = try JSONSerialization.data(withJSONObject: [
            "pairing_code": bearerCode.code,
            "runtime": "wss://sb.tail1234.ts.net/ws",
            "session": "any-sess",
            "secret": "sec-bearer",
            "legacy_slot": true,
            "ttl_secs": 3600,
        ])
        let bearerReq = HTTPRequest(method: "POST", path: "/attach", headers: ["content-type": "application/json"], body: bearerBody)
        let bearerRedeem = await endpoint.handle(bearerReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "anyone@example.com", user: nil, tags: []))
        XCTAssertEqual(bearerRedeem.status, 202)
        if let id = (try? JSONSerialization.jsonObject(with: bearerRedeem.body) as? [String: Any])?["id"] as? String {
            await mgr.revoke(id)
        }

        // 2) Whitespace-only UI input must NOT silently downgrade to bearer.
        let uiWhitespace = OwnerPairingCodeInput(rawSession: "", rawExpectedPrincipal: "   \t ", duration: 3600)
        XCTAssertNotNil(uiWhitespace.expectedPrincipal)
        do {
            _ = try await mgr.createOwnerPairingCode(
                ttl: uiWhitespace.duration,
                sessionHint: uiWhitespace.sessionHint,
                expectedPrincipal: uiWhitespace.expectedPrincipal
            )
            XCTFail("expected badRequest for whitespace-only UI expectedPrincipal")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .badRequest("expected_principal must not be empty"))
        }

        // 3) Bound issuance through UI wiring (including surrounding whitespace) normalizes,
        // refuses mismatched principal, and redeems for the bound principal.
        let uiBound = OwnerPairingCodeInput(rawSession: " s1 ", rawExpectedPrincipal: " tailnet-node:alice ", duration: 3600)
        XCTAssertEqual(uiBound.sessionHint, "s1")
        let boundCode = try await mgr.createOwnerPairingCode(
            ttl: uiBound.duration,
            sessionHint: uiBound.sessionHint,
            expectedPrincipal: uiBound.expectedPrincipal
        )
        XCTAssertEqual(boundCode.expectedPrincipal, "tailnet-node:alice")

        let boundBody = try JSONSerialization.data(withJSONObject: [
            "pairing_code": boundCode.code,
            "runtime": "wss://sb.tail1234.ts.net/ws",
            "session": "s1",
            "secret": "sec-bound",
            "legacy_slot": true,
            "ttl_secs": 3600,
        ])
        let boundReq = HTTPRequest(method: "POST", path: "/attach", headers: ["content-type": "application/json"], body: boundBody)
        let mismatch = await endpoint.handle(boundReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "bob", user: nil, tags: []))
        XCTAssertEqual(mismatch.status, 403)

        let matched = await endpoint.handle(boundReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "alice", user: nil, tags: []))
        XCTAssertEqual(matched.status, 202)
        if let id = (try? JSONSerialization.jsonObject(with: matched.body) as? [String: Any])?["id"] as? String {
            await mgr.revoke(id)
        }
    }
}

private final class MemoryGrantStore: GrantStore, @unchecked Sendable {
    private let lock = NSLock()
    private var grants: [PersistedGrant] = []

    func load() -> [PersistedGrant] {
        lock.withLock { grants }
    }

    func save(_ grants: [PersistedGrant]) {
        lock.withLock { self.grants = grants }
    }

    func latest() -> [PersistedGrant] {
        load()
    }
}

private actor CountingVerifier {
    private let allow: Bool
    private var count: Int = 0

    init(allow: Bool) {
        self.allow = allow
    }

    func verify(_ host: String) -> Bool {
        count += 1
        return allow
    }

    func callCount() -> Int {
        count
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(now: Date) {
        self.current = now
    }

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private actor VerifierGate {
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false
    private var releaseContinuation: CheckedContinuation<Bool, Never>?
    private var pendingResult: Bool?

    func verify(_ host: String) async -> Bool {
        hasStarted = true
        startedContinuation?.resume()
        startedContinuation = nil
        if let result = pendingResult {
            pendingResult = nil
            return result
        }
        return await withCheckedContinuation { cont in
            releaseContinuation = cont
        }
    }

    func waitUntilStarted() async {
        if hasStarted { return }
        await withCheckedContinuation { cont in
            startedContinuation = cont
        }
    }

    func release(returning result: Bool) {
        if let cont = releaseContinuation {
            releaseContinuation = nil
            cont.resume(returning: result)
        } else {
            pendingResult = result
        }
    }
}

private actor ToggleVerifier {
    private var allow: Bool

    init(allow: Bool) {
        self.allow = allow
    }

    func setAllow(_ allow: Bool) {
        self.allow = allow
    }

    func verify(_ host: String) -> Bool {
        allow
    }
}
