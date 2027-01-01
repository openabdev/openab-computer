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
        let rBad = await ep.handle(badWhoisMint, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "mallory-box", user: "mallory@example.com", tags: []))
        XCTAssertEqual(rBad.status, 403)

        // 3. Valid bootstrap + WhoIs mints a short-lived session token.
        let mintReq = HTTPRequest(
            method: "POST", path: "/auth/token", query: nil,
            headers: ["authorization": "Bearer boot-secret", "tailscale-user-login": "alice@example.com"],
            body: Data("{\"ttl_secs\":600}".utf8)
        )
        let rMint = await ep.handle(mintReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "alice-box", user: "alice@example.com", tags: []))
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
        let rRemint = await ep.handle(remint, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "alice-box", user: "alice@example.com", tags: []))
        XCTAssertEqual(rRemint.status, 401)

        // 5. Minted session token succeeds on /mcp.
        let mcpSession = HTTPRequest(
            method: "POST", path: "/mcp", query: nil,
            headers: ["authorization": "Bearer \(sessionToken)",
                      "tailscale-user-login": "alice@example.com",
                      "content-type": "application/json"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        )
        let rOk = await ep.handle(mcpSession, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "alice-box", user: "alice@example.com", tags: []))
        XCTAssertEqual(rOk.status, 200)

        // 6. DELETE /auth/token revokes the session token immediately.
        let revokeReq = HTTPRequest(
            method: "DELETE", path: "/auth/token", query: nil,
            headers: ["authorization": "Bearer \(sessionToken)"],
            body: Data()
        )
        let rRevoke = await ep.handle(revokeReq, remoteIsLoopback: true)
        XCTAssertEqual(rRevoke.status, 204)
        let rAfterRevoke = await ep.handle(mcpSession, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "alice-box", user: "alice@example.com", tags: []))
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
        let rMint = await ep.handle(mintReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "alice-box", user: "alice@example.com", tags: []))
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
        let rBobDirect = await ep.handle(bobDirect, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "bob-box", user: "bob@example.com", tags: []))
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
        let rAlice = await ep.handle(aliceDirect, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "alice-box", user: "alice@example.com", tags: []))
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

    func testMintSessionRejectsOutOfRangeTTLFailFast() throws {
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
    }

    func testFromEnvironmentSessionMaxTTL() {
        let clamped = SessionTokenStore.fromEnvironment(["MCP_SESSION_MAX_TTL_SECS": "300"])
        XCTAssertEqual(clamped.maxSessionTTL, 300)
        XCTAssertEqual(clamped.defaultSessionTTL, 300)

        for invalid in ["", "   ", "0", "-10", "abc", "60.5"] {
            let fallback = SessionTokenStore.fromEnvironment(["MCP_SESSION_MAX_TTL_SECS": invalid])
            XCTAssertEqual(fallback.maxSessionTTL, 3600, "invalid value \(invalid) should fall back")
            XCTAssertEqual(fallback.defaultSessionTTL, 900)
        }
    }

    func testSessionTokenHTTPConformanceVectors() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let vectorURL = repoRoot.appendingPathComponent("conformance/session_token_http_vectors.json")
        let data = try Data(contentsOf: vectorURL)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])

        let ep = MCPHTTPEndpoint(
            server: makeServer(),
            auth: AuthPolicy(bearerToken: "boot-secret")
        )
        for c in cases {
            let name = try XCTUnwrap(c["name"] as? String)
            let body = try XCTUnwrap(c["body"] as? String)
            let expectedStatus = try XCTUnwrap(c["expected_status"] as? Int)
            let resp = await ep.handle(
                HTTPRequest(
                    method: "POST",
                    path: "/auth/token",
                    query: nil,
                    headers: ["authorization": "Bearer boot-secret"],
                    body: Data(body.utf8)
                ),
                remoteIsLoopback: true
            )
            XCTAssertEqual(resp.status, expectedStatus, "vector \(name)")
            if expectedStatus == 200, let expectedTTL = c["expected_expires_in_secs"] as? Int {
                let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: resp.body) as? [String: Any], "vector \(name)")
                XCTAssertEqual(obj["expires_in_secs"] as? Int, expectedTTL, "vector \(name)")
                XCTAssertNotNil(obj["token"] as? String, "vector \(name)")
            }
        }
    }

    func testDirectPathFailsClosedWhenWhoIsUnavailable() async throws {
        let store = SessionTokenStore()
        let ep = MCPHTTPEndpoint(
            server: makeServer(),
            auth: AuthPolicy(bearerToken: "boot-secret"),
            sessionStore: store
        )

        // 1. Direct mint without WhoIs user or peerNode must fail closed (403 Forbidden).
        let mintReq = HTTPRequest(
            method: "POST", path: "/auth/token", query: nil,
            headers: ["authorization": "Bearer boot-secret"],
            body: Data()
        )
        let rMint = await ep.handle(mintReq, remoteIsLoopback: false, direct: true, peerIdentity: nil)
        XCTAssertEqual(rMint.status, 403, "direct mint must fail closed when WhoIs is unavailable")

        // 2. Even if a generic "token" or "local" principal session token exists (e.g. from loopback),
        // an anonymous direct peer must not be able to spend it on /mcp.
        for genericPrincipal in ["token", "local"] {
            let minted = try store.mintSession(principal: genericPrincipal, ttl: 60)
            let mcpReq = HTTPRequest(
                method: "POST", path: "/mcp", query: nil,
                headers: ["authorization": "Bearer \(minted.token)", "content-type": "application/json"],
                body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
            )
            let rMcp = await ep.handle(mcpReq, remoteIsLoopback: false, direct: true, peerIdentity: nil)
            XCTAssertEqual(rMcp.status, 403, "anonymous direct peer must not spend '\(genericPrincipal)' token")
        }
    }

    func testTaggedNodeMintsCanonicalTailnetNodePrincipal() async throws {
        let ep = MCPHTTPEndpoint(
            server: makeServer(),
            auth: AuthPolicy(bearerToken: "boot-secret")
        )
        let mintReq = HTTPRequest(
            method: "POST", path: "/auth/token", query: nil,
            headers: ["authorization": "Bearer boot-secret"],
            body: Data()
        )
        let rMint = await ep.handle(mintReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "Tag-Node-1", user: nil, tags: []))
        XCTAssertEqual(rMint.status, 200)
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: rMint.body) as? [String: Any])
        XCTAssertEqual(obj["principal"] as? String, "tailnet-node:tag-node-1")
        let tok = try XCTUnwrap(obj["token"] as? String)

        let mcpReq = HTTPRequest(
            method: "POST", path: "/mcp", query: nil,
            headers: ["authorization": "Bearer \(tok)", "content-type": "application/json"],
            body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
        )
        let rSame = await ep.handle(mcpReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "tag-node-1", user: nil, tags: []))
        XCTAssertEqual(rSame.status, 200)
        let rOther = await ep.handle(mcpReq, remoteIsLoopback: false, direct: true, peerIdentity: WhoIsIdentity(node: "tag-node-2", user: nil, tags: []))
        XCTAssertEqual(rOther.status, 403)
    }

    func testCapacityEvictionProtectsOtherPrincipals() throws {
        let store = SessionTokenStore(defaultSessionTTL: 60, maxSessionTTL: 300, maxEntries: 8)
        let bob1 = try store.mintSession(principal: "bob@example.com")
        let bob2 = try store.mintSession(principal: "bob@example.com")
        for _ in 0..<24 {
            _ = try store.mintSession(principal: "alice@example.com")
        }
        XCTAssertEqual(store.activeCount(), 8)
        XCTAssertNotNil(store.verify(bob1.token), "alice's flood must not evict bob's active sessions")
        XCTAssertNotNil(store.verify(bob2.token), "alice's flood must not evict bob's active sessions")
    }

    func testFromEnvironmentLargeMaxTTLClampsSafely() {
        let store = SessionTokenStore.fromEnvironment(["MCP_SESSION_MAX_TTL_SECS": "\(UInt64.max)"])
        XCTAssertEqual(store.maxSessionTTL, TimeInterval(Int.max))
        XCTAssertThrowsError(try store.mintSession(principal: "alice@example.com", ttl: 0)) { err in
            XCTAssertEqual(err as? SessionTokenStore.MintError, .invalidTTL(max: Int.max))
        }
    }
}
