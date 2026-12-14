import Foundation
import Network
import XCTest
@testable import InstanceMCPCore

// MARK: - helpers

struct FakeExecTool: Tool {
    let name: String
    let description = "fake"
    let inputSchema: JSONValue = ["type": "object"]
    func call(arguments: JSONValue) async throws -> ToolResult { .text("ran \(name)") }
}

func toolNames(_ r: HTTPResponse) -> [String] {
    decodeJSON(r.body)["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
}

func fullServer() -> MCPServer {
    MCPServer(name: "t", version: "0", instructions: "base", tools: [
        EchoTool(), FakeExecTool(name: "exec"), FakeExecTool(name: "exec_start"),
        FakeExecTool(name: "exec_poll"), FakeExecTool(name: "screenshot"),
    ])
}

// MARK: - Tool profiles

final class ToolProfileTests: XCTestCase {
    func testObserveDropsEverythingButLooking() async {
        let scoped = fullServer().scoped(to: .observe)
        XCTAssertEqual(scoped.toolNames, ["screenshot"])
        let list = await scoped.handle(try! JSONCoding.decoder.decode(JSONRPCRequest.self, from: rpc("tools/list")))
        let names = list?.result?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
        XCTAssertEqual(names, ["screenshot"])
    }

    func testOwnerKeepsEverything() {
        XCTAssertEqual(fullServer().scoped(to: .owner).toolNames, ["echo", "exec", "exec_start", "exec_poll", "screenshot"])
    }

    func testCallingAnOmittedToolLooksLikeAnUnknownTool() async {
        let scoped = fullServer().scoped(to: .observe)
        let call = await scoped.handle(try! JSONCoding.decoder.decode(JSONRPCRequest.self,
            from: rpc("tools/call", params: ["name": "exec", "arguments": ["command": "id"]])))
        XCTAssertEqual(call?.error?.code, JSONRPCError.invalidParams)
        XCTAssertTrue(call?.error?.message.contains("unknown tool") == true)
        // Exactly the same shape as a tool that never existed.
        let ghost = await scoped.handle(try! JSONCoding.decoder.decode(JSONRPCRequest.self,
            from: rpc("tools/call", params: ["name": "nope", "arguments": [:]])))
        XCTAssertEqual(ghost?.error?.code, call?.error?.code)
    }

    func testScopedCanCarryItsOwnInstructions() async {
        let scoped = fullServer().scoped(to: .observe, instructions: "sandboxed")
        let init_ = await scoped.handle(try! JSONCoding.decoder.decode(JSONRPCRequest.self, from: rpc("initialize")))
        XCTAssertEqual(init_?.result?["instructions"]?.stringValue, "sandboxed")
        XCTAssertEqual(fullServer().scoped(to: .observe).instructions, "base")
    }
}

// MARK: - Redial policy (CLIENT-CONTRACT §9.2)

final class ReverseAttachPolicyTests: XCTestCase {
    func testTerminalCloseCodesStop() {
        XCTAssertEqual(ReverseAttachClient.disposition(closeCode: 4001), .stop(.grantExpired))
        XCTAssertEqual(ReverseAttachClient.disposition(closeCode: 4002), .stop(.replaced))
        XCTAssertEqual(ReverseAttachClient.disposition(closeCode: 4004), .stop(.sessionEnded))
        XCTAssertEqual(ReverseAttachClient.disposition(closeCode: 4010), .stop(.revoked))
    }

    func testRecoverableCloseCodesRedial() {
        for code in [1000, 1001, 1006, 4006, 4009, 4011] {
            XCTAssertEqual(ReverseAttachClient.disposition(closeCode: code), .redial, "code \(code)")
        }
    }

    /// openab-pty#86: the runtime closes a Mac that went silent past its ping
    /// budget with 4011. That is a drop, not an ending: the grant is still good.
    func testLivenessCloseRedials() {
        XCTAssertEqual(ReverseAttachClient.disposition(closeCode: 4011), .redial)
        XCTAssertEqual(ReverseAttachClient.disposition(closeCode: 4011, kind: .switchboard), .redial)
    }

    func testLongExecIsRefusedOnARuntimeAttachWithAPointerToExecStart() async {
        let c = ReverseAttachClient.Config(runtime: URL(string: "ws://h:1")!, session: "s", secret: "x",
                                           profile: .owner, deadline: .distantFuture)
        let client = ReverseAttachClient(config: c, server: fullServer())
        func call(_ args: JSONValue) async -> JSONValue {
            let text = await client.answer(String(decoding: rpc("tools/call", id: 9, params: ["name": "exec", "arguments": args]), as: UTF8.self))
            return decodeJSON(Data(text!.utf8))
        }
        let refused = await call(["command": "sleep 1500", "timeout_secs": 600])
        XCTAssertEqual(refused["id"]?.intValue, 9)
        XCTAssertEqual(refused["result"]?["isError"]?.boolValue, true, "a tool error the model can read: \(refused)")
        let message = refused["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        XCTAssertTrue(message.contains("exec_start"), message)
        XCTAssertTrue(message.contains("100"), message)

        // osascript has the same limit (its own cap is 300 s).
        let osa = await client.answer(String(decoding: rpc("tools/call", id: 11, params: ["name": "osascript", "arguments": ["script": "delay 200", "timeout_secs": 200]]), as: UTF8.self))
        let osaResult = decodeJSON(Data(osa!.utf8))["result"]
        XCTAssertEqual(osaResult?["isError"]?.boolValue, true, "\(String(describing: osaResult))")
        XCTAssertTrue((osaResult?["content"]?.arrayValue?.first?["text"]?.stringValue ?? "").hasPrefix("osascript timeout_secs 200"))

        for ok: JSONValue in [["command": "id"], ["command": "id", "timeout_secs": 100]] {
            let r = await call(ok)
            XCTAssertEqual(r["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue, "ran exec", "\(ok)")
        }
        // Other tools keep their own limits.
        let start = await client.answer(String(decoding: rpc("tools/call", id: 10, params: ["name": "exec_start", "arguments": ["command": "x", "timeout_secs": 3600]]), as: UTF8.self))
        XCTAssertEqual(decodeJSON(Data(start!.utf8))["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue, "ran exec_start")
    }

    /// The long-call guard must not name a tool the profile hides: under `observe`
    /// a long `exec` / `osascript` is an *unknown tool*, like any hidden call (#59).
    func testLongExecUnderObserveIsAnUnknownTool() async {
        let c = ReverseAttachClient.Config(runtime: URL(string: "ws://h:1")!, session: "s", secret: "x",
                                           profile: .observe, deadline: .distantFuture)
        let client = ReverseAttachClient(config: c, server: fullServer().scoped(to: .observe))
        for (tool, args) in [("exec", ["command": "id", "timeout_secs": 600] as JSONValue),
                             ("osascript", ["script": "delay 1", "timeout_secs": 200])] {
            let req = try! JSONCoding.decoder.decode(JSONRPCRequest.self,
                from: rpc("tools/call", id: 3, params: ["name": .string(tool), "arguments": args]))
            let refusal = await client.refuseLongExec(req)
            XCTAssertNil(refusal, tool)
            let text = await client.answer(String(decoding: rpc("tools/call", id: 3, params: ["name": .string(tool), "arguments": args]), as: UTF8.self))
            let r = decodeJSON(Data(text!.utf8))
            XCTAssertEqual(r["error"]?["code"]?.intValue, JSONRPCError.invalidParams, "\(tool): \(r)")
            XCTAssertTrue(r["error"]?["message"]?.stringValue?.contains("unknown tool") == true, "\(r)")
        }
    }

    func testLongExecIsNotRefusedOnASwitchboardAttach() async {
        let c = ReverseAttachClient.Config.switchboard(url: URL(string: "ws://127.0.0.1:1/vm/attach")!, secret: "x", profile: .owner)
        let client = ReverseAttachClient(config: c, server: fullServer())
        let text = await client.answer(String(decoding: rpc("tools/call", id: 1, params: ["name": "exec", "arguments": ["command": "id", "timeout_secs": 600]]), as: UTF8.self))
        XCTAssertEqual(decodeJSON(Data(text!.utf8))["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue, "ran exec")
    }

    func testEveryGrantProfileIsToldToKeepCallsShort() {
        for p in ToolProfile.allCases {
            let text = AttachManager.grantInstructions(profile: p, base: "base") ?? ""
            XCTAssertTrue(text.hasPrefix("base\n\n"), p.rawValue)
            XCTAssertTrue(text.contains("60 seconds"), p.rawValue)
            XCTAssertTrue(text.contains("`exec_start`") && text.contains("`exec_poll`"), p.rawValue)
            XCTAssertTrue(text.contains("never `sleep` inside `exec`"), p.rawValue)
            XCTAssertEqual(text.contains("one at a time"), p != .observe, p.rawValue)
        }
        XCTAssertEqual(AttachManager.grantInstructions(profile: .owner, base: nil),
                       AttachManager.uiOrderNotice + "\n\n" + AttachManager.longCallNotice)
    }

    func testHandshakeRejectionStopsButThrottleWaits() {
        XCTAssertEqual(ReverseAttachClient.disposition(handshakeStatus: 401), .stop(.handshakeRejected(401)))
        XCTAssertEqual(ReverseAttachClient.disposition(handshakeStatus: 404), .stop(.handshakeRejected(404)))
        XCTAssertEqual(ReverseAttachClient.disposition(handshakeStatus: 429), .redial)
        XCTAssertEqual(ReverseAttachClient.disposition(handshakeStatus: 503), .redial)
    }

    func testAttachURLIsBuiltFromTheRuntimeBase() {
        let c = ReverseAttachClient.Config(runtime: URL(string: "ws://100.1.2.3:8090")!, session: "laptop",
                                           secret: "s", profile: .owner, deadline: .distantFuture)
        XCTAssertEqual(c.attachURL.absoluteString, "ws://100.1.2.3:8090/tools/attach/laptop")
        let tls = ReverseAttachClient.Config(runtime: URL(string: "wss://pod.tail.ts.net/")!, session: "x",
                                             secret: "s", profile: .owner, deadline: .distantFuture)
        XCTAssertEqual(tls.attachURL.absoluteString, "wss://pod.tail.ts.net/tools/attach/x")
        let withComputer = ReverseAttachClient.Config(runtime: URL(string: "wss://pod.tail.ts.net/")!, session: "x",
                                                      secret: "s", profile: .observe, deadline: .distantFuture,
                                                      computerId: "mac-a1b2c3d4e5f6")
        XCTAssertEqual(withComputer.attachURL.absoluteString, "wss://pod.tail.ts.net/tools/attach/x/mac-a1b2c3d4e5f6")
        // B4 F1: invalid computerId fails closed without appending unvalidated path segments.
        let invalidComputer = ReverseAttachClient.Config(runtime: URL(string: "wss://pod.tail.ts.net/base")!, session: "x",
                                                         secret: "s", profile: .observe, deadline: .distantFuture,
                                                         computerId: "bad__id/evil")
        XCTAssertEqual(invalidComputer.attachURL.absoluteString, "wss://pod.tail.ts.net/base")
    }

    func testRuntimeMintRequestIncludesComputerId() throws {
        let req = try XCTUnwrap(AttachManager.runtimeMintRequest(
            runtime: URL(string: "wss://pod.tail.ts.net")!,
            session: "s1",
            credential: "adm",
            ttl: 3600,
            computerId: "mac-a1b2c3d4e5f6"
        ))
        let body = try XCTUnwrap(req.httpBody)
        let json = decodeJSON(body)
        XCTAssertEqual(json["ttl_secs"]?.intValue, 3600)
        XCTAssertEqual(json["computer_id"]?.stringValue, "mac-a1b2c3d4e5f6")
    }

    /// The socket answers frames exactly as the HTTP endpoint would, minus auth
    /// and sessions: the grant *is* the auth, no header on the socket is trusted.
    func testFrameAnsweringMatchesDispatch() async {
        let c = ReverseAttachClient.Config(runtime: URL(string: "ws://h:1")!, session: "s", secret: "x",
                                           profile: .observe, deadline: .distantFuture)
        let client = ReverseAttachClient(config: c, server: fullServer().scoped(to: .observe))
        let list = await client.answer(String(decoding: rpc("tools/list", id: 7), as: UTF8.self))
        let parsed = decodeJSON(Data(list!.utf8))
        XCTAssertEqual(parsed["id"]?.intValue, 7)
        XCTAssertEqual(parsed["result"]?["tools"]?.arrayValue?.count, 1)
        let note = await client.answer(String(decoding: rpc("notifications/initialized", id: nil), as: UTF8.self))
        XCTAssertNil(note)
        let garbage = await client.answer("not json")
        XCTAssertEqual(decodeJSON(Data(garbage!.utf8))["error"]?["code"]?.intValue, JSONRPCError.parseError)
    }
}

// MARK: - /attach endpoint

final class AttachEndpointTests: XCTestCase {
    func makeEndpoint(mint: (@Sendable (URL, String, String, TimeInterval) async throws -> (secret: String, expiresIn: TimeInterval))? = nil) -> (MCPHTTPEndpoint, AttachManager) {
        let mgr = AttachManager(server: fullServer(), ownerGate: FakeOwnerGate(), mint: mint)
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: mgr)
        return (ep, mgr)
    }
    func req(_ method: String, _ path: String, body: JSONValue? = nil, auth: Bool = true) -> HTTPRequest {
        var h = ["content-type": "application/json"]
        if auth { h["tailscale-user-login"] = "a@b"; h["x-forwarded-for"] = "100.1.1.1" }
        let data = body.map { try! JSONCoding.encoder.encode($0) } ?? Data()
        return HTTPRequest(method: method, path: path, query: nil, headers: h, body: data)
    }

    func testAttachNeedsTheHumanCredential() async {
        let (ep, _) = makeEndpoint()
        let r = await ep.handle(req("GET", "/attach", auth: false), remoteIsLoopback: true)
        XCTAssertEqual(r.status, 401)
        let r2 = await ep.handle(req("POST", "/attach", body: ["runtime": "ws://h:1", "session": "s", "secret": "x"], auth: false), remoteIsLoopback: true)
        XCTAssertEqual(r2.status, 401)
    }

    func testAttachIs404WhenDisabled() async {
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]))
        let r = await ep.handle(req("GET", "/attach"), remoteIsLoopback: true)
        XCTAssertEqual(r.status, 404)
    }

    func testBadRequestsAre400() async {
        let (ep, _) = makeEndpoint()
        let cases: [(JSONValue, String)] = [
            (["session": "s", "secret": "x"], "runtime"),
            (["runtime": "http://h:1", "session": "s", "secret": "x"], "ws://"),
            (["runtime": "ws://h:1", "session": "Bad_Name", "secret": "x"], "session"),
            (["runtime": "ws://h:1", "session": "s", "secret": "x", "profile": "root"], "profile"),
            (["runtime": "ws://h:1", "session": "s", "secret": "x", "ttl_secs": 0], "ttl"),
            (["runtime": "ws://h:1", "session": "s", "secret": "x", "ttl_secs": 86401], "ttl"),
            (["runtime": "ws://h:1", "session": "s"], "exactly one"),
            (["runtime": "ws://h:1", "session": "s", "secret": "x", "admin_credential": "y"], "exactly one"),
        ]
        for (body, needle) in cases {
            let r = await ep.handle(req("POST", "/attach", body: body), remoteIsLoopback: true)
            XCTAssertEqual(r.status, 400, "\(body)")
            XCTAssertTrue(decodeJSON(r.body)["error"]?.stringValue?.contains(needle) == true, "\(body) → \(String(decoding: r.body, as: UTF8.self))")
        }
    }

    /// #59: the retired `desktop` succeeds as `observe`, never `owner`, and says so
    /// in the response and in the grant list.
    func testDesktopRequestRunsAsObserveWithAWarning() async {
        let (ep, mgr) = makeEndpoint()
        let r = await ep.handle(req("POST", "/attach", body: [
            "runtime": "ws://127.0.0.1:9", "session": "d", "secret": "abc", "profile": "desktop",
            "computer_id": "mac-test123",
        ]), remoteIsLoopback: true)
        XCTAssertEqual(r.status, 202, String(decoding: r.body, as: UTF8.self))
        let g = decodeJSON(r.body)
        XCTAssertEqual(g["profile"]?.stringValue, "observe")
        XCTAssertEqual(g["requested_profile"]?.stringValue, "desktop")
        XCTAssertEqual(g["warning"]?.stringValue, ToolProfile.retiredWarning)
        XCTAssertEqual(g["computer_id"]?.stringValue, "mac-test123")
        XCTAssertTrue(ComputerIdentity.isValid(g["computer_id"]?.stringValue ?? ""))
        let id = g["id"]!.stringValue!
        let one = decodeJSON(await ep.handle(req("GET", "/attach/\(id)"), remoteIsLoopback: true).body)
        XCTAssertEqual(one["profile"]?.stringValue, "observe")
        XCTAssertEqual(one["requested_profile"]?.stringValue, "desktop")
        XCTAssertEqual(one["warning"]?.stringValue, ToolProfile.retiredWarning)
        XCTAssertEqual(one["computer_id"]?.stringValue, "mac-test123")
        let listBody = decodeJSON(await ep.handle(req("GET", "/attach"), remoteIsLoopback: true).body)
        XCTAssertEqual(listBody["computer_id"]?.stringValue, mgr.computerId)
        let listed = listBody["grants"]?.arrayValue?.first
        XCTAssertEqual(listed?["requested_profile"]?.stringValue, "desktop")
        XCTAssertEqual(listed?["computer_id"]?.stringValue, "mac-test123")
        let grant = await mgr.get(id)
        XCTAssertEqual(grant?.profile, .observe)
    }

    func testExternalSecretAttachRequiresExplicitSlotOrLegacyFlag() async {
        let (ep, _) = makeEndpoint()
        // Ambiguous secret-only request without computer_id or legacy_slot fails closed (400).
        let ambiguous = await ep.handle(req("POST", "/attach", body: [
            "runtime": "ws://127.0.0.1:9", "session": "s1", "secret": "abc",
        ]), remoteIsLoopback: true)
        XCTAssertEqual(ambiguous.status, 400)
        // Invalid computer_id fails closed (400).
        let badCid = await ep.handle(req("POST", "/attach", body: [
            "runtime": "ws://127.0.0.1:9", "session": "s1", "secret": "abc", "computer_id": "bad__id",
        ]), remoteIsLoopback: true)
        XCTAssertEqual(badCid.status, 400)
        // Conflicting computer_id + legacy_slot fails closed (400).
        let both = await ep.handle(req("POST", "/attach", body: [
            "runtime": "ws://127.0.0.1:9", "session": "s1", "secret": "abc",
            "computer_id": "mac-1", "legacy_slot": true,
        ]), remoteIsLoopback: true)
        XCTAssertEqual(both.status, 400)
        // Explicit legacy_slot: true succeeds and omits computer_id.
        let legacy = await ep.handle(req("POST", "/attach", body: [
            "runtime": "ws://127.0.0.1:9", "session": "s2", "secret": "abc", "legacy_slot": true,
        ]), remoteIsLoopback: true)
        XCTAssertEqual(legacy.status, 202)
        XCTAssertNil(decodeJSON(legacy.body)["computer_id"])
    }

    func testMintResponseSlotBindingAndOldRuntimeFallback() async {
        // Old runtime omitting both computer_id and attach fails closed unless legacy_slot: true.
        let oldMgr = AttachManager(
            server: fullServer(),
            ownerGate: FakeOwnerGate(),
            mintSlot: { _, _, _, _, _ in
                AttachManager.MintResult(secret: "sec-1", expiresIn: 60, computerId: nil, attach: nil)
            },
            computerId: "mac-112233445566"
        )
        let oldEp = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: oldMgr)
        let refused = await oldEp.handle(req("POST", "/attach", body: [
            "runtime": "ws://127.0.0.1:9", "session": "s1", "admin_credential": "adm",
        ]), remoteIsLoopback: true)
        XCTAssertEqual(refused.status, 502)

        // Explicit legacy_slot: true allows old mint response to bind to legacy slot.
        let allowed = await oldEp.handle(req("POST", "/attach", body: [
            "runtime": "ws://127.0.0.1:9", "session": "s1", "admin_credential": "adm", "legacy_slot": true,
        ]), remoteIsLoopback: true)
        XCTAssertEqual(allowed.status, 202)
        XCTAssertNil(decodeJSON(allowed.body)["computer_id"])

        // Mismatched computer_id in mint response fails closed.
        let mismatchMgr = AttachManager(
            server: fullServer(),
            ownerGate: FakeOwnerGate(),
            mintSlot: { _, session, _, _, _ in
                AttachManager.MintResult(secret: "sec-2", expiresIn: 60,
                                         computerId: "other-host", attach: "/tools/attach/\(session)/other-host")
            },
            computerId: "mac-112233445566"
        )
        let mismatchEp = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: mismatchMgr)
        let mismatchResp = await mismatchEp.handle(req("POST", "/attach", body: [
            "runtime": "ws://127.0.0.1:9", "session": "s1", "admin_credential": "adm",
        ]), remoteIsLoopback: true)
        XCTAssertEqual(mismatchResp.status, 502)
    }

    func testUnknownProfilesGetTheSharedRejection() async {
        let (ep, mgr) = makeEndpoint()
        for name in ["sandbox", "Desktop", "OWNER", "browser", "", " owner"] {
            let r = await ep.handle(req("POST", "/attach", body: ["runtime": "ws://127.0.0.1:9", "session": "u", "secret": "abc", "profile": .string(name)]), remoteIsLoopback: true)
            XCTAssertEqual(r.status, 400, name)
            XCTAssertEqual(decodeJSON(r.body)["error"]?.stringValue, ToolProfile.rejectionMessage, name)
        }
        let grants = await mgr.list()
        XCTAssertTrue(grants.isEmpty)
    }

    func testCreateListRevoke() async {
        let (ep, _) = makeEndpoint()
        // Unreachable runtime: the grant exists and the client is dialing/redialing.
        let r = await ep.handle(req("POST", "/attach", body: ["runtime": "wss://127.0.0.1:9", "session": "laptop", "secret": "abc", "ttl_secs": 60, "legacy_slot": true]), remoteIsLoopback: true)
        XCTAssertEqual(r.status, 202, String(decoding: r.body, as: UTF8.self))
        let g = decodeJSON(r.body)
        let id = g["id"]!.stringValue!
        XCTAssertEqual(g["profile"]?.stringValue, "observe", "the fail-closed default (#59)")
        XCTAssertEqual(g["requested_profile"]?.stringValue, "observe")
        XCTAssertNil(g["warning"])
        XCTAssertEqual(g["principal"]?.stringValue, "a@b")
        XCTAssertEqual(g["session"]?.stringValue, "laptop")

        let list = await ep.handle(req("GET", "/attach"), remoteIsLoopback: true)
        XCTAssertEqual(decodeJSON(list.body)["grants"]?.arrayValue?.count, 1)

        let one = await ep.handle(req("GET", "/attach/\(id)"), remoteIsLoopback: true)
        XCTAssertEqual(one.status, 200)

        // Same target again replaces, not duplicates.
        let again = await ep.handle(req("POST", "/attach", body: ["runtime": "wss://127.0.0.1:9", "session": "laptop", "secret": "def", "ttl_secs": 60, "profile": "observe", "legacy_slot": true]), remoteIsLoopback: true)
        XCTAssertEqual(again.status, 202)
        let list2 = await ep.handle(req("GET", "/attach"), remoteIsLoopback: true)
        let grants = decodeJSON(list2.body)["grants"]!.arrayValue!
        XCTAssertEqual(grants.count, 1)
        XCTAssertEqual(grants[0]["profile"]?.stringValue, "observe")
        let id2 = grants[0]["id"]!.stringValue!
        XCTAssertNotEqual(id, id2)

        let del = await ep.handle(req("DELETE", "/attach/\(id2)"), remoteIsLoopback: true)
        XCTAssertEqual(del.status, 204)
        let gone = await ep.handle(req("DELETE", "/attach/\(id2)"), remoteIsLoopback: true)
        XCTAssertEqual(gone.status, 404)
        let empty = await ep.handle(req("GET", "/attach"), remoteIsLoopback: true)
        XCTAssertEqual(decodeJSON(empty.body)["grants"]?.arrayValue?.count, 0)
    }

    func testAdminCredentialPathMintsAndDoesNotStoreIt() async {
        final class Box: @unchecked Sendable { var seen: [(URL, String, String, TimeInterval)] = [] }
        let box = Box()
        let (ep, mgr) = makeEndpoint(mint: { rt, s, cred, ttl in
            box.seen.append((rt, s, cred, ttl)); return ("minted-secret", 120)
        })
        let r = await ep.handle(req("POST", "/attach", body: ["runtime": "ws://127.0.0.1:9", "session": "s", "admin_credential": "hunter2", "ttl_secs": 3600]), remoteIsLoopback: true)
        XCTAssertEqual(r.status, 202, String(decoding: r.body, as: UTF8.self))
        XCTAssertEqual(box.seen.count, 1)
        XCTAssertEqual(box.seen[0].2, "hunter2")
        // The runtime said 120 s; that wins over our 3600.
        let expires = decodeJSON(r.body)["expires_in_secs"]!.doubleValue!
        XCTAssertLessThanOrEqual(expires, 120)
        let grants = await mgr.list()
        XCTAssertEqual(grants.count, 1)
        // Nothing in the grant record carries either credential.
        let dumped = String(decoding: try! JSONCoding.encoder.encode(grants[0].json), as: UTF8.self)
        XCTAssertFalse(dumped.contains("hunter2"))
        XCTAssertFalse(dumped.contains("minted-secret"))
    }

    func testMintFailureIs502() async {
        let (ep, _) = makeEndpoint(mint: { _, _, _, _ in throw AttachManager.Failure.mintFailed(status: 401) })
        let r = await ep.handle(req("POST", "/attach", body: ["runtime": "ws://127.0.0.1:9", "session": "s", "admin_credential": "bad"]), remoteIsLoopback: true)
        XCTAssertEqual(r.status, 502)
    }

    func testRuntimeMintRequestForwardsTheRequestedLeaseTTL() throws {
        let req = try XCTUnwrap(AttachManager.runtimeMintRequest(
            runtime: URL(string: "wss://pod.tail.example:8090/base/")!,
            session: "mac",
            credential: "admin-secret",
            ttl: 24 * 3600
        ))
        XCTAssertEqual(req.url?.absoluteString,
                       "https://pod.tail.example:8090/base/admin/sessions/mac/tools-attach")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer admin-secret")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try JSONCoding.decoder.decode(JSONValue.self, from: XCTUnwrap(req.httpBody))
        XCTAssertEqual(body["ttl_secs"]?.intValue, 24 * 3600,
                       "the Mac→runtime hop must not silently fall back to the runtime's 1h default")
        XCTAssertEqual(body.objectValue?.count, 1)
    }
}

// MARK: - End to end against a fake openab-pty runtime

/// A minimal WebSocket server that plays the runtime: accepts the upgrade if the
/// bearer matches, sends `initialize`, then relays two CLI requests and closes
/// with a chosen code. Built on Network.framework's WebSocket support so the
/// test needs no dependency.
final class FakeRuntime: @unchecked Sendable {
    private(set) var port: UInt16 = 0
    private let listener: NWListener
    private let queue = DispatchQueue(label: "fake-runtime")
    let expectedSecret: String
    let closeWith: NWProtocolWebSocket.CloseCode
    /// Frames received from the Mac, in order (JSON).
    private(set) var received: [JSONValue] = []
    private(set) var upgradeAttempts = 0
    let done = XCTestExpectation(description: "runtime finished a connection")

    init(secret: String, closeWith: NWProtocolWebSocket.CloseCode) throws {
        expectedSecret = secret
        self.closeWith = closeWith
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        listener = try NWListener(using: params, on: .any)
        let sem = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.port = self?.listener.port?.rawValue ?? 0; sem.signal() }
            if case .failed = st { sem.signal() }
        }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.start(queue: queue)
        sem.wait()
    }

    func stop() { listener.cancel() }

    private func accept(_ conn: NWConnection) {
        upgradeAttempts += 1
        // Network.framework does not expose the upgrade request headers directly
        // on the server side in a portable way; the secret check is modelled by
        // the *runtime* tests in openab-pty. Here we always accept and drive the
        // MCP conversation, which is what this side is responsible for.
        conn.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.drive(conn) }
        }
        conn.start(queue: queue)
    }

    private func send(_ conn: NWConnection, _ v: JSONValue, _ then: @escaping () -> Void) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "t", metadata: [meta])
        conn.send(content: try! JSONCoding.encoder.encode(v), contentContext: ctx, isComplete: true,
                  completion: .contentProcessed { _ in then() })
    }

    private func recv(_ conn: NWConnection, _ then: @escaping (JSONValue) -> Void) {
        conn.receiveMessage { [weak self] data, _, _, _ in
            guard let data, let v = try? JSONCoding.decoder.decode(JSONValue.self, from: data) else { return }
            self?.received.append(v)
            then(v)
        }
    }

    private func drive(_ conn: NWConnection) {
        // 1. initialize, as the runtime (MCP client) does on attach.
        send(conn, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "openab-pty", "version": "t"]]]) {
            self.recv(conn) { _ in
                // 2. tools/list on behalf of the CLI.
                self.send(conn, ["jsonrpc": "2.0", "id": 2, "method": "tools/list"]) {
                    self.recv(conn) { _ in
                        // 3. a tools/call for exec — must be refused under observe.
                        self.send(conn, ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "exec", "arguments": ["command": "id"]]]) {
                            self.recv(conn) { _ in
                                // 4. a call every profile permits.
                                self.send(conn, ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "screenshot", "arguments": [:]]]) {
                                    self.recv(conn) { _ in
                                        let meta = NWProtocolWebSocket.Metadata(opcode: .close)
                                        meta.closeCode = self.closeWith
                                        let ctx = NWConnection.ContentContext(identifier: "close", metadata: [meta])
                                        conn.send(content: nil, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in
                                            self.done.fulfill()
                                            conn.cancel()
                                        })
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

final class ReverseAttachEndToEndTests: XCTestCase {
    func testMacServesTheRuntimeWithTheObserveProfileAndStopsOnRevoke() async throws {
        let runtime = try FakeRuntime(secret: "s3", closeWith: .privateCode(4010))
        defer { runtime.stop() }
        let states = StateSink()
        let cfg = ReverseAttachClient.Config(runtime: URL(string: "ws://127.0.0.1:\(runtime.port)")!, session: "laptop",
                                             secret: "s3", profile: .observe, deadline: Date().addingTimeInterval(30))
        let client = ReverseAttachClient(config: cfg, server: fullServer().scoped(to: .observe),
                                         onStateChange: { states.push($0) })
        await client.start()

        await fulfillment(of: [runtime.done], timeout: 10)
        // Give the client a beat to observe the close.
        try await Task.sleep(nanoseconds: 300_000_000)

        // The runtime saw four replies with its own ids.
        XCTAssertEqual(runtime.received.count, 4, "\(runtime.received)")
        XCTAssertEqual(runtime.received[0]["id"]?.intValue, 1)
        XCTAssertEqual(runtime.received[0]["result"]?["serverInfo"]?["name"]?.stringValue, "t")
        let names = runtime.received[1]["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue }
        XCTAssertEqual(names, ["screenshot"], "observe profile: look only")
        XCTAssertNotNil(runtime.received[2]["error"], "exec under observe is refused")
        XCTAssertEqual(runtime.received[3]["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue, "ran screenshot")

        // 4010 is terminal: no redial.
        let final_ = await client.state
        XCTAssertEqual(final_, .ended(.revoked), "\(states.all)")
        XCTAssertEqual(runtime.upgradeAttempts, 1)
        XCTAssertTrue(states.all.contains(.attached))
    }

    func testRuntimeReplacedRedialsWithBackoff() async throws {
        let runtime = try FakeRuntime(secret: "s3", closeWith: .privateCode(4006))
        defer { runtime.stop() }
        let states = StateSink()
        var cfg = ReverseAttachClient.Config(runtime: URL(string: "ws://127.0.0.1:\(runtime.port)")!, session: "laptop",
                                             secret: "s3", profile: .owner, deadline: Date().addingTimeInterval(2.5))
        cfg.initialBackoff = 0.2
        let client = ReverseAttachClient(config: cfg, server: fullServer(), onStateChange: { states.push($0) })
        await client.start()
        try await Task.sleep(nanoseconds: 3_500_000_000)
        XCTAssertGreaterThanOrEqual(runtime.upgradeAttempts, 2, "4006 must redial")
        let final_ = await client.state
        XCTAssertEqual(final_, .ended(.deadline), "gives up at the grant deadline: \(states.all)")
        XCTAssertTrue(states.all.contains { if case .waitingToRedial = $0 { return true }; return false })
    }

    /// A connection that stayed up for `stableAfter` resets the backoff on an
    /// openab-pty attach too, not just on a switchboard.
    func testRuntimeAttachResetsBackoffAfterAStableConnection() async throws {
        let runtime = try FakeRuntime(secret: "s3", closeWith: .privateCode(4006))
        defer { runtime.stop() }
        let states = StateSink()
        var cfg = ReverseAttachClient.Config(runtime: URL(string: "ws://127.0.0.1:\(runtime.port)")!, session: "laptop",
                                             secret: "s3", profile: .owner, deadline: Date().addingTimeInterval(3))
        cfg.initialBackoff = 0.2
        cfg.stableAfter = 0      // every connection counts as stable
        let client = ReverseAttachClient(config: cfg, server: fullServer(), onStateChange: { states.push($0) })
        await client.start()
        try await Task.sleep(nanoseconds: 3_500_000_000)
        let waits = states.all.compactMap { s -> Double? in
            if case .waitingToRedial(let w) = s { return w }; return nil
        }
        XCTAssertGreaterThanOrEqual(waits.count, 3, "\(states.all)")
        XCTAssertTrue(waits.allSatisfy { $0 <= 0.2 + 1e-9 }, "backoff must not double after a stable attach: \(waits)")
    }

    func testHandshakeRefusalStops() async throws {
        // Nothing listens here → connection refused → redial, then deadline.
        // (A real 401 is exercised by openab-pty's own suite; here we prove the
        // client does not spin: it backs off and stops at the deadline.)
        var cfg = ReverseAttachClient.Config(runtime: URL(string: "ws://127.0.0.1:1")!, session: "x",
                                             secret: "s", profile: .owner, deadline: Date().addingTimeInterval(1.2))
        cfg.initialBackoff = 0.3
        let states = StateSink()
        let client = ReverseAttachClient(config: cfg, server: fullServer(), onStateChange: { states.push($0) })
        await client.start()
        try await Task.sleep(nanoseconds: 2_500_000_000)
        let final_ = await client.state
        XCTAssertEqual(final_, .ended(.deadline), "\(states.all)")
        let dials = states.all.filter { $0 == .dialing }.count
        XCTAssertLessThanOrEqual(dials, 5, "backoff must bound the dial rate: \(states.all)")
    }
}

final class StateSink: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [ReverseAttachClient.State] = []
    func push(_ s: ReverseAttachClient.State) { lock.lock(); states.append(s); lock.unlock() }
    var all: [ReverseAttachClient.State] { lock.lock(); defer { lock.unlock() }; return states }
}
