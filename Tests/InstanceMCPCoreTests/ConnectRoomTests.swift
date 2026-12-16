import XCTest
@testable import InstanceMCPCore

private final class FakeSwitchboard: @unchecked Sendable {
    private let lock = NSLock()
    var healthStatus = 200
    var healthThrows = false
    var mcpStatus = 200
    var roomFetchIsError = false
    var roomMessages: [(from: String, body: String)] = [
        ("alice", "hello"),
        ("eve", "noise"),
        ("bob", "ping"),
    ]
    private(set) var cursor: Int = 0
    private(set) var requests: [URLRequest] = []
    private(set) var roomFetchBodies: [Data] = []

    func handle(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock(); requests.append(req); lock.unlock()
        let url = req.url!
        func resp(_ status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        }
        if url.path == "/healthz" {
            if healthThrows { throw URLError(.cannotConnectToHost) }
            return (Data("ok".utf8), resp(healthStatus))
        }
        guard url.path == "/mcp" else { return (Data(), resp(404)) }
        if mcpStatus != 200 { return (Data(), resp(mcpStatus)) }
        let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data())) as? [String: Any] ?? [:]
        if body["method"] as? String == "initialize" {
            return (Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8), resp(200, headers: ["Mcp-Session-Id": "sess-1"]))
        }
        if let rawBody = req.httpBody {
            lock.lock(); roomFetchBodies.append(rawBody); lock.unlock()
        }
        if roomFetchIsError {
            return (Data(#"{"jsonrpc":"2.0","id":2,"result":{"isError":true,"content":[{"type":"text","text":"caller is not a member of room"}]}}"#.utf8), resp(200))
        }
        let params = body["params"] as? [String: Any]
        let args = params?["arguments"] as? [String: Any]
        let allow = args?["from"] as? [String]
        let limit = (args?["limit"] as? Int) ?? roomMessages.count
        var collected: [(from: String, body: String)] = []
        lock.lock()
        while cursor < roomMessages.count && collected.count < limit {
            let msg = roomMessages[cursor]
            cursor += 1
            if let allow, !allow.isEmpty, !allow.contains(msg.from) { continue }
            collected.append(msg)
        }
        lock.unlock()
        let payload = ["messages": collected.map { ["from": $0.from, "body": $0.body] }]
        let payloadText = String(decoding: try! JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let rpc: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 2,
            "result": [
                "isError": false,
                "content": [["type": "text", "text": payloadText]],
            ],
        ]
        return (try! JSONSerialization.data(withJSONObject: rpc), resp(200))
    }

    var calls: [String] { lock.lock(); defer { lock.unlock() }; return requests.map { $0.url!.path } }
    func lastRoomFetchArguments() -> [String: Any]? {
        lock.lock(); defer { lock.unlock() }
        guard let data = roomFetchBodies.last,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let params = json["params"] as? [String: Any] else { return nil }
        return params["arguments"] as? [String: Any]
    }
    func authorization(at i: Int) -> String? { lock.lock(); defer { lock.unlock() }; return requests[i].value(forHTTPHeaderField: "Authorization") }
}

private final class CRLogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    var all: String { lock.lock(); defer { lock.unlock() }; return lines.joined(separator: "\n") }
}

final class ConnectRoomTests: XCTestCase {
    let secretToken = "tok-SECRET-1234567890"

    struct Env {
        let dir: URL
        let home: String
        let tokenFile: String
        let stateURL: URL
        let config: ConnectRoomConfig
    }

    func makeEnv(tokenMode: Int = 0o600) throws -> Env {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("oab-cr-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let home = dir.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let tokenFile = dir.appendingPathComponent("room.token")
        try secretToken.write(to: tokenFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: tokenMode], ofItemAtPath: tokenFile.path)
        let cfg = ConnectRoomConfig(switchboard: "https://sb.example.ts.net",
                                    clients: [.init(room: "room-a", client: "client-a", tokenFile: tokenFile.path),
                                              .init(room: "room-b", client: "client-b", tokenFile: tokenFile.path)])
        return Env(dir: dir, home: home.path, tokenFile: tokenFile.path,
                   stateURL: dir.appendingPathComponent("state.json"), config: cfg)
    }

    fileprivate func manager(_ env: Env, _ sb: FakeSwitchboard, log: CRLogBox = CRLogBox()) -> ConnectRoomManager {
        ConnectRoomManager(config: env.config, home: env.home, stateURL: env.stateURL,
                           http: { try await sb.handle($0) }, log: { log.add($0) })
    }

    func read(_ env: Env, _ rel: String) -> String? {
        try? String(contentsOfFile: env.home + "/" + rel, encoding: .utf8)
    }

