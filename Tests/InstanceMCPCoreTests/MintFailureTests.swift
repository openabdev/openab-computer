import Foundation
import XCTest
@testable import InstanceMCPCore

/// #203: a non-2xx answer from the runtime's mint endpoint must never reach the
/// lend caller or a log. Only the status and a fixed per-status hint survive.
/// The hint table mirrors the Linux client (`mint_error_hint`).
final class MintFailureTests: XCTestCase {
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var _all: [String] = []
        func add(_ s: String) { lock.withLock { _all.append(s) } }
        var all: [String] { lock.withLock { _all } }
    }

    private let credential = "Zq9-adminCred&<7>+tail"

    private func leakForms() -> [String] {
        let plain = credential
        let b64 = Data(plain.utf8).base64EncodedString()
        let entities = "Zq9-adminCred&amp;&lt;7&gt;+tail"
        let numeric = plain.unicodeScalars.map { "&#x" + String($0.value, radix: 16) + ";" }.joined()
        return [plain, b64, entities, numeric, "Zq9-adminCred", "WnE5LWFkbWluQ3JlZA"]
    }

    private func hostileBody() -> Data {
        let b64 = Data(credential.utf8).base64EncodedString()
        let numeric = credential.unicodeScalars.map { "&#x" + String($0.value, radix: 16) + ";" }.joined()
        let text = "bad credential: \(credential) b64=\(b64) html=Zq9-adminCred&amp;&lt;7&gt;+tail num=\(numeric)"
        return Data(text.utf8)
    }

    private func lend(status: Int, body: Data, lines: Lines) async throws -> (HTTPResponse, String) {
        let stub = try StubHTTPServer { _ in HTTPResponse(status: status, body: body) }
        defer { stub.stop() }
        let mgr = AttachManager(server: fullServer(), log: { lines.add($0) })
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@example.com"]), attach: mgr)
        let payload: JSONValue = ["runtime": .string("ws://127.0.0.1:\(stub.port)"), "session": "s",
                                  "admin_credential": .string(credential)]
        let r = await ep.handle(
            HTTPRequest(method: "POST", path: "/attach", query: nil,
                        headers: ["content-type": "application/json", "tailscale-user-login": "a@example.com",
                                  "x-forwarded-for": "100.1.1.1"],
                        body: try JSONCoding.encoder.encode(payload)),
            remoteIsLoopback: true)
        let error = decodeJSON(r.body)["error"]?.stringValue ?? ""
        return (r, error)
    }

    func testNon2xxBodyNeverReachesErrorOrLogs() async throws {
        for status in [400, 401, 403, 404, 413, 429, 500, 501, 503] {
            let lines = Lines()
            let (r, error) = try await lend(status: status, body: hostileBody(), lines: lines)
            XCTAssertEqual(r.status, 502, "status \(status)")
            let raw = String(decoding: r.body, as: UTF8.self)
            for form in leakForms() {
                XCTAssertFalse(raw.contains(form), "502 body leaks \(form) for \(status)")
                XCTAssertFalse(error.contains(form), "error leaks \(form) for \(status)")
                for line in lines.all { XCTAssertFalse(line.contains(form), "log leaks \(form) for \(status): \(line)") }
            }
            XCTAssertFalse(error.contains("bad credential"), "status \(status)")
        }
    }

    func testFailureDescriptionNeverCarriesBody() async throws {
        let stub = try StubHTTPServer { _ in HTTPResponse(status: 401, body: self.hostileBody()) }
        defer { stub.stop() }
        let mgr = AttachManager(server: fullServer())
        do {
            _ = try await mgr.create(.init(runtime: URL(string: "ws://127.0.0.1:\(stub.port)")!, session: "s",
                                           profile: .observe, ttl: 60, secret: nil, adminCredential: credential,
                                           runtimeText: "ws://127.0.0.1:\(stub.port)"),
                                     principal: "a@example.com")
            XCTFail("expected mint failure")
        } catch let f as AttachManager.Failure {
            let d = f.description + "\(f)"
            for form in leakForms() { XCTAssertFalse(d.contains(form), "description leaks \(form)") }
            XCTAssertEqual(f.description, "runtime refused to mint (HTTP 401): the runtime refused the admin credential")
        }
    }

    private let table: [(Int, String)] = [
        (401, "runtime refused to mint (HTTP 401): the runtime refused the admin credential"),
        (403, "runtime refused to mint (HTTP 403): the runtime refused the admin credential"),
        (404, "runtime refused to mint (HTTP 404): the runtime has no such session or endpoint; check the runtime address and session"),
        (400, "runtime refused to mint (HTTP 400): the runtime rejected the request; check the session id and the requested lifetime"),
        (429, "runtime refused to mint (HTTP 429): the runtime is rate-limiting admin requests; wait and try again"),
        (413, "runtime refused to mint (HTTP 413): the admin credential is longer than the runtime accepts (1024 bytes); check the configured credential"),
        (503, "runtime refused to mint (HTTP 503): the runtime is busy verifying other admin requests; try again"),
        (501, "runtime refused to mint (HTTP 501): the runtime's tools-attach plane is disabled; set [pty].tools_listen or PTY_TOOLS_LISTEN on the runtime"),
        (500, "runtime refused to mint (HTTP 500): the runtime refused the request"),
        (418, "runtime refused to mint (HTTP 418): the runtime refused the request"),
    ]

    func testEveryHintArmIsExact() async throws {
        for (status, expected) in table {
            let (r, error) = try await lend(status: status, body: Data("anything".utf8), lines: Lines())
            XCTAssertEqual(r.status, 502)
            XCTAssertEqual(error, expected, "status \(status)")
        }
    }

    func testUnreachableRuntimeHasFixedText() async throws {
        let stub = try StubHTTPServer { _ in HTTPResponse(status: 200) }
        let port = stub.port
        stub.stop()
        try await Task.sleep(nanoseconds: 200_000_000)
        let mgr = AttachManager(server: fullServer())
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@example.com"]), attach: mgr)
        let payload: JSONValue = ["runtime": .string("ws://127.0.0.1:\(port)"), "session": "s",
                                  "admin_credential": .string(credential)]
        let r = await ep.handle(
            HTTPRequest(method: "POST", path: "/attach", query: nil,
                        headers: ["content-type": "application/json", "tailscale-user-login": "a@example.com",
                                  "x-forwarded-for": "100.1.1.1"],
                        body: try JSONCoding.encoder.encode(payload)),
            remoteIsLoopback: true)
        XCTAssertEqual(r.status, 502)
        XCTAssertEqual(decodeJSON(r.body)["error"]?.stringValue,
                       "could not reach the runtime to mint; check the runtime address and that it is reachable")
    }
}
