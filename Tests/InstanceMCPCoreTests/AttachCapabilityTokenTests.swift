import Foundation
import XCTest
@testable import InstanceMCPCore

final class AttachCapabilityTokenTests: XCTestCase {
    private static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AttachCapabilityTokenTests.swift
            .deletingLastPathComponent() // InstanceMCPCoreTests
            .deletingLastPathComponent() // Tests
    }

    private func loadVectors() throws -> JSONValue {
        let url = Self.repoRoot().appendingPathComponent("conformance/attach_capability_vectors.json")
        let data = try Data(contentsOf: url)
        return try JSONCoding.decoder.decode(JSONValue.self, from: data)
    }

    private func makeHTTPRequest(
        method: String,
        path: String,
        token: String,
        body: Data = Data(),
        contentType: String? = "application/json"
    ) -> HTTPRequest {
        var headers: [String: String] = [
            "authorization": "Bearer \(token)",
            "tailscale-user-login": "alice@example.com",
        ]
        if let contentType {
            headers["content-type"] = contentType
        }
        return HTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    func testSharedConformanceVectors() throws {
        let vectors = try loadVectors()

        // 1. Route scope vectors
        guard case .array(let routeCases) = vectors["routeCases"] else {
            return XCTFail("missing routeCases")
        }
        for item in routeCases {
            let name = item["name"]?.stringValue ?? "?"
            guard let scopeObj = item["scope"],
                  let session = scopeObj["session"]?.stringValue,
                  let grantId = scopeObj["grant_id"]?.stringValue,
                  let profileRaw = scopeObj["profile"]?.stringValue,
                  let profile = ToolProfile(rawValue: profileRaw),
                  let runtime = scopeObj["runtime"]?.stringValue,
                  let method = item["method"]?.stringValue,
                  let path = item["path"]?.stringValue,
                  let expectedAllow = item["expectedAllow"]?.boolValue else {
                return XCTFail("malformed routeCase: \(name)")
            }
            let scope = AttachCapabilityScope(
                session: session,
                grantId: grantId,
                profile: profile,
                runtime: runtime
            )
            XCTAssertEqual(scope.allowsRoute(method: method, path: path), expectedAllow, "routeCase \(name)")
        }

        // 2. Tool scope vectors
        guard case .array(let toolCases) = vectors["toolCases"] else {
            return XCTFail("missing toolCases")
        }
        for item in toolCases {
            guard let profileRaw = item["profile"]?.stringValue,
                  let profile = ToolProfile(rawValue: profileRaw),
                  case .array(let allowed) = item["allowed"],
                  case .array(let denied) = item["denied"] else {
                return XCTFail("malformed toolCase")
            }
            let scope = AttachCapabilityScope(
                session: "sess-test",
                grantId: "grant-test",
                profile: profile,
                runtime: "wss://runtime.example.test/ws"
            )
            for t in allowed {
                guard let toolName = t.stringValue else { continue }
                XCTAssertTrue(scope.allowsTool(toolName), "\(profileRaw) should allow \(toolName)")
            }
            for t in denied {
                guard let toolName = t.stringValue else { continue }
                XCTAssertFalse(scope.allowsTool(toolName), "\(profileRaw) should deny \(toolName)")
            }
        }

        // 3. Lifecycle & revocation vectors
        guard case .array(let lifecycleCases) = vectors["lifecycleCases"] else {
            return XCTFail("missing lifecycleCases")
        }
        for item in lifecycleCases {
            let name = item["name"]?.stringValue ?? "?"
            var now = Date(timeIntervalSince1970: 1_700_000_000)
            let store = SessionTokenStore(defaultSessionTTL: 900, maxSessionTTL: 3600, clock: { now })
            let scope1 = AttachCapabilityScope(
                session: "sess-1",
                grantId: "grant-1",
                profile: .observe,
                runtime: "wss://runtime.example.test/ws"
            )
            let scope2 = AttachCapabilityScope(
                session: "sess-2",
                grantId: "grant-2",
                profile: .observe,
                runtime: "wss://runtime.example.test/ws"
            )

            if let offset = item["expiresOffsetSecs"]?.intValue {
                let deadline = now.addingTimeInterval(TimeInterval(offset))
                if item["expectedMint"]?.stringValue == "expired_capability" {
                    XCTAssertThrowsError(
                        try store.mintAttachCapability(scope: scope1, principal: "alice@example.com", expiresAt: deadline),
                        "lifecycleCase \(name)"
                    ) { err in
                        XCTAssertEqual(err as? SessionTokenStore.MintError, .expiredCapability, "lifecycleCase \(name)")
                    }
                } else {
                    let minted = try store.mintAttachCapability(scope: scope1, principal: "alice@example.com", expiresAt: deadline)
                    XCTAssertNotNil(store.verify(minted.token), "lifecycleCase \(name)")
                    if let verifyOffset = item["verifyAtOffsetSecs"]?.intValue,
                       item["expectedVerifyAtDeadline"]?.boolValue == false {
                        now = now.addingTimeInterval(TimeInterval(verifyOffset))
                        XCTAssertNil(store.verify(minted.token), "lifecycleCase \(name) at deadline")
                    }
                }
            } else if let action = item["action"]?.stringValue {
                let targetId = item["targetGrantId"]?.stringValue ?? "grant-1"
                let session = try store.mintSession(principal: "alice@example.com")
                let cap1 = try store.mintAttachCapability(scope: scope1, principal: "alice@example.com", expiresAt: now.addingTimeInterval(600))
                let cap2 = try store.mintAttachCapability(scope: scope2, principal: "alice@example.com", expiresAt: now.addingTimeInterval(600))
                switch action {
                case "revoke_grant":
                    XCTAssertEqual(store.revokeGrant(targetId), 1, "lifecycleCase \(name)")
                case "bump_generation":
                    store.bumpGeneration()
                default:
                    XCTFail("unknown action \(action)")
                }
                XCTAssertEqual(store.verify(cap1.token) != nil, item["expectedTargetValid"]?.boolValue ?? false, "lifecycleCase \(name)")
                XCTAssertEqual(store.verify(cap2.token) != nil, item["expectedOtherValid"]?.boolValue ?? false, "lifecycleCase \(name)")
                XCTAssertEqual(store.verify(session.token) != nil, item["expectedSessionValid"]?.boolValue ?? false, "lifecycleCase \(name)")
            } else {
                XCTFail("unhandled lifecycleCase \(name)")
            }
        }

        // 4. Session / runtime binding vectors (F2)
        guard case .array(let bindingCases) = vectors["bindingCases"] else {
            return XCTFail("missing bindingCases")
        }
        for item in bindingCases {
            let name = item["name"]?.stringValue ?? "?"
            guard let scopeObj = item["scope"],
                  let session = scopeObj["session"]?.stringValue,
                  let grantId = scopeObj["grant_id"]?.stringValue,
                  let profileRaw = scopeObj["profile"]?.stringValue,
                  let profile = ToolProfile(rawValue: profileRaw),
                  let runtime = scopeObj["runtime"]?.stringValue,
                  let presentedSession = item["presentedSession"]?.stringValue,
                  let presentedRuntime = item["presentedRuntime"]?.stringValue,
                  let expectedMatch = item["expectedMatch"]?.boolValue else {
                return XCTFail("malformed bindingCase: \(name)")
            }
            let scope = AttachCapabilityScope(
                session: session,
                grantId: grantId,
                profile: profile,
                runtime: runtime
            )
            XCTAssertEqual(
                scope.matchesBinding(session: presentedSession, runtime: presentedRuntime),
                expectedMatch,
                "bindingCase \(name)"
            )
        }
    }

    func testAttachCapabilityMintScopeAndImmediateRevocation() async throws {
        let store = SessionTokenStore(defaultSessionTTL: 900, maxSessionTTL: 3600)
        let server = MCPServer(
            name: "test-server",
            version: "0.0.1",
            tools: [
                SimpleTestTool(name: "sys_info"),
                SimpleTestTool(name: "screenshot"),
                SimpleTestTool(name: "exec"),
            ]
        )
        let attach = AttachManager(
            server: server,
            computerId: "test-mac",
            log: { _ in }
        )
        let auth = AuthPolicy(allowedLogins: ["alice@example.com"], bearerToken: "bootstrap-secret")
        let endpoint = MCPHTTPEndpoint(server: server, auth: auth, attach: attach, sessionStore: store)

        // 1. Mint session token
        let session = try store.mintSession(principal: "alice@example.com")

        // 2. Create observe grant via POST /attach -> returns capability_token ONCE
        let createBody = try JSONCoding.encoder.encode(JSONValue.object([
            "runtime": "wss://runtime.example.test/ws",
            "session": "sess-cap",
            "profile": "observe",
            "ttl_secs": .number(300),
            "secret": "runtime-slot-secret",
            "computer_id": "test-mac",
        ]))
        let createResp = await endpoint.handle(
            makeHTTPRequest(method: "POST", path: "/attach", token: session.token, body: createBody),
            remoteIsLoopback: true
        )
        XCTAssertEqual(createResp.status, 202)
        let created = try JSONCoding.decoder.decode(JSONValue.self, from: createResp.body)
        let grantId: String = try XCTUnwrap(created["id"]?.stringValue)
        let capToken: String = try XCTUnwrap(created["capability_token"]?.stringValue)
        XCTAssertEqual(created["capability_scope"]?["grant_id"]?.stringValue, grantId)
        XCTAssertEqual(created["capability_scope"]?["session"]?.stringValue, "sess-cap")
        XCTAssertEqual(created["capability_scope"]?["profile"]?.stringValue, "observe")
        XCTAssertEqual(created["capability_scope"]?["runtime"]?.stringValue, "wss://runtime.example.test/ws")

        // 3. GET /attach and GET /attach/{id} must NEVER expose capability_token
        let listResp = await endpoint.handle(
            makeHTTPRequest(method: "GET", path: "/attach", token: session.token),
            remoteIsLoopback: true
        )
        XCTAssertEqual(listResp.status, 200)
        XCTAssertFalse(String(decoding: listResp.body, as: UTF8.self).contains(capToken))

        let getOwnResp = await endpoint.handle(
            makeHTTPRequest(method: "GET", path: "/attach/\(grantId)", token: capToken),
            remoteIsLoopback: true
        )
        XCTAssertEqual(getOwnResp.status, 200)
        XCTAssertFalse(String(decoding: getOwnResp.body, as: UTF8.self).contains(capToken))

        // 4. Out-of-scope routes rejected with 403
        for (method, path) in [("GET", "/attach"), ("POST", "/attach"), ("GET", "/attach/other-grant"), ("DELETE", "/attach/other-grant")] {
            let denied = await endpoint.handle(
                makeHTTPRequest(method: method, path: path, token: capToken),
                remoteIsLoopback: true
            )
            XCTAssertEqual(denied.status, 403, "\(method) \(path) must be 403 for capability token")
        }

        // 5. Scoped MCP routing: observe capability sees sys_info + screenshot, NOT exec
        let listToolsBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        let mcpListResp = await endpoint.handle(
            makeHTTPRequest(method: "POST", path: "/mcp", token: capToken, body: listToolsBody),
            remoteIsLoopback: true
        )
        XCTAssertEqual(mcpListResp.status, 200)
        let mcpListText = String(decoding: mcpListResp.body, as: UTF8.self)
        XCTAssertTrue(mcpListText.contains("sys_info"))
        XCTAssertTrue(mcpListText.contains("screenshot"))
        XCTAssertFalse(mcpListText.contains("\"exec\""))

        // Calling exec under observe capability returns JSON-RPC error
        let execBody = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"exec","arguments":{}}}"#.utf8)
        let mcpExecResp = await endpoint.handle(
            makeHTTPRequest(method: "POST", path: "/mcp", token: capToken, body: execBody),
            remoteIsLoopback: true
        )
        XCTAssertEqual(mcpExecResp.status, 200)
        let mcpExecJSON = try JSONCoding.decoder.decode(JSONValue.self, from: mcpExecResp.body)
        XCTAssertNotNil(mcpExecJSON["error"], "exec must be rejected as unknown tool under observe capability")

        // 6. DELETE /attach/{grantId} immediately invalidates capability token while session token stays valid
        let delResp = await endpoint.handle(
            makeHTTPRequest(method: "DELETE", path: "/attach/\(grantId)", token: capToken),
            remoteIsLoopback: true
        )
        XCTAssertEqual(delResp.status, 204)

        let afterRevoke = await endpoint.handle(
            makeHTTPRequest(method: "POST", path: "/mcp", token: capToken, body: listToolsBody),
            remoteIsLoopback: true
        )
        XCTAssertEqual(afterRevoke.status, 401, "capability token must be rejected immediately after revoke")
        XCTAssertNotNil(store.verify(session.token), "session token must remain valid after grant revoke")
    }

    func testAtomicPreMintFailureLeavesNoOrphanGrant() async throws {
        let store = SessionTokenStore(defaultSessionTTL: 900, maxSessionTTL: 3600)
        let server = MCPServer(name: "test-server", version: "0.0.1", tools: [SimpleTestTool(name: "sys_info")])
        let attach = AttachManager(
            server: server,
            computerId: "test-mac",
            log: { _ in }
        )
        let req = AttachManager.Request(
            runtime: "wss://runtime.example.test/ws",
            session: "sess-f9",
            profile: .observe,
            ttl: 300,
            secret: "runtime-slot-secret",
            adminCredential: nil,
            requestedProfile: "observe",
            computerId: "test-mac",
            legacySlot: false
        )
        do {
            _ = try await attach.createWithCapability(req, principal: "alice@example.com") { _, _ in
                throw SessionTokenStore.MintError.generationMismatch
            }
            XCTFail("expected generationMismatch")
        } catch {
            XCTAssertEqual(error as? SessionTokenStore.MintError, .generationMismatch)
        }
        let grants = await attach.liveGrants()
        XCTAssertTrue(grants.isEmpty, "failed pre-mint must leave zero orphan grants")
        XCTAssertEqual(store.activeCount(), 0)
    }

    func testObserveGrantTerminalTransitionImmediatelyRevokesCapabilityWithoutSweep() async throws {
        let store = SessionTokenStore(defaultSessionTTL: 900, maxSessionTTL: 3600)
        let server = MCPServer(
            name: "test-server",
            version: "0.0.1",
            tools: [
                SimpleTestTool(name: "sys_info"),
                SimpleTestTool(name: "screenshot"),
            ]
        )
        let attach = AttachManager(
            server: server,
            computerId: "test-mac",
            log: { _ in }
        )
        let auth = AuthPolicy(allowedLogins: ["alice@example.com"], bearerToken: "bootstrap-secret")
        let endpoint = MCPHTTPEndpoint(server: server, auth: auth, attach: attach, sessionStore: store)

        let session = try store.mintSession(principal: "alice@example.com")

        func createObserveGrant(sessionName: String) async throws -> (grantId: String, capToken: String) {
            let body = try JSONCoding.encoder.encode(JSONValue.object([
                "runtime": "wss://runtime.example.test/ws",
                "session": .string(sessionName),
                "profile": "observe",
                "ttl_secs": .number(300),
                "secret": "runtime-slot-secret",
                "computer_id": "test-mac",
            ]))
            let resp = await endpoint.handle(
                makeHTTPRequest(method: "POST", path: "/attach", token: session.token, body: body),
                remoteIsLoopback: true
            )
            XCTAssertEqual(resp.status, 202)
            let created = try JSONCoding.decoder.decode(JSONValue.self, from: resp.body)
            return (
                try XCTUnwrap(created["id"]?.stringValue),
                try XCTUnwrap(created["capability_token"]?.stringValue)
            )
        }

        let g1 = try await createObserveGrant(sessionName: "sess-term-1")
        let g2 = try await createObserveGrant(sessionName: "sess-term-2")

        XCTAssertNotNil(store.verify(g1.capToken))
        XCTAssertNotNil(store.verify(g2.capToken))

        let listToolsBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8)
        let beforeEnd = await endpoint.handle(
            makeHTTPRequest(method: "POST", path: "/mcp", token: g1.capToken, body: listToolsBody),
            remoteIsLoopback: true
        )
        XCTAssertEqual(beforeEnd.status, 200)

        // Transition observe grant 1 to a terminal state WITHOUT calling sweep().
        await attach.update(g1.grantId, state: .ended(.sessionEnded))

        XCTAssertNil(store.verify(g1.capToken), "observe grant capability token must be revoked immediately on .ended without sweep")
        let afterEnd = await endpoint.handle(
            makeHTTPRequest(method: "POST", path: "/mcp", token: g1.capToken, body: listToolsBody),
            remoteIsLoopback: true
        )
        XCTAssertEqual(afterEnd.status, 401, "ended observe grant capability token must return 401 immediately without sweep")

        // Unrelated observe grant and session token remain valid.
        XCTAssertNotNil(store.verify(g2.capToken), "other observe grant capability token must remain valid")
        XCTAssertNotNil(store.verify(session.token), "session token must remain valid")

        // Verify another terminal reason (.deadline) also revokes immediately without sweep.
        await attach.update(g2.grantId, state: .ended(.deadline))
        XCTAssertNil(store.verify(g2.capToken), "observe grant capability token must be revoked immediately on .ended(.deadline) without sweep")
    }
}

private struct SimpleTestTool: Tool {
    let name: String
    var description: String { "test tool \(name)" }
    var inputSchema: JSONValue { .object(["type": "object"]) }
    func call(arguments: JSONValue) async throws -> ToolResult {
        .text("ok:\(name)")
    }
}
