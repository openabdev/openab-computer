import Foundation
import XCTest
@testable import InstanceMCPCore

private struct DummyObserveTool: Tool {
    let name = "sys_info"
    let description = "sys_info"
    let inputSchema: JSONValue = .object(["type": "object"])
    func call(arguments: JSONValue) async throws -> ToolResult { .text("ok") }
}

private struct DummyActTool: Tool {
    let name = "exec_cancel"
    let description = "ui_action"
    let inputSchema: JSONValue = .object(["type": "object"])
    func call(arguments: JSONValue) async throws -> ToolResult { .text("acted") }
}

private struct DummyShellTool: Tool {
    let name = "exec"
    let description = "exec"
    let inputSchema: JSONValue = .object(["type": "object"])
    func call(arguments: JSONValue) async throws -> ToolResult { .text("ran") }
}

final class ShortLivedCredentialsTests: XCTestCase {
    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: Date
        init(_ initial: Date = Date(timeIntervalSince1970: 1_700_000_000)) { self.now = initial }
        func current() -> Date { lock.lock(); defer { lock.unlock() }; return now }
        func advance(by seconds: TimeInterval) { lock.lock(); now = now.addingTimeInterval(seconds); lock.unlock() }
    }

    private func makeServer() -> MCPServer {
        MCPServer(name: "test", version: "1", tools: [DummyObserveTool(), DummyActTool(), DummyShellTool()])
    }

    func testBootstrapRejectedOnDataPlaneAndAcceptedAtAuthTokenMinter() async throws {
        let ep = MCPHTTPEndpoint(
            server: makeServer(),
            auth: AuthPolicy(allowedLogins: ["alice@example.com"], bearerToken: "boot-secret")
        )

        // 1. Raw bootstrap token is rejected on /mcp (401).
        let mcpBootstrap = HTTPRequest(
            method: "POST", path: "/mcp", query: nil,
            headers: ["authorization": "Bearer boot-secret",
                      "tailscale-user-login": "alice@example.com",
                      "content-type": "application/json"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        )
        let r1 = await ep.handle(mcpBootstrap, remoteIsLoopback: true)
        XCTAssertEqual(r1.status, 401)

        // 2. Wrong WhoIs login cannot mint (403 on direct, 401 on loopback).
        let badWhoisMint = HTTPRequest(
            method: "POST", path: "/auth/token", query: nil,
            headers: ["authorization": "Bearer boot-secret", "tailscale-user-login": "mallory@example.com"],
            body: Data()
        )
        let rBad = await ep.handle(badWhoisMint, remoteIsLoopback: false, direct: true, peerNode: "mallory-box")
        XCTAssertEqual(rBad.status, 403)

        // 3. Valid bootstrap + WhoIs mints a short-lived session token.
        let mintReq = HTTPRequest(
            method: "POST", path: "/auth/token", query: nil,
            headers: ["authorization": "Bearer boot-secret", "tailscale-user-login": "alice@example.com"],
            body: Data("{\"ttl_secs\":600}".utf8)
        )
        let rMint = await ep.handle(mintReq, remoteIsLoopback: false, direct: true, peerNode: "alice-box")
        XCTAssertEqual(rMint.status, 200)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: rMint.body) as? [String: Any])
        let sessionToken = try XCTUnwrap(obj["token"] as? String)
        XCTAssertEqual(sessionToken.count, 64)
        XCTAssertEqual(obj["expires_in_secs"] as? Int, 600)
        XCTAssertEqual(obj["token_type"] as? String, "Bearer")

        // 4. Minted session token cannot re-mint another session token at /auth/token (401).
        let remint = HTTPRequest(
            method: "POST", path: "/auth/token", query: nil,
            headers: ["authorization": "Bearer \(sessionToken)", "tailscale-user-login": "alice@example.com"],
            body: Data()
        )
        let rRemint = await ep.handle(remint, remoteIsLoopback: false, direct: true, peerNode: "alice-box")
        XCTAssertEqual(rRemint.status, 401)

        // 5. Minted session token succeeds on /mcp.
        let mcpSession = HTTPRequest(
            method: "POST", path: "/mcp", query: nil,
            headers: ["authorization": "Bearer \(sessionToken)",
                      "tailscale-user-login": "alice@example.com",
                      "content-type": "application/json"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        )
        let rOk = await ep.handle(mcpSession, remoteIsLoopback: false, direct: true, peerNode: "alice-box")
        XCTAssertEqual(rOk.status, 200)

        // 6. DELETE /auth/token revokes the session token immediately.
        let revokeReq = HTTPRequest(
            method: "DELETE", path: "/auth/token", query: nil,
            headers: ["authorization": "Bearer \(sessionToken)"],
            body: Data()
        )
        let rRevoke = await ep.handle(revokeReq, remoteIsLoopback: true)
        XCTAssertEqual(rRevoke.status, 204)
        let rAfterRevoke = await ep.handle(mcpSession, remoteIsLoopback: false, direct: true, peerNode: "alice-box")
        XCTAssertEqual(rAfterRevoke.status, 401)
    }

    func testSessionTokenExpiresAndGenerationBumpRevokesActiveTokens() async throws {
        let clock = MutableClock()
        let store = SessionTokenStore(defaultSessionTTL: 60, maxSessionTTL: 300, clock: { clock.current() })
        let ep = MCPHTTPEndpoint(
            server: makeServer(),
            auth: AuthPolicy(bearerToken: "boot"),
            sessionStore: store
        )

        let mintReq = HTTPRequest(method: "POST", path: "/auth/token", query: nil,
                                  headers: ["authorization": "Bearer boot"], body: Data())
        let m1 = await ep.handle(mintReq, remoteIsLoopback: true)
        XCTAssertEqual(m1.status, 200)
        let tok1 = try XCTUnwrap((try JSONSerialization.jsonObject(with: m1.body) as? [String: Any])?["token"] as? String)

        let mcpReq: (String) -> HTTPRequest = { tok in
            HTTPRequest(method: "POST", path: "/mcp", query: nil,
                        headers: ["authorization": "Bearer \(tok)", "content-type": "application/json"],
                        body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8))
        }
        let ok1 = await ep.handle(mcpReq(tok1), remoteIsLoopback: true)
        XCTAssertEqual(ok1.status, 200)

        // Advance past 60s TTL -> expired (401).
        clock.advance(by: 61)
        let expiredResp = await ep.handle(mcpReq(tok1), remoteIsLoopback: true)
        XCTAssertEqual(expiredResp.status, 401)

        // Mint fresh token, then bump generation -> revoked (401).
        let m2 = await ep.handle(mintReq, remoteIsLoopback: true)
        let tok2 = try XCTUnwrap((try JSONSerialization.jsonObject(with: m2.body) as? [String: Any])?["token"] as? String)
        let ok2 = await ep.handle(mcpReq(tok2), remoteIsLoopback: true)
        XCTAssertEqual(ok2.status, 200)

        store.bumpGeneration()
        let revokedResp = await ep.handle(mcpReq(tok2), remoteIsLoopback: true)
        XCTAssertEqual(revokedResp.status, 401)
    }

    func testAttachMintsScopedCapabilityTokenAndNeverExposesItOnListOrGet() async throws {
        let mgr = AttachManager(
            server: makeServer(),
            mint: { _, _, _, _ in (secret: "rt-secret", expiresIn: 300) },
            tailnetHostVerifier: { _ in true }
        )
        let ep = MCPHTTPEndpoint(
            server: makeServer(),
            auth: AuthPolicy(bearerToken: "boot"),
            attach: mgr
        )

        // Mint session token first.
        let mint = await ep.handle(
            HTTPRequest(method: "POST", path: "/auth/token", query: nil,
                        headers: ["authorization": "Bearer boot"], body: Data()),
            remoteIsLoopback: true
        )
        let session = try XCTUnwrap((try JSONSerialization.jsonObject(with: mint.body) as? [String: Any])?["token"] as? String)

        // Owner capability_scope over /attach without pairing code is refused (403).
        let ownerAttemptBody = try JSONSerialization.data(withJSONObject: [
            "runtime": "wss://sb.example.ts.net/tools/attach",
            "session": "s1",
            "profile": "observe",
            "capability_scope": "owner",
            "secret": "sec-1",
            "legacy_slot": true,
        ])
        let ownerAttempt = await ep.handle(
            HTTPRequest(method: "POST", path: "/attach", query: nil,
                        headers: ["authorization": "Bearer \(session)", "content-type": "application/json"],
                        body: ownerAttemptBody),
            remoteIsLoopback: true
        )
        XCTAssertEqual(ownerAttempt.status, 403)

        // Create control-scoped attach grant.
        let createBody = try JSONSerialization.data(withJSONObject: [
            "runtime": "wss://sb.example.ts.net/tools/attach",
            "session": "s1",
            "profile": "observe",
            "capability_scope": "control",
            "secret": "sec-2",
            "legacy_slot": true,
        ])
        let created = await ep.handle(
            HTTPRequest(method: "POST", path: "/attach", query: nil,
                        headers: ["authorization": "Bearer \(session)", "content-type": "application/json"],
                        body: createBody),
            remoteIsLoopback: true
        )
        XCTAssertEqual(created.status, 202)
        let createdObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: created.body) as? [String: Any])
        let grantId = try XCTUnwrap(createdObj["id"] as? String)
        let capToken = try XCTUnwrap(createdObj["capability_token"] as? String)
        XCTAssertEqual(createdObj["capability_scope"] as? String, "control")

        // GET /attach and GET /attach/{id} must NOT expose capability_token.
        let getSingle = await ep.handle(
            HTTPRequest(method: "GET", path: "/attach/\(grantId)", query: nil,
                        headers: ["authorization": "Bearer \(capToken)"], body: Data()),
            remoteIsLoopback: true
        )
        XCTAssertEqual(getSingle.status, 200)
        let getObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: getSingle.body) as? [String: Any])
        XCTAssertNil(getObj["capability_token"])
        XCTAssertEqual(getObj["capability_scope"] as? String, "control")

        // Capability token cannot list all grants or create new grants (403).
        let listAttempt = await ep.handle(
            HTTPRequest(method: "GET", path: "/attach", query: nil,
                        headers: ["authorization": "Bearer \(capToken)"], body: Data()),
            remoteIsLoopback: true
        )
        XCTAssertEqual(listAttempt.status, 403)

        // Control capability token on /mcp sees sys_info + ui_action, but NOT exec (shell).
        let listTools = await ep.handle(
            HTTPRequest(method: "POST", path: "/mcp", query: nil,
                        headers: ["authorization": "Bearer \(capToken)", "content-type": "application/json"],
                        body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}".utf8)),
            remoteIsLoopback: true
        )
        XCTAssertEqual(listTools.status, 200)
        let listJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: listTools.body) as? [String: Any])
        let resultObj = try XCTUnwrap(listJSON["result"] as? [String: Any])
        let tools = try XCTUnwrap(resultObj["tools"] as? [[String: Any]])
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertTrue(names.contains("sys_info"))
        XCTAssertTrue(names.contains("exec_cancel"))
        XCTAssertFalse(names.contains("exec"))

        // Revoking the grant via DELETE /attach/{id} revokes the capability token too.
        let delResp = await ep.handle(
            HTTPRequest(method: "DELETE", path: "/attach/\(grantId)", query: nil,
                        headers: ["authorization": "Bearer \(capToken)"], body: Data()),
            remoteIsLoopback: true
        )
        XCTAssertEqual(delResp.status, 204)

        let afterRevoke = await ep.handle(
            HTTPRequest(method: "GET", path: "/attach/\(grantId)", query: nil,
                        headers: ["authorization": "Bearer \(capToken)"], body: Data()),
            remoteIsLoopback: true
        )
        XCTAssertEqual(afterRevoke.status, 401)
    }

    func testSessionTokenIsBoundToMintingPrincipal() async throws {
        let ep = MCPHTTPEndpoint(
            server: makeServer(),
            auth: AuthPolicy(allowedLogins: ["alice@example.com", "bob@example.com"], bearerToken: "boot-secret")
        )

        // Mint as alice@example.com.
        let mintReq = HTTPRequest(
            method: "POST", path: "/auth/token", query: nil,
            headers: ["authorization": "Bearer boot-secret", "tailscale-user-login": "alice@example.com"],
            body: Data()
        )
        let rMint = await ep.handle(mintReq, remoteIsLoopback: false, direct: true, peerNode: "alice-box")
        XCTAssertEqual(rMint.status, 200)
        let aliceTok = try XCTUnwrap((try JSONSerialization.jsonObject(with: rMint.body) as? [String: Any])?["token"] as? String)

        // Call /mcp as bob@example.com using Alice's token -> rejected (403 on direct, 401 on loopback).
        let bobDirect = HTTPRequest(
            method: "POST", path: "/mcp", query: nil,
            headers: ["authorization": "Bearer \(aliceTok)",
                      "tailscale-user-login": "bob@example.com",
                      "content-type": "application/json"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        )
        let rBobDirect = await ep.handle(bobDirect, remoteIsLoopback: false, direct: true, peerNode: "bob-box")
        XCTAssertEqual(rBobDirect.status, 403)
        let rBobLoop = await ep.handle(bobDirect, remoteIsLoopback: true)
        XCTAssertEqual(rBobLoop.status, 401)

        // Call /mcp as alice@example.com -> succeeds (200).
        let aliceDirect = HTTPRequest(
            method: "POST", path: "/mcp", query: nil,
            headers: ["authorization": "Bearer \(aliceTok)",
                      "tailscale-user-login": "alice@example.com",
                      "content-type": "application/json"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        )
        let rAlice = await ep.handle(aliceDirect, remoteIsLoopback: false, direct: true, peerNode: "alice-box")
        XCTAssertEqual(rAlice.status, 200)

        // No-allowlist header path must not rebind a token to another principal.
        let epNoAllow = MCPHTTPEndpoint(
            server: makeServer(),
            auth: AuthPolicy(bearerToken: "boot-secret")
        )
        let rMint2 = await epNoAllow.handle(mintReq, remoteIsLoopback: true)
        XCTAssertEqual(rMint2.status, 200)
        let tok2 = try XCTUnwrap((try JSONSerialization.jsonObject(with: rMint2.body) as? [String: Any])?["token"] as? String)
        let rebindReq = HTTPRequest(
            method: "POST", path: "/mcp", query: nil,
            headers: ["authorization": "Bearer \(tok2)",
                      "tailscale-user-login": "bob@example.com",
                      "content-type": "application/json"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        )
        let rRebind = await epNoAllow.handle(rebindReq, remoteIsLoopback: true)
        XCTAssertEqual(rRebind.status, 401)
    }

    func testMintSessionRejectsOutOfRangeTTLFailFastAndMintCapabilityRejectsExpired() throws {
        let clock = MutableClock()
        let store = SessionTokenStore(defaultSessionTTL: 60, maxSessionTTL: 300, clock: { clock.current() })

        // F3: fail-fast on out-of-range TTL (matches Rust SessionTokenStore::mint_session).
        XCTAssertThrowsError(try store.mintSession(principal: "alice@example.com", ttl: 0)) { err in
            XCTAssertEqual(err as? SessionTokenStore.MintError, .invalidTTL(max: 300))
        }
        XCTAssertThrowsError(try store.mintSession(principal: "alice@example.com", ttl: -5)) { err in
            XCTAssertEqual(err as? SessionTokenStore.MintError, .invalidTTL(max: 300))
        }
        XCTAssertThrowsError(try store.mintSession(principal: "alice@example.com", ttl: 301)) { err in
            XCTAssertEqual(err as? SessionTokenStore.MintError, .invalidTTL(max: 300))
        }
        let okMax = try store.mintSession(principal: "alice@example.com", ttl: 300)
        XCTAssertEqual(okMax.expiresInSecs, 300)
        let okDefault = try store.mintSession(principal: "alice@example.com", ttl: nil)
        XCTAssertEqual(okDefault.expiresInSecs, 60)

        // F5: mintAttachCapability rejects expiresAt <= now.
        let now = clock.current()
        XCTAssertThrowsError(try store.mintAttachCapability(
            grantId: "g1", scope: .observe, principal: "alice@example.com", expiresAt: now.addingTimeInterval(-1)
        )) { err in
            XCTAssertEqual(err as? SessionTokenStore.MintError, .expiredCapability)
        }
        XCTAssertThrowsError(try store.mintAttachCapability(
            grantId: "g1", scope: .observe, principal: "alice@example.com", expiresAt: now
        )) { err in
            XCTAssertEqual(err as? SessionTokenStore.MintError, .expiredCapability)
        }
        let validCap = try store.mintAttachCapability(
            grantId: "g1", scope: .observe, principal: "alice@example.com", expiresAt: now.addingTimeInterval(60)
        )
        XCTAssertNotNil(store.verify(validCap.token))
    }
}
