import Foundation
import XCTest
@testable import InstanceMCPCore

/// Runs `conformance/mcp_http_vectors.json` through `MCPHTTPEndpoint.handle`.
/// The Swift endpoint is the oracle, so every `expect` must hold here. The Rust
/// runner (`poc/reverse-attach-linux/src/http_conformance.rs`) reads the same
/// file and calls `http::mcp_route`, the Rust `/mcp` handler after auth.
final class HTTPConformanceTests: XCTestCase {
    private func load() throws -> JSONValue {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // InstanceMCPCoreTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
        let data = try Data(contentsOf: root.appendingPathComponent("conformance/mcp_http_vectors.json"))
        return try JSONCoding.decoder.decode(JSONValue.self, from: data)
    }

    /// Subset match, same rules as the Rust runner. Unknown keys fail.
    static func matches(_ r: HTTPResponse, _ want: JSONValue) -> Bool {
        guard let w = want.objectValue else { return false }
        let body = try? JSONCoding.decoder.decode(JSONValue.self, from: r.body)
        let sessionHeader = r.headers.contains { $0.0.lowercased() == "mcp-session-id" }
        for (key, value) in w {
            switch key {
            case "status":
                if value.intValue != r.status { return false }
            case "session_header":
                if value.boolValue != sessionHeader { return false }
            case "error":
                if body?["error"]?["code"] != value { return false }
            case "result":
                if value.boolValue != (body?["result"] != nil) { return false }
            case "body_empty":
                if value.boolValue != r.body.isEmpty { return false }
            default:
                return false
            }
        }
        return true
    }

    func testEveryHTTPCaseMatchesTheSwiftOracle() async throws {
        let doc = try load()
        let cases = try XCTUnwrap(doc["cases"]?.arrayValue)
        XCTAssertGreaterThanOrEqual(cases.count, 18)
        for c in cases {
            let name = c["name"]?.stringValue ?? "?"
            // A fresh endpoint per case: sessions carry between steps, never between cases.
            let ep = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: [EchoTool()]),
                                     auth: AuthPolicy(allowedLogins: ["a@b"]))
            var issued: String?
            for (i, step) in try XCTUnwrap(c["steps"]?.arrayValue, name).enumerated() {
                var headers = ["tailscale-user-login": "a@b", "x-forwarded-for": "100.1.1.1"]
                if let ct = step["content_type"]?.stringValue { headers["content-type"] = ct }
                switch step["session"]?.stringValue {
                case "$issued"?: if let s = issued { headers["mcp-session-id"] = s }
                case let s?: headers["mcp-session-id"] = s
                case nil: break
                }
                let req = HTTPRequest(method: try XCTUnwrap(step["method"]?.stringValue, name), path: "/mcp",
                                      query: nil, headers: headers,
                                      body: Data((step["body"]?.stringValue ?? "").utf8))
                let r = await ep.handle(req, remoteIsLoopback: true)
                if let sid = r.headers.first(where: { $0.0.lowercased() == "mcp-session-id" })?.1 { issued = sid }
                let expect = try XCTUnwrap(step["expect"], name)
                XCTAssertTrue(Self.matches(r, expect),
                              "\(name) step \(i): got \(r.status) \(String(decoding: r.body, as: UTF8.self)), want \(expect)")
            }
        }
    }

    func testHTTPEndpointLiveReloadsRotatedTokenFileWithoutRestart() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oab-live-reload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tokenPath = dir.appendingPathComponent("token").path
        let first = try FirstRunSetup.rotateToken(at: tokenPath)

        var logs: [String] = []
        let logLock = NSLock()
        let ep = MCPHTTPEndpoint(
            server: MCPServer(name: "t", version: "0", tools: [EchoTool()]),
            auth: AuthPolicy(bearerToken: first),
            tokenFile: tokenPath,
            log: { msg in logLock.lock(); logs.append(msg); logLock.unlock() }
        )

        let mintWith: (String) -> HTTPRequest = { tok in
            HTTPRequest(method: "POST", path: "/auth/token", query: nil,
                        headers: ["authorization": "Bearer \(tok)"],
                        body: Data())
        }
        let mcpWith: (String) -> HTTPRequest = { tok in
            HTTPRequest(method: "POST", path: "/mcp", query: nil,
                        headers: ["authorization": "Bearer \(tok)", "content-type": "application/json"],
                        body: Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8))
        }

        // Raw bootstrap credential is rejected on /mcp, and exchanged at POST /auth/token.
        let rBootstrapOnMcp = await ep.handle(mcpWith(first), remoteIsLoopback: false)
        XCTAssertEqual(rBootstrapOnMcp.status, 401)
        let mint1 = await ep.handle(mintWith(first), remoteIsLoopback: false)
        XCTAssertEqual(mint1.status, 200)
        let session1 = try XCTUnwrap((try JSONSerialization.jsonObject(with: mint1.body) as? [String: Any])?["token"] as? String)
        let r1 = await ep.handle(mcpWith(session1), remoteIsLoopback: false)
        XCTAssertEqual(r1.status, 200)

        // Ensure mtime/inode advance and rotate via FirstRunSetup.rotateToken.
        usleep(20_000)
        let second = try FirstRunSetup.rotateToken(at: tokenPath)
        XCTAssertNotEqual(first, second)

        // Old bootstrap cannot mint; old session token is revoked by generation bump.
        let mintOldAfterRotate = await ep.handle(mintWith(first), remoteIsLoopback: false)
        XCTAssertEqual(mintOldAfterRotate.status, 401)
        let rOldSessionAfterRotate = await ep.handle(mcpWith(session1), remoteIsLoopback: false)
        XCTAssertEqual(rOldSessionAfterRotate.status, 401)

        let mint2 = await ep.handle(mintWith(second), remoteIsLoopback: false)
        XCTAssertEqual(mint2.status, 200)
        let session2 = try XCTUnwrap((try JSONSerialization.jsonObject(with: mint2.body) as? [String: Any])?["token"] as? String)
        let rNewAfterRotate = await ep.handle(mcpWith(session2), remoteIsLoopback: false)
        XCTAssertEqual(rNewAfterRotate.status, 200)

        // Empty token file retains last known good token.
        usleep(20_000)
        try "  \n".write(toFile: tokenPath, atomically: false, encoding: .utf8)
        let mintEmpty = await ep.handle(mintWith(second), remoteIsLoopback: false)
        XCTAssertEqual(mintEmpty.status, 200)
        let rEmptyFile = await ep.handle(mcpWith(session2), remoteIsLoopback: false)
        XCTAssertEqual(rEmptyFile.status, 200)

        logLock.lock()
        let joined = logs.joined(separator: "\n")
        logLock.unlock()
        XCTAssertFalse(joined.contains(first), "logs must never print tokens")
        XCTAssertFalse(joined.contains(second), "logs must never print tokens")
    }
}
