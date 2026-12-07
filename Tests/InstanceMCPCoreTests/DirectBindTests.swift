import Foundation
import Network
import XCTest
@testable import InstanceMCPCore

/// Direct-bind mode (openabdev/openab-computer#257). Certificates come from the system openssl in a temporary
/// directory; no test reads or writes the real Tailscale state or `~/.config/oab-computer`.
final class DirectBindTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("direct-bind-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private static let whoisJSON = Data(#"{"Node":{"Name":"box.example.ts.net.","Tags":["tag:example"]},"UserProfile":{"LoginName":"User@Example.com"}}"#.utf8)

    /// A self-signed certificate and key for `names`, written as PEM into `dir`, through /usr/bin/openssl.
    private func makeCertificate(names: String, prefix: String) throws -> (cert: URL, key: URL) {
        let cert = dir.appendingPathComponent("\(prefix).crt")
        let key = dir.appendingPathComponent("\(prefix).key")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
                       "-keyout", key.path, "-out", cert.path, "-subj", "/CN=\(names)",
                       "-addext", "subjectAltName=\(names == "localhost" ? "DNS:localhost" : "DNS:\(names),DNS:localhost"),IP:127.0.0.1",
                       "-addext", "extendedKeyUsage=serverAuth"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "openssl req")
        return (cert, key)
    }

    /// A fake `tailscale cert` that copies a fixture pair to the paths it is given.
    private func fakeCert(from fixture: (cert: URL, key: URL)) -> FirstRunSetup.TailscaleCommandRunner {
        return { _, args, _ in
            guard let c = args.firstIndex(of: "--cert-file"), let k = args.firstIndex(of: "--key-file") else {
                return .finished(output: Data(), status: 1)
            }
            try? FileManager.default.removeItem(atPath: args[c + 1])
            try? FileManager.default.removeItem(atPath: args[k + 1])
            try? FileManager.default.copyItem(at: fixture.cert, to: URL(fileURLWithPath: args[c + 1]))
            try? FileManager.default.copyItem(at: fixture.key, to: URL(fileURLWithPath: args[k + 1]))
            return .finished(output: Data(), status: 0)
        }
    }

    // MARK: - step 1: configuration, address, certificate

    func testDefaultIsOffOnPort8443() {
        let config = DirectBindConfig()
        XCTAssertFalse(config.enabled)
        XCTAssertEqual(config.port, 8443)
    }

    func testOnlyTailnetIPv4IsAccepted() {
        XCTAssertTrue(DirectBindConfig.isTailnetIPv4("100.64.0.7"))
        XCTAssertTrue(DirectBindConfig.isTailnetIPv4("100.127.255.1"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("100.128.0.1"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("192.168.0.5"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("0.0.0.0"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("127.0.0.1"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("not an address"))
        XCTAssertEqual(DirectBindConfig.tailnetIPv4(fromCLIOutput: Data("100.64.0.7\n".utf8)), "100.64.0.7")
        XCTAssertNil(DirectBindConfig.tailnetIPv4(fromCLIOutput: Data("192.168.0.5\n".utf8)))
    }

    func testFilesArePrivateAndRenewalWithUnchangedBytesReportsNoChange() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "fixture")
        let target = dir.appendingPathComponent("direct-bind")
        let runner = fakeCert(from: fixture)
        let first = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: runner,
                                                           directory: target, fqdn: "box.example.ts.net")
        XCTAssertTrue(first)
        let dirMode = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int
        XCTAssertEqual(dirMode, 0o700)
        for name in ["box.example.ts.net.crt", "box.example.ts.net.key"] {
            let mode = try FileManager.default.attributesOfItem(atPath: target.appendingPathComponent(name).path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600, name)
        }
        let second = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: runner,
                                                            directory: target, fqdn: "box.example.ts.net")
        XCTAssertFalse(second, "same bytes must not count as a renewal")
    }

    func testAFailedIssueLeavesTheLiveFilesAlone() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "fixture2")
        let target = dir.appendingPathComponent("direct-bind")
        _ = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: fakeCert(from: fixture),
                                                   directory: target, fqdn: "box.example.ts.net")
        let liveBefore = try Data(contentsOf: target.appendingPathComponent("box.example.ts.net.crt"))
        let failing: FirstRunSetup.TailscaleCommandRunner = { _, _, _ in .finished(output: Data(), status: 1) }
        XCTAssertThrowsError(try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: failing,
                                                                    directory: target, fqdn: "box.example.ts.net"))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("box.example.ts.net.crt")), liveBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent(".staging/box.example.ts.net.crt").path))
    }

    func testIdentityImportsFromThePemPair() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "identity")
        let identity = try DirectBindCertificate.identity(certURL: fixture.cert, keyURL: fixture.key)
        var cert: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(identity, &cert), errSecSuccess)
        XCTAssertNotNil(cert)
    }

    func testSelfNameComesFromStatusWithoutTheDot() throws {
        let status = Data(#"{"Self":{"DNSName":"Box.Example.ts.net."}}"#.utf8)
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, _, _ in .finished(output: status, status: 0) }
        XCTAssertEqual(try DirectBindCertificate.fqdn(cli: "/fake/tailscale", runner: runner), "box.example.ts.net")
        XCTAssertFalse(DirectBindCertificate.validName("../etc"))
    }

    // MARK: - step 2: WhoIs audit

    func testWhoIsParseAndDecideTable() {
        let id = DirectBindWhoIs.parse(Self.whoisJSON)
        XCTAssertEqual(id, WhoIsIdentity(node: "box", user: "user@example.com", tags: ["tag:example"]))
        let tagged = DirectBindWhoIs.parse(Data(#"{"Node":{"Name":"tagged.example.ts.net.","Tags":["tag:x"]}}"#.utf8))
        XCTAssertNil(tagged?.user)
        XCTAssertNil(DirectBindWhoIs.parse(Data("not json".utf8)))

        let allow: Set<String> = ["user@example.com"]
        XCTAssertTrue(DirectBindWhoIs.decide(nil, allowLogins: allow) == ("deny", "no-whois"))
        XCTAssertTrue(DirectBindWhoIs.decide(id, allowLogins: []) == ("deny", "allow-list-empty"))
        XCTAssertTrue(DirectBindWhoIs.decide(tagged, allowLogins: allow) == ("deny", "tagged-node-no-user"))
        XCTAssertTrue(DirectBindWhoIs.decide(id, allowLogins: allow) == ("allow", "matched"))
        XCTAssertTrue(DirectBindWhoIs.decide(id, allowLogins: ["other@example.org"]) == ("deny", "login-not-in-allow-list"))
    }

    func testWhoIsCacheCallsTheRunnerOnceWithinTheTTL() async {
        let calls = DirectBindCallCounter()
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, args, _ in
            XCTAssertEqual(args.prefix(2), ["whois", "--json"])
            calls.bump()
            return .finished(output: Self.whoisJSON, status: 0)
        }
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner)
        let now = Date()
        let first = await cache.lookup(ip: "100.64.0.9", now: now)
        let second = await cache.lookup(ip: "100.64.0.9", now: now.addingTimeInterval(30))
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second)
        XCTAssertEqual(calls.value, 1)
        _ = await cache.lookup(ip: "100.64.0.9", now: now.addingTimeInterval(61))
        XCTAssertEqual(calls.value, 2)
    }

    func testAuditRecordNamesIdentityAndDecisionAndNeverEnforces() async {
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, _, _ in .finished(output: Self.whoisJSON, status: 0) }
        let log = InMemoryAuditLog()
        let audit = DirectBindAudit(cache: DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner),
                                    allowLogins: ["user@example.com"],
                                    auth: AuthPolicy(bearerToken: "secret-test-token"),
                                    auditLog: log)
        let request = HTTPRequest(method: "POST", path: "/mcp", query: "", headers: [:], body: Data())
        let line = await audit.record(peerIP: "100.64.0.9", peerPort: 5555, request: request)
        XCTAssertEqual(line, "direct-bind audit: peer=100.64.0.9:5555 node=box user=user@example.com tags=tag:example would=allow reason=matched served=deny enforced=false")
        XCTAssertEqual(log.entries.first?["event"], .string("direct_bind_whois"))
        XCTAssertEqual(log.entries.first?["enforced"], .bool(false))
        let health = HTTPRequest(method: "GET", path: "/healthz", query: "", headers: [:], body: Data())
        let none = await audit.record(peerIP: "100.64.0.9", peerPort: 5555, request: health)
        XCTAssertNil(none)
        XCTAssertEqual(log.entries.count, 1)
    }

    // MARK: - TLS listener on loopback

    func testTLSListenerServesHealthOverTheDirectIdentity() async throws {
        let fixture = try makeCertificate(names: "localhost", prefix: "tls")
        let identity = try DirectBindCertificate.identity(certURL: fixture.cert, keyURL: fixture.key)
        let der = dir.appendingPathComponent("tls.der")
        let conv = Process()
        conv.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        conv.arguments = ["x509", "-in", fixture.cert.path, "-outform", "der", "-out", der.path]
        conv.standardOutput = FileHandle.nullDevice
        conv.standardError = FileHandle.nullDevice
        try conv.run()
        conv.waitUntilExit()
        let anchor = try XCTUnwrap(SecCertificateCreateWithData(nil, try Data(contentsOf: der) as CFData))

        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x"))
        let ready = DirectBindCallCounter()
        let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                            log: { message in if message == "listening" { ready.bump() } },
                                            identity: identity)
        server.start()
        defer { server.stop() }
        for _ in 0..<100 where ready.value == 0 {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let bound = try XCTUnwrap(server.port)
        XCTAssertNotEqual(bound, 0, "the listener reports its assigned port once ready")

        let reply = try await tlsGet(port: bound, anchor: anchor, path: "/healthz")
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), reply)
        XCTAssertTrue(reply.hasSuffix("ok\n"), reply)
    }

    /// One request over TLS with `anchor` as the only trusted certificate. Returns the raw response.
    private func tlsGet(port: UInt16, anchor: SecCertificate, path: String) async throws -> String {
        let tls = NWProtocolTLS.Options()
        let secOptions = tls.securityProtocolOptions
        sec_protocol_options_set_tls_server_name(secOptions, "localhost")
        sec_protocol_options_set_verify_block(secOptions, { _, trustRef, complete in
            let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
            SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            complete(SecTrustEvaluateWithError(trust, nil))
        }, DispatchQueue.global())
        let conn = NWConnection(host: NWEndpoint.Host("127.0.0.1"),
                                port: NWEndpoint.Port(rawValue: port)!,
                                using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: cont.resume()
                case .failed(let e): cont.resume(throwing: e)
                case .waiting(let e): cont.resume(throwing: e)
                default: break
                }
            }
            conn.start(queue: DispatchQueue.global())
        }
        let request = "GET \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(request.utf8), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
        var collected = Data()
        while true {
            let (chunk, done): (Data?, Bool) = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let error, !isComplete { cont.resume(throwing: error); return }
                    cont.resume(returning: (data, isComplete))
                }
            }
            if let chunk { collected.append(chunk) }
            if done { break }
        }
        conn.cancel()
        return String(decoding: collected, as: UTF8.self)
    }
}

/// A counter the fake runner can bump from any thread.
private final class DirectBindCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}


