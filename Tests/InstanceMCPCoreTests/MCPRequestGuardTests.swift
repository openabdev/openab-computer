import Foundation
import Network
import XCTest
@testable import InstanceMCPCore

/// `/mcp` and `/attach` accept the loopback names on any port (when allowed), the tailnet name bare or on the
/// direct-bind port (8444), and refuse any request that carries Origin. D1 and D2 call the guard directly. D5
/// sends raw bytes to a real listener on a free port, and never uses the production ports.
final class MCPRequestGuardTests: XCTestCase {
    private let tailnet: Set<String> = MCPRequestGuard.loopbackHosts.union(["host.example.ts.net"])
    private let directOnly: Set<String> = ["host.example.ts.net"]

    private func request(host: String?, origin: String? = nil) -> HTTPRequest {
        var headers: [String: String] = [:]
        if let host { headers["host"] = host }
        if let origin { headers["origin"] = origin }
        return HTTPRequest(method: "POST", path: "/mcp", query: nil, headers: headers, body: Data())
    }

    // MARK: D1 Host names

    func testLoopbackAnyPortAndTailnetBareOrOn8444AreAccepted() {
        for host in ["127.0.0.1", "127.0.0.1:9001", "localhost", "LOCALHOST:9002", "localhost.",
                     "host.example.ts.net", "HOST.example.ts.net.", "host.example.ts.net:8444",
                     "host.example.ts.net.:8444"] {
            XCTAssertNil(MCPRequestGuard.rejection(for: request(host: host), allowedHosts: tailnet), host)
        }
    }

    func testDirectBind8444AcceptsTailnetBareOr8444AndRefusesLoopbackOrOtherPorts() {
        for host in ["host.example.ts.net", "HOST.example.ts.net.", "host.example.ts.net:8444",
                     "host.example.ts.net.:8444"] {
            XCTAssertNil(MCPRequestGuard.rejection(for: request(host: host), allowedHosts: directOnly,
                                                   tailnetPort: "8444", allowLoopback: false), host)
        }
        for host in ["127.0.0.1", "127.0.0.1:8444", "localhost", "localhost:8444",
                     "host.example.ts.net:8443", "host.example.ts.net:9002", "evil.test:8444"] {
            let r = MCPRequestGuard.rejection(for: request(host: host), allowedHosts: directOnly,
                                              tailnetPort: "8444", allowLoopback: false)
            XCTAssertEqual(r?.status, 403, host)
        }
    }

    func testAnyOtherHostIsRefusedIncludingAnAttackerDomainAndTheTailnetOnAnotherPort() {
        for host in ["evil.test", "evil.test:9001", "127.0.0.1.evil.test", "localhost.evil.test",
                     "host.example.ts.net.evil.test", "host.example.ts.net:9002", "host.example.ts.net:80",
                     "host.example.ts.net:", "[::1]:9001", "0.0.0.0", ":9001", "  "] {
            let r = MCPRequestGuard.rejection(for: request(host: host), allowedHosts: tailnet)
            XCTAssertEqual(r?.status, 403, host)
        }
    }

    func testAMissingHostIsRefused() {
        let r = MCPRequestGuard.rejection(for: request(host: nil), allowedHosts: tailnet)
        XCTAssertEqual(r?.status, 403)
        XCTAssertEqual(String(decoding: r?.body ?? Data(), as: UTF8.self), "missing Host\n")
    }

    /// Two Host headers are refused by the parser, before the guard runs.
    func testADuplicateHostHeaderIsRefusedByTheParser() {
        let raw = Data("POST /mcp HTTP/1.1\r\nHost: evil.test\r\nHost: 127.0.0.1\r\n\r\n".utf8)
        XCTAssertEqual(HTTPParser.parse(raw), .invalid("duplicate Host header"))
    }

    // MARK: D2 Origin

    func testAnyOriginHeaderIsRefusedEvenWithAGoodHost() {
        for origin in ["https://example.test", "null", ""] {
            let r = MCPRequestGuard.rejection(for: request(host: "127.0.0.1:9001", origin: origin), allowedHosts: tailnet)
            XCTAssertEqual(r?.status, 403, origin)
            XCTAssertEqual(String(decoding: r?.body ?? Data(), as: UTF8.self), "origin not allowed\n", origin)
        }
    }

    func testARequestWithoutOriginAndAGoodHostPasses() {
        XCTAssertNil(MCPRequestGuard.rejection(for: request(host: "localhost:9001"), allowedHosts: tailnet))
    }
}

/// D5: the guard on the wire, through `LoopbackHTTPServer` and a real connection.
final class MCPRequestGuardSocketTests: XCTestCase {
    private var server: LoopbackHTTPServer?
    private let logLines = LineSink()

    override func tearDown() {
        server?.stop()
        server = nil
    }