    func mode(_ path: String) -> Int {
        ((try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions]) as? Int) ?? -1
    }

    // MARK: config and token file

    func testConfigValidationAndTokenFilePermissions() throws {
        XCTAssertThrowsError(try ConnectRoomConfig(switchboard: "ftp://x", clients: []).validate())
        XCTAssertThrowsError(try ConnectRoomConfig(switchboard: "https://x.ts.net", clients: [
            .init(room: "r", client: "c", tokenFile: "/a"), .init(room: "r", client: "d", tokenFile: "/b")]).validate())
        XCTAssertThrowsError(try ConnectRoomConfig(switchboard: "https://x.ts.net", clients: [
            .init(room: "r", client: "c", tokenFile: "relative.token")]).validate())

        let ok = try makeEnv()
        XCTAssertEqual(try ConnectRoomConfig.readToken(atPath: ok.tokenFile), secretToken)
        let wide = try makeEnv(tokenMode: 0o644)
        XCTAssertThrowsError(try ConnectRoomConfig.readToken(atPath: wide.tokenFile)) {
            XCTAssertTrue("\($0)".contains("chmod 600"))
        }
        let link = ok.dir.appendingPathComponent("link.token")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: ok.tokenFile)
        XCTAssertThrowsError(try ConnectRoomConfig.readToken(atPath: link.path), "a symlink is not a regular file")
        let empty = ok.dir.appendingPathComponent("empty.token")
        FileManager.default.createFile(atPath: empty.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        XCTAssertThrowsError(try ConnectRoomConfig.readToken(atPath: empty.path))
    }

    // MARK: opencode (JSONC)

    let opencodeOriginal = """
    {
      "$schema": "https://opencode.ai/config.json",
      //"model": "kept-comment",
      "mcp": {
        "github": {
          "type": "remote", // trailing comment kept
          "url": "https://api.githubcopilot.com/mcp/"
        }
      },
      /* block comment kept */
      "plugin": ["vibe-open-auth"]
    }

    """

    func testOpenCodeWriterKeepsCommentsAndRemoveRestoresTheOriginalBytes() throws {
        let env = try makeEnv()
        let path = env.home + "/.config/opencode/opencode.json"
        try FileManager.default.createDirectory(atPath: env.home + "/.config/opencode", withIntermediateDirectories: true)
        try opencodeOriginal.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        let w = try XCTUnwrap(AgentConfigWriters.writer(for: .opencode, home: env.home))
        let url = URL(string: "https://sb.example.ts.net/mcp")!

        try w.install(entryName: "oab-room-room-a", url: url, token: secretToken)
        let after = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(after.contains("//\"model\": \"kept-comment\""))
        XCTAssertTrue(after.contains("// trailing comment kept"))
        XCTAssertTrue(after.contains("/* block comment kept */"))
        XCTAssertTrue(after.contains("\"github\""))
        XCTAssertTrue(after.contains("\"oab-room-room-a\""))
        XCTAssertTrue(after.contains("Bearer \(secretToken)"))
        XCTAssertEqual(mode(path), 0o600, "a file holding a token is 0600")
        XCTAssertEqual(try String(contentsOfFile: path + ".oab-room-backup", encoding: .utf8), opencodeOriginal)

        // Installing again replaces the same entry, it does not duplicate it.
        try w.install(entryName: "oab-room-room-a", url: url, token: secretToken)
        let again = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(again.components(separatedBy: "\"oab-room-room-a\"").count - 1, 1)

        try w.remove(entryName: "oab-room-room-a")
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), opencodeOriginal)
    }

    func testOpenCodeWriterHandlesMissingFileMissingMcpAndRefusesGarbage() throws {
        let env = try makeEnv()
        let w = try XCTUnwrap(AgentConfigWriters.writer(for: .opencode, home: env.home))
        let url = URL(string: "https://sb.example.ts.net/mcp")!
        let path = env.home + "/.config/opencode/opencode.json"

        try w.install(entryName: "oab-room-room-a", url: url, token: secretToken)       // no file at all
        let created = try XCTUnwrap(read(env, ".config/opencode/opencode.json"))
        let parsed = try JSONSerialization.jsonObject(with: Data(created.utf8)) as? [String: Any]
        XCTAssertNotNil((parsed?["mcp"] as? [String: Any])?["oab-room-room-a"])
        try w.remove(entryName: "oab-room-room-a")
        XCTAssertNil(((try JSONSerialization.jsonObject(with: Data(XCTUnwrap(read(env, ".config/opencode/opencode.json")).utf8)) as? [String: Any])?["mcp"] as? [String: Any])?["oab-room-room-a"])

        try "{\n  // only a comment and a model\n  \"model\": \"x\"\n}\n".write(toFile: path, atomically: true, encoding: .utf8)
        try w.install(entryName: "oab-room-room-b", url: url, token: secretToken)       // no "mcp" key yet
        let withMcp = try XCTUnwrap(read(env, ".config/opencode/opencode.json"))
        XCTAssertTrue(withMcp.contains("// only a comment and a model"))
        XCTAssertTrue(withMcp.contains("\"oab-room-room-b\""))

        try "this is not json".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try w.install(entryName: "oab-room-room-a", url: url, token: secretToken))
        XCTAssertEqual(read(env, ".config/opencode/opencode.json"), "this is not json", "a file we cannot parse is left untouched")
    }

    // MARK: agy and kiro (JSON)

    func testJSONWritersKeepOtherServersBackUpOnceAndTreatATruncatedFileAsEmpty() throws {
        let env = try makeEnv()
        let url = URL(string: "https://sb.example.ts.net/mcp")!
        for (kind, rel) in [(AgentKind.agy, ".gemini/config/mcp_config.json"), (.kiro, ".kiro/settings/mcp.json")] {
            let path = env.home + "/" + rel
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let original = #"{"mcpServers":{"other":{"url":"https://other.example/mcp"}}}"#
            try original.write(toFile: path, atomically: true, encoding: .utf8)
            let w = try XCTUnwrap(AgentConfigWriters.writer(for: kind, home: env.home))
            try w.install(entryName: "oab-room-room-a", url: url, token: secretToken)
            let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
            let servers = try XCTUnwrap(obj?["mcpServers"] as? [String: Any])
            XCTAssertNotNil(servers["other"], "\(kind)")
            XCTAssertNotNil(servers["oab-room-room-a"], "\(kind)")
            XCTAssertEqual(mode(path), 0o600)
            XCTAssertEqual(try String(contentsOfFile: path + ".oab-room-backup", encoding: .utf8), original)
            try w.install(entryName: "oab-room-room-b", url: url, token: secretToken)
            XCTAssertEqual(try String(contentsOfFile: path + ".oab-room-backup", encoding: .utf8), original, "the backup is never overwritten")
            try w.remove(entryName: "oab-room-room-a")
            try w.remove(entryName: "oab-room-room-b")
            let end = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
            XCTAssertEqual((end?["mcpServers"] as? [String: Any])?.keys.sorted(), ["other"], "\(kind)")
        }
        // kiro-cli once truncated this file to 0 bytes (docs/operators.md): it must read as an empty config.
        let truncated = env.home + "/.kiro/settings/mcp.json"
        try Data().write(to: URL(fileURLWithPath: truncated))
        let kiro = try XCTUnwrap(AgentConfigWriters.writer(for: .kiro, home: env.home))
        try kiro.install(entryName: "oab-room-room-a", url: url, token: secretToken)
        XCTAssertTrue(try String(contentsOfFile: truncated, encoding: .utf8).contains("oab-room-room-a"))

        try "garbage".write(toFile: truncated, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try kiro.install(entryName: "oab-room-room-a", url: url, token: secretToken))
        XCTAssertEqual(try String(contentsOfFile: truncated, encoding: .utf8), "garbage")
        XCTAssertNil(AgentConfigWriters.writer(for: .devin, home: env.home), "devin has no verified config location")
    }

    // MARK: manager

    func testConnectStatusAndDisconnectWriteVerifyAndRemoveExactlyTheEntry() async throws {
        let env = try makeEnv()
        let sb = FakeSwitchboard()
        let log = CRLogBox()
        let m = manager(env, sb, log: log)
        let kiroPath = env.home + "/.kiro/settings/mcp.json"
        try FileManager.default.createDirectory(atPath: env.home + "/.kiro/settings", withIntermediateDirectories: true)
        try #"{"mcpServers":{"keep":{"url":"https://keep.example/mcp"}}}"#.write(toFile: kiroPath, atomically: true, encoding: .utf8)

        let st = try await m.connect(session: "sess-1", room: "room-a", kind: "kiro")
        XCTAssertTrue(st.verified)
        XCTAssertEqual(st.client, "client-a")
        XCTAssertEqual(sb.calls, ["/healthz", "/mcp", "/mcp"], "egress check first, then initialize and room_fetch")
        XCTAssertEqual(sb.authorization(at: 1), "Bearer \(secretToken)")
        let written = try String(contentsOfFile: kiroPath, encoding: .utf8)
        XCTAssertTrue(written.contains("oab-room-room-a") && written.contains("keep"))
        XCTAssertEqual(mode(kiroPath), 0o600)

        // The status JSON, the persisted state and the log never carry the token.
        let statusJSON = String(decoding: try JSONEncoder().encode(await m.status()), as: UTF8.self)
        XCTAssertFalse(statusJSON.contains(secretToken))
        XCTAssertFalse(try String(contentsOf: env.stateURL, encoding: .utf8).contains(secretToken))
        XCTAssertFalse(log.all.contains(secretToken))

        // A new manager on the same state file can still tear the connection down (daemon restart).
        let restarted = manager(env, sb)
        let listed = await restarted.status()
        XCTAssertEqual(listed.map(\.session), ["sess-1"])
        try await restarted.disconnect(session: "sess-1")
        let end = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: kiroPath))) as? [String: Any]
        XCTAssertEqual((end?["mcpServers"] as? [String: Any])?.keys.sorted(), ["keep"])
        let afterList = await restarted.status()
        XCTAssertTrue(afterList.isEmpty)
        do { try await restarted.disconnect(session: "sess-1"); XCTFail("expected notConnected") }
        catch let e as ConnectRoomError { XCTAssertEqual(e.httpStatus, 404) }
    }

    func testConnectFailuresLeaveNoPartialAgentConfig() async throws {
        let env = try makeEnv()
        let path = env.home + "/.gemini/config/mcp_config.json"
        func assertUntouched(_ why: String, file: StaticString = #filePath, line: UInt = #line) {
            let text = try? String(contentsOfFile: path, encoding: .utf8)
            XCTAssertTrue(text == nil || !text!.contains("oab-room-"), "\(why): \(text ?? "")", file: file, line: line)
        }

        // egress unreachable
        let down = FakeSwitchboard(); down.healthThrows = true
        do { _ = try await manager(env, down).connect(session: "s", room: "room-a", kind: "agy"); XCTFail() }
        catch let e as ConnectRoomError { XCTAssertEqual(e.code, "EGRESS_UNREACHABLE") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "no agent config is written when egress fails")

        // credential refused: written, verification fails, entry removed
        let refuse = FakeSwitchboard(); refuse.mcpStatus = 401
        do { _ = try await manager(env, refuse).connect(session: "s", room: "room-a", kind: "agy"); XCTFail() }
        catch let e as ConnectRoomError { XCTAssertEqual(e.code, "CREDENTIAL_REFUSED") }
        assertUntouched("401 rolled back")

        // room_fetch reports an error (room not granted)
        let ungranted = FakeSwitchboard(); ungranted.roomFetchIsError = true
        do { _ = try await manager(env, ungranted).connect(session: "s", room: "room-a", kind: "agy"); XCTFail() }
        catch let e as ConnectRoomError { XCTAssertEqual(e.code, "VERIFICATION_FAILED"); XCTAssertTrue(e.description.contains("not a member")) }
        assertUntouched("room_fetch error rolled back")

        // unknown room, devin, bad kind, bad session, token file too open
        let ok = FakeSwitchboard()
        let m = manager(env, ok)
        for (session, room, kind, code) in [("s", "nope", "agy", "ROOM_NOT_CONFIGURED"), ("s", "room-a", "devin", "UNSUPPORTED_KIND"),
                                            ("s", "room-a", "vim", "UNSUPPORTED_KIND"), ("Bad Session", "room-a", "agy", "BAD_REQUEST")] {
            do { _ = try await m.connect(session: session, room: room, kind: kind); XCTFail("\(room)/\(kind)") }
            catch let e as ConnectRoomError { XCTAssertEqual(e.code, code, "\(room)/\(kind)") }
        }
        XCTAssertTrue(ok.calls.isEmpty, "refused before any network call")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: env.tokenFile)
        do { _ = try await m.connect(session: "s", room: "room-a", kind: "agy"); XCTFail() }
        catch let e as ConnectRoomError { XCTAssertEqual(e.code, "TOKEN_FILE") }
        assertUntouched("open token file")
    }

    func testSwitchRoomReplacesTheEntryAndSameRoomIsIdempotent() async throws {
        let env = try makeEnv()
        let sb = FakeSwitchboard()
        let m = manager(env, sb)
        _ = try await m.connect(session: "s1", room: "room-a", kind: "agy")
        let callsAfterFirst = sb.calls.count
        let again = try await m.connect(session: "s1", room: "room-a", kind: "agy")
        XCTAssertEqual(again.room, "room-a")
        XCTAssertEqual(sb.calls.count, callsAfterFirst, "the same room again does nothing")

        let switched = try await m.connect(session: "s1", room: "room-b", kind: "agy")
        XCTAssertEqual(switched.room, "room-b")
        let cfg = try XCTUnwrap(read(env, ".gemini/config/mcp_config.json"))
        XCTAssertFalse(cfg.contains("oab-room-room-a"))
        XCTAssertTrue(cfg.contains("oab-room-room-b"))
        XCTAssertNotNil(switched.note, "agy is told its tools arrive with the next session")
    }

    // MARK: HTTP route

    func testRoutesConnectStatusDisconnectAndAreAbsentWithoutAManager() async throws {
        let env = try makeEnv()
        let sb = FakeSwitchboard()
        let server = MCPServer(name: "t", version: "0", tools: [])
        let ep = MCPHTTPEndpoint(server: server, auth: AuthPolicy(allowedLogins: ["a@b"]), connectRoom: manager(env, sb))
        func req(_ method: String, _ path: String, body: JSONValue? = nil, auth: Bool = true) -> HTTPRequest {
            var h = ["content-type": "application/json"]
            if auth { h["tailscale-user-login"] = "a@b"; h["x-forwarded-for"] = "100.1.1.1" }
            return HTTPRequest(method: method, path: path, query: nil, headers: h,
                               body: body.map { try! JSONCoding.encoder.encode($0) } ?? Data())
        }
        func json(_ r: HTTPResponse) -> JSONValue { (try? JSONCoding.decoder.decode(JSONValue.self, from: r.body)) ?? .null }

        let noAuth = await ep.handle(req("GET", "/connect-room", auth: false), remoteIsLoopback: true)
        XCTAssertEqual(noAuth.status, 401)

        let bad = await ep.handle(req("POST", "/connect-room", body: ["session": "s1"]), remoteIsLoopback: true)
        XCTAssertEqual(bad.status, 400)
        XCTAssertEqual(json(bad)["code"]?.stringValue, "BAD_REQUEST")

        let devin = await ep.handle(req("POST", "/connect-room", body: ["session": "s1", "room": "room-a", "kind": "devin"]), remoteIsLoopback: true)
        XCTAssertEqual(devin.status, 400)
        XCTAssertEqual(json(devin)["code"]?.stringValue, "UNSUPPORTED_KIND")

        let ok = await ep.handle(req("POST", "/connect-room", body: ["session": "s1", "room": "room-a", "kind": "opencode"]), remoteIsLoopback: true)
        XCTAssertEqual(ok.status, 200, String(decoding: ok.body, as: UTF8.self))
        XCTAssertEqual(json(ok)["verified"]?.boolValue, true)
        XCTAssertFalse(String(decoding: ok.body, as: UTF8.self).contains(secretToken))

        let list = await ep.handle(req("GET", "/connect-room"), remoteIsLoopback: true)
        XCTAssertEqual(json(list)["connections"]?.arrayValue?.count, 1)

        let gone = await ep.handle(req("DELETE", "/connect-room/s1"), remoteIsLoopback: true)
        XCTAssertEqual(gone.status, 200)
        let missing = await ep.handle(req("DELETE", "/connect-room/s1"), remoteIsLoopback: true)
        XCTAssertEqual(missing.status, 404)
        let deep = await ep.handle(req("DELETE", "/connect-room/a/b"), remoteIsLoopback: true)
        XCTAssertEqual(deep.status, 404)

        let plain = MCPHTTPEndpoint(server: server, auth: AuthPolicy(allowedLogins: ["a@b"]))
        let off = await plain.handle(req("GET", "/connect-room"), remoteIsLoopback: true)
        XCTAssertEqual(off.status, 404, "without a connect-room config the routes do not exist")
    }

    func testFromAllowlistValidationBoundsNormalizationAndAgentConfigs() async throws {
        let env = try makeEnv()
        let sb = FakeSwitchboard()
        let m = manager(env, sb)

        // F3: blank, control-char, overlong (>64), and over-count (>32) entries fail before any network call.
        let badInputs: [[String]] = [
            ["alice", "  "],
            ["\u{2028}"],
            ["\u{2029}"],
            [" \u{2028}\u{2029} "],
            ["\u{0085}alice"],
            ["a,b"],
            ["alice\nbob"],
            ["alice\u{0000}"],
            ["\talice"],
            [String(repeating: "a", count: 65)],
            (1...33).map { "sender-\($0)" },
        ]
        for bad in badInputs {
            do {
                _ = try await m.connect(session: "s1", room: "room-a", kind: "agy", from: bad)
                XCTFail("expected BAD_REQUEST for \(bad)")
            } catch let e as ConnectRoomError {
                XCTAssertEqual(e.code, "BAD_REQUEST")
            }
        }
        XCTAssertTrue(sb.calls.isEmpty)

        // Boundary: 64-char sender and 32 entries are accepted.
        let maxLen = String(repeating: "x", count: 64)
        let boundary = try await m.connect(session: "s-max", room: "room-a", kind: "kiro",
                                           from: [maxLen] + (2...32).map { "u\($0)" })
        XCTAssertEqual(boundary.from?.count, 32)
        XCTAssertEqual(boundary.from?.first, maxLen)

        // Empty array normalizes to nil (unfiltered) and omits `?from=`.
        let emptyStatus = try await m.connect(session: "s-empty", room: "room-a", kind: "kiro", from: [])
        XCTAssertNil(emptyStatus.from)
        let kiroEmptyCfg = try XCTUnwrap(read(env, ".kiro/settings/mcp.json"))
        XCTAssertTrue(kiroEmptyCfg.contains("https://sb.example.ts.net/mcp"))
        XCTAssertFalse(kiroEmptyCfg.contains("?from="))

        // Trimming + deduplication preserving order; MCP URL carries `?from=...`; verify still does not pass `from`.
        let agyStatus = try await m.connect(session: "s-agy", room: "room-a", kind: "agy", from: [" alice ", "bob", "alice"])
        XCTAssertEqual(agyStatus.from, ["alice", "bob"])
        XCTAssertNil(sb.lastRoomFetchArguments()?["from"], "verify probe must not pass `from`")
        let agyCfg = try XCTUnwrap(read(env, ".gemini/config/mcp_config.json"))
        XCTAssertTrue(agyCfg.contains("https://sb.example.ts.net/mcp?from=alice,bob"))

        let kiroStatus = try await m.connect(session: "s-kiro", room: "room-b", kind: "kiro", from: ["carol"])
        XCTAssertEqual(kiroStatus.from, ["carol"])
        let kiroCfg = try XCTUnwrap(read(env, ".kiro/settings/mcp.json"))
        XCTAssertTrue(kiroCfg.contains("https://sb.example.ts.net/mcp?from=carol"))

        // URL encoding and existing query preservation in `ConnectRoomManager.mcpURL(base:from:)`.
        let baseNoQuery = URL(string: "https://sb.example.ts.net/mcp")!
        XCTAssertEqual(ConnectRoomManager.mcpURL(base: baseNoQuery, from: nil).absoluteString,
                       "https://sb.example.ts.net/mcp")
        XCTAssertEqual(ConnectRoomManager.mcpURL(base: baseNoQuery, from: []).absoluteString,
                       "https://sb.example.ts.net/mcp")
        XCTAssertEqual(ConnectRoomManager.mcpURL(base: baseNoQuery, from: ["alice 1", "bob&co"]).absoluteString,
                       "https://sb.example.ts.net/mcp?from=alice%201,bob%26co")
        XCTAssertEqual(ConnectRoomManager.mcpURL(base: baseNoQuery, from: ["a+b"]).absoluteString,
                       "https://sb.example.ts.net/mcp?from=a%2Bb")

        let plusStatus = try await m.connect(session: "s-plus", room: "room-b", kind: "kiro", from: ["a+b"])
        XCTAssertEqual(plusStatus.from, ["a+b"])
        let kiroPlusCfg = try XCTUnwrap(read(env, ".kiro/settings/mcp.json"))
        XCTAssertTrue(kiroPlusCfg.contains("https://sb.example.ts.net/mcp?from=a%2Bb"))
        let baseWithQuery = URL(string: "https://sb.example.ts.net/mcp?x=1")!
        XCTAssertEqual(ConnectRoomManager.mcpURL(base: baseWithQuery, from: ["alice", "bob"]).absoluteString,
                       "https://sb.example.ts.net/mcp?x=1&from=alice,bob")
        let baseWithPlusQuery = URL(string: "https://sb.example.ts.net/mcp?x=a+b")!
        XCTAssertEqual(ConnectRoomManager.mcpURL(base: baseWithPlusQuery, from: ["c+d"]).absoluteString,
                       "https://sb.example.ts.net/mcp?x=a+b&from=c%2Bd")
        let baseWithMultiPlusQuery = URL(string: "https://sb.example.ts.net/mcp?x=a+b&y=1+2")!
        XCTAssertEqual(ConnectRoomManager.mcpURL(base: baseWithMultiPlusQuery, from: ["alice", "b+c"]).absoluteString,
                       "https://sb.example.ts.net/mcp?x=a+b&y=1+2&from=alice,b%2Bc")
    }

    /// Mirrors `openab-sb/src/server.rs` (`parse_from_query` / `parse_list_query`) semantics:
    /// form-decodes `+` as space and `%XX` UTF-8 bytes, splits on `,`, trims using Unicode `White_Space`
    /// (`char::is_whitespace` / `Unicode.Scalar.Properties.isWhitespace`), and drops empty entries.
    private static func switchboardParseFromQuery(_ url: URL) -> [String]? {
        guard let rawQuery = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery else {
            return nil
        }
        func decodeQueryComponent(_ s: String) -> String {
            var bytes: [UInt8] = []
            let raw = Array(s.utf8)
            var i = 0
            while i < raw.count {
                if raw[i] == 0x2B { // +
                    bytes.append(0x20)
                    i += 1
                } else if raw[i] == 0x25, i + 2 < raw.count,
                          let hi = Character(UnicodeScalar(raw[i + 1])).hexDigitValue,
                          let lo = Character(UnicodeScalar(raw[i + 2])).hexDigitValue {
                    bytes.append(UInt8(hi * 16 + lo))
                    i += 3
                } else {
                    bytes.append(raw[i])
                    i += 1
                }
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        func rustTrim(_ s: String) -> String {
            var scalars = s.unicodeScalars[...]
            while let first = scalars.first, first.properties.isWhitespace { scalars = scalars.dropFirst() }
            while let last = scalars.last, last.properties.isWhitespace { scalars = scalars.dropLast() }
            return String(scalars)
        }

        var out: [String] = []
        for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: false) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == "from" else { continue }
            let decoded = decodeQueryComponent(String(parts[1]))
            for item in decoded.split(separator: ",", omittingEmptySubsequences: false) {
                let trimmed = rustTrim(String(item))
                if !trimmed.isEmpty, !out.contains(trimmed) {
                    out.append(trimmed)
                }
            }
        }
        return out.isEmpty ? nil : out
    }

    func testFromTrimMatchesSwitchboardRoundTrip() throws {
        let base = URL(string: "https://sb.example.ts.net/mcp")!

        // 1. All Unicode White_Space scalars (non-control) must be trimmed identically to Rust `str::trim()`,
        //    preventing U+2028/U+2029 (or NBSP/ideographic space) from passing producer validation and then
        //    emptying out on the switchboard (allowlist fail-open).
        let unicodeWhitespaceScalars: [Unicode.Scalar] = [
            "\u{0020}", "\u{00A0}", "\u{1680}",
            "\u{2000}", "\u{2001}", "\u{2002}", "\u{2003}", "\u{2004}", "\u{2005}",
            "\u{2006}", "\u{2007}", "\u{2008}", "\u{2009}", "\u{200A}",
            "\u{2028}", "\u{2029}", "\u{202F}", "\u{205F}", "\u{3000}",
        ]
        for scalar in unicodeWhitespaceScalars {
            XCTAssertThrowsError(
                try ConnectRoomManager.normalizeFrom([String(scalar)]),
                "whitespace-only scalar U+\(String(scalar.value, radix: 16, uppercase: true)) must be rejected"
            ) { err in
                XCTAssertEqual((err as? ConnectRoomError)?.code, "BAD_REQUEST")
            }
        }

        // 2. Leading/trailing U+2028/U+2029 and ASCII/Unicode spaces trim identically and deduplicate.
        let normalized = try XCTUnwrap(ConnectRoomManager.normalizeFrom([
            "\u{2028}alice\u{2029}",
            "\u{00A0}bob\u{3000}",
            " alice ",
            "a+b",
            "bob&co",
            "carol 1",
        ]))
        XCTAssertEqual(normalized, ["alice", "bob", "a+b", "bob&co", "carol 1"])

        // 3. Producer -> URL -> switchboard parser round-trip preserves exact allowlist (never nil/inert).
        let url = ConnectRoomManager.mcpURL(base: base, from: normalized)
        XCTAssertEqual(Self.switchboardParseFromQuery(url), normalized)

        // 4. Internal U+2028/U+2029 (not leading/trailing) is preserved identically by both sides.
        let internalSep = try XCTUnwrap(ConnectRoomManager.normalizeFrom(["alice\u{2028}bob"]))
        XCTAssertEqual(internalSep, ["alice\u{2028}bob"])
        XCTAssertEqual(Self.switchboardParseFromQuery(ConnectRoomManager.mcpURL(base: base, from: internalSep)), internalSep)
    }

    func testRouteFromAllowlistSwitchAndBacklogPreservation() async throws {
        let env = try makeEnv()
        let sb = FakeSwitchboard()
        let server = MCPServer(name: "t", version: "0", tools: [])
        let ep = MCPHTTPEndpoint(server: server, auth: AuthPolicy(allowedLogins: ["a@b"]), connectRoom: manager(env, sb))
        func req(_ method: String, _ path: String, body: JSONValue? = nil) -> HTTPRequest {
            let h = ["content-type": "application/json", "tailscale-user-login": "a@b", "x-forwarded-for": "100.1.1.1"]
            return HTTPRequest(method: method, path: path, query: nil, headers: h,
                               body: body.map { try! JSONCoding.encoder.encode($0) } ?? Data())
        }
        func json(_ r: HTTPResponse) -> JSONValue { (try? JSONCoding.decoder.decode(JSONValue.self, from: r.body)) ?? .null }

        // Invalid `from` shapes return 400 BAD_REQUEST before any network call.
        for badBody: JSONValue in [
            ["session": "s1", "room": "room-a", "kind": "opencode", "from": "alice"],
            ["session": "s1", "room": "room-a", "kind": "opencode", "from": [123]],
            ["session": "s1", "room": "room-a", "kind": "opencode", "from": [""]],
        ] {
            let bad = await ep.handle(req("POST", "/connect-room", body: badBody), remoteIsLoopback: true)
            XCTAssertEqual(bad.status, 400)
            XCTAssertEqual(json(bad)["code"]?.stringValue, "BAD_REQUEST")
        }
        XCTAssertTrue(sb.calls.isEmpty)

        // 1. Unfiltered connect (no `from`): MCP URL has no `?from=`, verify does not pass `from`.
        let unfiltered = await ep.handle(req("POST", "/connect-room",
                                             body: ["session": "s1", "room": "room-a", "kind": "opencode"]),
                                         remoteIsLoopback: true)
        XCTAssertEqual(unfiltered.status, 200)
        XCTAssertNil(json(unfiltered)["from"])
        XCTAssertNil(sb.lastRoomFetchArguments()?["from"])
        let opencodeUnfiltered = try XCTUnwrap(read(env, ".config/opencode/opencode.json"))
        XCTAssertFalse(opencodeUnfiltered.contains("?from="))

        // 2. Allowlisted connect on same session/room/kind: updates persisted status/state and writes `?from=alice,bob`.
        let filtered = await ep.handle(req("POST", "/connect-room",
                                           body: ["session": "s1", "room": "room-a", "kind": "opencode",
                                                  "from": ["alice", "bob"]]),
                                       remoteIsLoopback: true)
        XCTAssertEqual(filtered.status, 200)
        XCTAssertEqual(json(filtered)["from"], .array([.string("alice"), .string("bob")]))
        XCTAssertNil(sb.lastRoomFetchArguments()?["from"])
        let opencodeFiltered = try XCTUnwrap(read(env, ".config/opencode/opencode.json"))
        XCTAssertTrue(opencodeFiltered.contains("https://sb.example.ts.net/mcp?from=alice,bob"))

        // GET /connect-room reports `from`.
        let list = await ep.handle(req("GET", "/connect-room"), remoteIsLoopback: true)
        XCTAssertEqual(json(list)["connections"]?.arrayValue?.first?["from"],
                       .array([.string("alice"), .string("bob")]))

        // Same room, kind, and `from` is idempotent (no extra switchboard calls).
        let callsBeforeIdempotent = sb.calls.count
        let same = await ep.handle(req("POST", "/connect-room",
                                       body: ["session": "s1", "room": "room-a", "kind": "opencode",
                                              "from": ["alice", "bob"]]),
                                   remoteIsLoopback: true)
        XCTAssertEqual(same.status, 200)
        XCTAssertEqual(sb.calls.count, callsBeforeIdempotent)

        // Switching back to unfiltered (`from: []`) clears `from` and restores unfiltered MCP URL.
        let cleared = await ep.handle(req("POST", "/connect-room",
                                          body: ["session": "s1", "room": "room-a", "kind": "opencode", "from": []]),
                                      remoteIsLoopback: true)
        XCTAssertEqual(cleared.status, 200)
        XCTAssertNil(json(cleared)["from"])
        let opencodeCleared = try XCTUnwrap(read(env, ".config/opencode/opencode.json"))
        XCTAssertTrue(opencodeCleared.contains("https://sb.example.ts.net/mcp"))
        XCTAssertFalse(opencodeCleared.contains("?from="))

        // 3. B10 backlog spec: fresh client, 5 messages from non-allowlisted senders, connect with `from: ["alice"]`.
        // Connect succeeds even when filtered result is empty, and verify consumes at most 1 message.
        let b10Env = try makeEnv()
        let b10SB = FakeSwitchboard()
        b10SB.roomMessages = [
            ("eve-1", "m1"), ("eve-2", "m2"), ("eve-3", "m3"), ("eve-4", "m4"), ("eve-5", "m5"),
        ]
        let b10EP = MCPHTTPEndpoint(server: server, auth: AuthPolicy(allowedLogins: ["a@b"]), connectRoom: manager(b10Env, b10SB))
        let b10Connect = await b10EP.handle(req("POST", "/connect-room",
                                                body: ["session": "b10", "room": "room-a", "kind": "opencode",
                                                       "from": ["alice"]]),
                                            remoteIsLoopback: true)
        XCTAssertEqual(b10Connect.status, 200)
        XCTAssertEqual(json(b10Connect)["from"], .array([.string("alice")]))
        XCTAssertEqual(b10SB.cursor, 1, "verify probe must consume at most 1 message, preserving backlog")

        // Unfiltered room_fetch as the same client still receives the remaining 4 backlog messages.
        var fetchReq = URLRequest(url: b10Env.config.switchboardURL.appendingPathComponent("mcp"))
        fetchReq.httpMethod = "POST"
        fetchReq.httpBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 99, "method": "tools/call",
            "params": ["name": "room_fetch", "arguments": ["room": "room-a", "limit": 10]],
        ])
        let (fetchData, _) = try await b10SB.handle(fetchReq)
        let fetchRPC = try JSONSerialization.jsonObject(with: fetchData) as? [String: Any]
        let content = ((fetchRPC?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first
        let text = try XCTUnwrap(content?["text"] as? String)
        let payload = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        let msgs = try XCTUnwrap(payload?["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs.compactMap { $0["from"] as? String }, ["eve-2", "eve-3", "eve-4", "eve-5"])
    }
}
