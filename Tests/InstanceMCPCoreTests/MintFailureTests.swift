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

    private final class MutableReply: @unchecked Sendable {
        private let lock = NSLock()
        private var _status: Int = 500
        private var _body: Data = Data()
        func set(status: Int, body: Data) {
            lock.withLock { _status = status; _body = body }
        }
        func current() -> HTTPResponse {
            lock.withLock { HTTPResponse(status: _status, body: _body) }
        }
    }

    private func postAttach(port: UInt16, lines: Lines = Lines()) async throws -> (HTTPResponse, String) {
        let mgr = AttachManager(server: fullServer(), log: { lines.add($0) })
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@example.com"]), attach: mgr)
        let payload: JSONValue = ["runtime": .string("ws://127.0.0.1:\(port)"), "session": "s",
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
        let reply = MutableReply()
        let stub = try StubHTTPServer { _ in reply.current() }
        defer { stub.stop() }
        let hostile = hostileBody()
        for status in [400, 401, 403, 404, 413, 429, 500, 501, 503] {
            let lines = Lines()
            reply.set(status: status, body: hostile)
            let (r, error) = try await postAttach(port: stub.port, lines: lines)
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
            _ = try await mgr.create(.init(runtime: "ws://127.0.0.1:\(stub.port)", session: "s",
                                           profile: .observe, ttl: 60, secret: nil, adminCredential: credential),
                                     principal: "a@example.com")
            XCTFail("expected mint failure")
        } catch let f as AttachManager.Failure {
            let d = f.description + "\(f)"
            for form in leakForms() { XCTAssertFalse(d.contains(form), "description leaks \(form)") }
            XCTAssertEqual(f.description, "runtime refused to mint (HTTP 401): the runtime refused the admin credential")
        }
    }

    func testRepresentativeHintArmsOverHTTP() async throws {
        // Full status-to-hint table is checked against conformance/reverse_attach_vectors.json in
        // ConformanceVectorTests; drive representative statuses through the stub server here.
        let reply = MutableReply()
        let stub = try StubHTTPServer { _ in reply.current() }
        defer { stub.stop() }
        for status in [401, 429, 501, 503] {
            reply.set(status: status, body: Data("anything".utf8))
            let (r, error) = try await postAttach(port: stub.port)
            XCTAssertEqual(r.status, 502)
            XCTAssertEqual(error, "runtime refused to mint (HTTP \(status)): \(AttachManager.mintHint(status))",
                           "status \(status)")
        }
    }

    func testMalformed2xxResponsesHaveDedicatedMessage() async throws {
        let reply = MutableReply()
        let stub = try StubHTTPServer { _ in reply.current() }
        defer { stub.stop() }

        reply.set(status: 200, body: Data(#"{"secret":"s1","expires_in_secs":60}"#.utf8))
        let (r200, e200) = try await postAttach(port: stub.port)
        XCTAssertEqual(r200.status, 502)
        XCTAssertEqual(e200, "mint response unexpected HTTP 200; expected 201")
        XCTAssertFalse(e200.contains("runtime refused to mint"))

        for badBody in ["{}", "not-json"] {
            reply.set(status: 201, body: Data(badBody.utf8))
            let (r201, e201) = try await postAttach(port: stub.port)
            XCTAssertEqual(r201.status, 502)
            XCTAssertEqual(e201, "mint response was not a valid JSON object with a secret")
            XCTAssertFalse(e201.contains("runtime refused to mint"))
        }
    }

    func testTransportFailureCategoriesHaveFixedMessages() {
        let cases: [(URLError.Code, AttachManager.TransportFailureKind)] = [
            (.timedOut, .timedOut),
            (.cannotFindHost, .dns),
            (.dnsLookupFailed, .dns),
            (.cannotConnectToHost, .unreachable),
            (.appTransportSecurityRequiresSecureConnection, .ats),
            (.serverCertificateUntrusted, .tls),
            (.badURL, .other),
        ]
        var messages: [AttachManager.TransportFailureKind: String] = [:]
        for (code, expected) in cases {
            let kind = AttachManager.TransportFailureKind.classify(URLError(code))
            XCTAssertEqual(kind, expected, "code \(code.rawValue)")
            messages[kind] = kind.message
            XCTAssertFalse(kind.message.isEmpty)
        }
        XCTAssertEqual(messages.count, 6)
        XCTAssertEqual(AttachManager.Failure.mintTransportFailed(.timedOut).description,
                       AttachManager.TransportFailureKind.timedOut.message)
    }

    func testUnreachableRuntimeHasFixedText() async throws {
        let stub = try StubHTTPServer { _ in HTTPResponse(status: 200) }
        let port = stub.port
        stub.stop()
        let (r, error) = try await postAttach(port: port)
        XCTAssertEqual(r.status, 502)
        XCTAssertEqual(error,
                       "could not reach the runtime to mint; check the runtime address and that it is reachable")
    }
}