    private func startServer(attach: AttachManager? = nil, seedHosts: Bool = false, allowLoopback: Bool = true) throws -> UInt16 {
        guard let port = BSDListener.freePort() else { throw XCTSkip("no free port") }
        let endpoint = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: attach)
        let sink = logLines
        let seed = allowLoopback
            ? MCPRequestGuard.loopbackHosts.union(["host.example.ts.net"])
            : ["host.example.ts.net"]
        let s = seedHosts
            ? try LoopbackHTTPServer(host: "127.0.0.1", port: port, endpoint: endpoint, log: { sink.add($0) },
                                     allowedHosts: seed, tailnetPort: "8444", allowLoopbackHosts: allowLoopback)
            : try LoopbackHTTPServer(host: "127.0.0.1", port: port, endpoint: endpoint, log: { sink.add($0) },
                                     tailnetPort: "8444", allowLoopbackHosts: allowLoopback)
        if !seedHosts { s.setAllowedHosts(seed) }
        s.start()
        server = s
        return port
    }

    private func mcpRequest(host: String, origin: String? = nil) -> String {
        let body = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}"#
        var lines = ["POST /mcp HTTP/1.1", "Host: \(host)", "Content-Type: application/json",
                     "Tailscale-User-Login: a@b", "Content-Length: \(body.utf8.count)", "Connection: close"]
        if let origin { lines.append("Origin: \(origin)") }
        return lines.joined(separator: "\r\n") + "\r\n\r\n" + body
    }

    /// Sends one raw request and returns the reply's status code, or -1 when no reply came. The server
    /// closes after each reply (`Connection: close`), so the read ends at EOF.
    private func status(port: UInt16, raw: String) async -> Int {
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let reply = await exchange(conn, raw: Data(raw.utf8))
        conn.cancel()
        guard let reply else {
            XCTFail("no reply on port \(port); the listener log: \(logLines.snapshot)")
            return -1
        }
        let head = String(decoding: reply, as: UTF8.self).components(separatedBy: "\r\n").first ?? ""
        return Int(head.split(separator: " ").dropFirst().first ?? "") ?? -1
    }

    private func exchange(_ conn: NWConnection, raw: Data) async -> Data? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            let once = OnceBox(continuation)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: raw, completion: .contentProcessed { _ in
                        Self.readToEnd(conn, collected: Data()) { once.resume($0) }
                    })
                case .failed, .waiting:
                    once.resume(nil)
                default:
                    break
                }
            }
            conn.start(queue: DispatchQueue.global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { once.resume(nil) }
        }
    }

    private static func readToEnd(_ conn: NWConnection, collected: Data, done: @escaping @Sendable (Data?) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
            var all = collected
            if let data { all.append(data) }
            if isComplete || error != nil {
                done(all.isEmpty ? nil : all)
            } else {
                readToEnd(conn, collected: all, done: done)
            }
        }
    }

    func testTheWireRefusesBadHostAndOriginAndServesGoodHosts() async throws {
        let port = try startServer()
        let loopback = await status(port: port, raw: mcpRequest(host: "127.0.0.1:\(port)"))
        XCTAssertEqual(loopback, 200)
        let tailnet = await status(port: port, raw: mcpRequest(host: "host.example.ts.net:8444"))
        XCTAssertEqual(tailnet, 200)
        let tailnetOtherPort = await status(port: port, raw: mcpRequest(host: "host.example.ts.net:8443"))
        XCTAssertEqual(tailnetOtherPort, 403)
        let attacker = await status(port: port, raw: mcpRequest(host: "evil.test:\(port)"))
        XCTAssertEqual(attacker, 403)
        let suffix = await status(port: port, raw: mcpRequest(host: "127.0.0.1.evil.test"))
        XCTAssertEqual(suffix, 403)
        let withOrigin = await status(port: port, raw: mcpRequest(host: "127.0.0.1:\(port)", origin: "null"))
        XCTAssertEqual(withOrigin, 403)
    }

    func testDirectBindWireRefusesLoopbackAndOriginAndServesTailnet8444() async throws {
        let port = try startServer(seedHosts: true, allowLoopback: false)
        let tailnet = await status(port: port, raw: mcpRequest(host: "host.example.ts.net:8444"))
        XCTAssertEqual(tailnet, 200)
        let bareTailnet = await status(port: port, raw: mcpRequest(host: "host.example.ts.net"))
        XCTAssertEqual(bareTailnet, 200)
        let loopback = await status(port: port, raw: mcpRequest(host: "127.0.0.1:\(port)"))
        XCTAssertEqual(loopback, 403)
        let withOrigin = await status(port: port, raw: mcpRequest(host: "host.example.ts.net:8444", origin: "https://example.test"))
        XCTAssertEqual(withOrigin, 403)
    }

    private func attachRequest(_ method: String, _ path: String, host: String, origin: String? = nil,
                               body: String = "") -> String {
        var lines = ["\(method) \(path) HTTP/1.1", "Host: \(host)", "Content-Type: application/json",
                     "Tailscale-User-Login: a@b", "Content-Length: \(body.utf8.count)", "Connection: close"]
        if let origin { lines.append("Origin: \(origin)") }
        return lines.joined(separator: "\r\n") + "\r\n\r\n" + body
    }

    /// A listener seeded with the tailnet name accepts a tailnet-Host `POST /attach` on its
    /// first request after `start()`, with no `setAllowedHosts` call. `/healthz` is exempt from the Host check for
    /// GET only, as on Linux.
    func testTailnetHostPostAttachIsAcceptedImmediatelyAfterStart() async throws {
        let mgr = AttachManager(server: fullServer(), ownerGate: FakeOwnerGate(.allowed), mint: MintCounter().mint)
        let port = try startServer(attach: mgr, seedHosts: true, allowLoopback: false)
        let body = #"{"runtime":"wss://127.0.0.1:9","session":"s1","profile":"observe","admin_credential":"fake-admin"}"#
        let created = await status(port: port, raw: attachRequest("POST", "/attach", host: "host.example.ts.net:8443", body: body))
        XCTAssertEqual(created, 202)
        let postHealth = await status(port: port, raw: "POST /healthz HTTP/1.1\r\nHost: evil.test\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(postHealth, 403)
    }

    /// POST, GET and DELETE on `/attach`, plus `/attach/{id}/authorize`, are refused on a foreign Host or any Origin
    /// before the handler runs. The same POST with a good Host reaches the handler and creates the grant, and so do
    /// GET and DELETE. `/healthz` stays open to any Host, as before.
    func testAttachRoutesRefuseAForeignHostOrAnyOriginBeforeTheHandler() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mint = MintCounter()
        let mgr = AttachManager(server: fullServer(), ownerGate: gate, mint: mint.mint)
        let port = try startServer(attach: mgr)
        let body = #"{"runtime":"wss://127.0.0.1:9","session":"s1","profile":"observe","admin_credential":"fake-admin"}"#

        let health = await status(port: port, raw: "GET /healthz HTTP/1.1\r\nHost: evil.test\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(health, 200)
        let healthQuery = await status(port: port, raw: "GET /healthz?x=1 HTTP/1.1\r\nHost: evil.test\r\nConnection: close\r\n\r\n")
        XCTAssertEqual(healthQuery, 200)

        let created = await status(port: port, raw: attachRequest("POST", "/attach", host: "127.0.0.1:\(port)", body: body))
        XCTAssertEqual(created, 202)
        let grants = await mgr.list()
        XCTAssertEqual(grants.count, 1)
        let id = try XCTUnwrap(grants.first?.id)
        XCTAssertEqual(mint.count, 1)
        XCTAssertEqual(gate.callCount, 0)

        let refused = [
            attachRequest("POST", "/attach", host: "evil.test:\(port)", body: body),
            attachRequest("POST", "/attach", host: "127.0.0.1:\(port)", origin: "https://example.test", body: body),
            attachRequest("GET", "/attach", host: "evil.test"),
            attachRequest("GET", "/attach/\(id)", host: "127.0.0.1.evil.test"),
            attachRequest("DELETE", "/attach/\(id)", host: "evil.test"),
            attachRequest("DELETE", "/attach/\(id)", host: "127.0.0.1:\(port)", origin: "null"),
            attachRequest("POST", "/attach/\(id)/authorize", host: "evil.test", body: "{}"),
        ]
        for raw in refused {
            let s = await status(port: port, raw: raw)
            XCTAssertEqual(s, 403, raw.components(separatedBy: "\r\n").first ?? "")
        }
        XCTAssertEqual(mint.count, 1, "a refused POST reached the mint")
        XCTAssertEqual(gate.callCount, 0, "a refused POST reached the presence gate")
        let stillThere = await mgr.list().map(\.id)
        XCTAssertEqual(stillThere, [id], "a refused request changed the grants")

        let listed = await status(port: port, raw: attachRequest("GET", "/attach", host: "127.0.0.1:\(port)"))
        XCTAssertEqual(listed, 200)
        let one = await status(port: port, raw: attachRequest("GET", "/attach/\(id)", host: "127.0.0.1:\(port)"))
        XCTAssertEqual(one, 200)
        let deleted = await status(port: port, raw: attachRequest("DELETE", "/attach/\(id)", host: "127.0.0.1:\(port)"))
        XCTAssertEqual(deleted, 204)
        let remaining = await mgr.list()
        XCTAssertEqual(remaining.count, 0)
    }
}

/// Resumes a continuation at most once, whichever of the callbacks fires first.
final class OnceBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T) {
        let next = lock.withLock { () -> CheckedContinuation<T, Never>? in
            let c = continuation
            continuation = nil
            return c
        }
        next?.resume(returning: value)
    }
}

/// Collects the lines a `LoopbackHTTPServer` logs, so a failed socket test can say why.
final class LineSink: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.withLock { lines.append(line) }
    }

    var snapshot: String {
        lock.withLock { lines.joined(separator: " | ") }
    }
}
