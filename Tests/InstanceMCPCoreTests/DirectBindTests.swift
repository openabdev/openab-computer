import Darwin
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

    private static let whoisJSON = Data(#"{"Node":{"Name":"box.example.ts.net."},"UserProfile":{"LoginName":"User@Example.com"}}"#.utf8)
    private static let initializeBody = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#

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

    /// The live bundle format: the certificate chain, then the key, in one PEM file.
    private func makeBundle(_ pair: (cert: URL, key: URL), name: String) throws -> URL {
        let bundle = dir.appendingPathComponent("\(name).pem")
        try (Data(contentsOf: pair.cert) + Data(contentsOf: pair.key)).write(to: bundle)
        return bundle
    }

    /// A fake `tailscale cert` that copies the given pair to the paths it is given.
    private func fakeCert(from pair: (cert: URL, key: URL)) -> FirstRunSetup.TailscaleCommandRunner {
        return { _, args, _ in
            guard let c = args.firstIndex(of: "--cert-file"), let k = args.firstIndex(of: "--key-file") else {
                return .finished(output: Data(), status: 1)
            }
            try? FileManager.default.removeItem(atPath: args[c + 1])
            try? FileManager.default.removeItem(atPath: args[k + 1])
            try? FileManager.default.copyItem(at: pair.cert, to: URL(fileURLWithPath: args[c + 1]))
            try? FileManager.default.copyItem(at: pair.key, to: URL(fileURLWithPath: args[k + 1]))
            return .finished(output: Data(), status: 0)
        }
    }

    private func anchor(for pair: (cert: URL, key: URL)) throws -> SecCertificate {
        let der = dir.appendingPathComponent("\(UUID().uuidString).der")
        let conv = Process()
        conv.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        conv.arguments = ["x509", "-in", pair.cert.path, "-outform", "der", "-out", der.path]
        conv.standardOutput = FileHandle.nullDevice
        conv.standardError = FileHandle.nullDevice
        try conv.run()
        conv.waitUntilExit()
        return try XCTUnwrap(SecCertificateCreateWithData(nil, try Data(contentsOf: der) as CFData))
    }

    // MARK: - step 1: configuration, address, certificate

    func testDefaultIsOffOnPort8443() {
        let config = DirectBindConfig()
        XCTAssertFalse(config.enabled)
        XCTAssertEqual(config.port, 8443)
    }

    func testOnlyTailnetIPv4IsAccepted() {
        XCTAssertTrue(DirectBindConfig.isTailnetIPv4("100.64.0.7"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("100.128.0.1"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("192.0.2.5"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("0.0.0.0"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("127.0.0.1"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("not an address"))
        XCTAssertEqual(DirectBindConfig.tailnetIPv4(fromCLIOutput: Data("100.64.0.7\n".utf8)), "100.64.0.7")
        XCTAssertNil(DirectBindConfig.tailnetIPv4(fromCLIOutput: Data("192.0.2.5\n".utf8)))
    }

    func testTheBundleIsPrivateAndRenewalWithUnchangedBytesReportsNoChange() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "fixture")
        let target = dir.appendingPathComponent("direct-bind")
        let runner = fakeCert(from: fixture)
        let first = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: runner,
                                                           directory: target, fqdn: "box.example.ts.net")
        XCTAssertTrue(first)
        let dirMode = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int
        XCTAssertEqual(dirMode, 0o700)
        let bundle = target.appendingPathComponent("box.example.ts.net.pem")
        let mode = try FileManager.default.attributesOfItem(atPath: bundle.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("box.example.ts.net.crt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("box.example.ts.net.key").path))
        let second = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: runner,
                                                            directory: target, fqdn: "box.example.ts.net")
        XCTAssertFalse(second, "same bytes must not count as a renewal")
    }

    /// Fault injection: the CLI writes the certificate and then fails before the key exists.
    func testAFailedIssueLeavesTheLiveBundleAlone() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "fixture2")
        let target = dir.appendingPathComponent("direct-bind")
        _ = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: fakeCert(from: fixture),
                                                   directory: target, fqdn: "box.example.ts.net")
        let live = target.appendingPathComponent("box.example.ts.net.pem")
        let liveBefore = try Data(contentsOf: live)
        let partial: FirstRunSetup.TailscaleCommandRunner = { _, args, _ in
            if let c = args.firstIndex(of: "--cert-file") {
                try? FileManager.default.copyItem(at: fixture.cert, to: URL(fileURLWithPath: args[c + 1]))
            }
            return .finished(output: Data(), status: 1)
        }
        XCTAssertThrowsError(try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: partial,
                                                                    directory: target, fqdn: "box.example.ts.net"))
        XCTAssertEqual(try Data(contentsOf: live), liveBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent(".staging/box.example.ts.net.pem").path))
    }

    func testAKeyThatDoesNotMatchTheCertificateIsRefused() throws {
        let good = try makeCertificate(names: "box.example.ts.net", prefix: "pair-a")
        let other = try makeCertificate(names: "box.example.ts.net", prefix: "pair-b")
        let target = dir.appendingPathComponent("direct-bind")
        _ = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: fakeCert(from: good),
                                                   directory: target, fqdn: "box.example.ts.net")
        let live = target.appendingPathComponent("box.example.ts.net.pem")
        let liveBefore = try Data(contentsOf: live)
        XCTAssertThrowsError(try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale",
                                                                    runner: fakeCert(from: (cert: good.cert, key: other.key)),
                                                                    directory: target, fqdn: "box.example.ts.net")) { error in
            XCTAssertEqual(error as? DirectBindCertificate.Failure, .keyMismatch)
        }
        XCTAssertEqual(try Data(contentsOf: live), liveBefore)
    }

    func testIdentityImportsFromTheBundle() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "identity")
        let bundle = try makeBundle(fixture, name: "identity-bundle")
        let identity = try DirectBindCertificate.identity(bundleURL: bundle)
        var cert: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(identity, &cert), errSecSuccess)
        XCTAssertNotNil(cert)
    }

    func testSelfNameComesFromStatusWithoutTheDot() throws {
        let status = Data(#"{"Self":{"DNSName":"Box.Example.org."}}"#.utf8)
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, _, _ in .finished(output: status, status: 0) }
        XCTAssertEqual(try DirectBindCertificate.fqdn(cli: "/fake/tailscale", runner: runner), "box.example.org")
        XCTAssertFalse(DirectBindCertificate.validName("../etc"))
    }

    // MARK: - step 2: WhoIs audit

    func testWhoIsParseAndDecideTable() {
        let id = DirectBindWhoIs.parse(Self.whoisJSON)
        XCTAssertEqual(id, WhoIsIdentity(node: "box", user: "user@example.com", tags: []))
        // A tagged node carries the shared `tagged-devices` profile, which is not a user.
        let tagged = DirectBindWhoIs.parse(Data(#"{"Node":{"Name":"tagged.example.ts.net.","Tags":["tag:x"]},"UserProfile":{"LoginName":"tagged-devices"}}"#.utf8))
        XCTAssertEqual(tagged, WhoIsIdentity(node: "tagged", user: nil, tags: ["tag:x"]))
        XCTAssertNil(DirectBindWhoIs.parse(Data("not json".utf8)))

        let allow: Set<String> = ["user@example.com"]
        XCTAssertTrue(DirectBindWhoIs.decide(nil, allowLogins: allow) == ("deny", "no-whois"))
        XCTAssertTrue(DirectBindWhoIs.decide(id, allowLogins: []) == ("allow", "identity-not-required"))
        XCTAssertTrue(DirectBindWhoIs.decide(nil, allowLogins: []) == ("allow", "identity-not-required"))
        XCTAssertTrue(DirectBindWhoIs.decide(tagged, allowLogins: allow) == ("deny", "tagged-node-no-user"))
        XCTAssertTrue(DirectBindWhoIs.decide(id, allowLogins: allow) == ("allow", "matched"))
        XCTAssertTrue(DirectBindWhoIs.decide(id, allowLogins: ["other@example.org"]) == ("deny", "login-not-in-allow-list"))
        XCTAssertTrue(DirectBindWhoIs.decide(tagged, allowLogins: ["tagged-devices"]) == ("deny", "tagged-node-no-user"))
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

    func testWhoIsFailuresAreCachedForFiveSeconds() async {
        let calls = DirectBindCallCounter()
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, _, _ in
            calls.bump()
            return .finished(output: Data(), status: 1)
        }
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner)
        let now = Date()
        let first = await cache.lookup(ip: "100.64.0.9", now: now)
        XCTAssertNil(first)
        _ = await cache.lookup(ip: "100.64.0.9", now: now.addingTimeInterval(4))
        XCTAssertEqual(calls.value, 1, "a failure within 5 seconds is served from the cache")
        _ = await cache.lookup(ip: "100.64.0.9", now: now.addingTimeInterval(6))
        XCTAssertEqual(calls.value, 2)
    }

    func testWhoIsConcurrentMissesShareOneRunnerCall() async {
        let calls = DirectBindCallCounter()
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, _, _ in
            calls.bump()
            Thread.sleep(forTimeInterval: 0.2)
            return .finished(output: Self.whoisJSON, status: 0)
        }
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner)
        async let a = cache.lookup(ip: "100.64.0.9")
        async let b = cache.lookup(ip: "100.64.0.9")
        async let c = cache.lookup(ip: "100.64.0.9")
        let results = await [a, b, c]
        XCTAssertEqual(calls.value, 1)
        XCTAssertTrue(results.allSatisfy { $0 != nil })
    }

    /// A blocked lookup for one address must not hold the actor: a lookup for another address still completes.
    func testASlowWhoIsLookupDoesNotHoldUpAnotherAddress() {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, args, _ in
            if args[2] == "100.64.0.1" {
                entered.signal()
                _ = release.wait(timeout: .now() + 10)
            }
            return .finished(output: Self.whoisJSON, status: 0)
        }
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner)
        let slow = expectation(description: "slow lookup")
        let fast = expectation(description: "fast lookup")
        Task { _ = await cache.lookup(ip: "100.64.0.1"); slow.fulfill() }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        Task { _ = await cache.lookup(ip: "100.64.0.2"); fast.fulfill() }
        wait(for: [fast], timeout: 5)
        release.signal()
        wait(for: [slow], timeout: 5)
    }

    func testExpiredWhoIsEntriesAreRemovedOnInsert() async {
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, args, _ in
            args[2] == "100.64.0.1"
                ? .finished(output: Self.whoisJSON, status: 0)
                : .finished(output: Data(), status: 1)
        }
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner)
        let now = Date()
        _ = await cache.lookup(ip: "100.64.0.1", now: now)
        _ = await cache.lookup(ip: "100.64.0.2", now: now)
        let before = await cache.entryCount
        XCTAssertEqual(before, 2)
        // The failure for .2 is past its 5 s TTL and goes; the success for .1 is still fresh.
        _ = await cache.lookup(ip: "100.64.0.3", now: now.addingTimeInterval(6))
        let mid = await cache.entryCount
        XCTAssertEqual(mid, 2)
        // Now .1 (61 s old) and .3 (55 s old) are both expired; only the new .4 entry remains.
        _ = await cache.lookup(ip: "100.64.0.4", now: now.addingTimeInterval(61))
        let after = await cache.entryCount
        XCTAssertEqual(after, 1)
    }

    func testAuditQueueDropsAndCountsWhenFull() {
        let queue = DirectBindAuditQueue(limit: 2)
        XCTAssertTrue(queue.tryAcquire())
        XCTAssertTrue(queue.tryAcquire())
        XCTAssertFalse(queue.tryAcquire())
        XCTAssertEqual(queue.dropped, 1)
        queue.release()
        XCTAssertTrue(queue.tryAcquire())
        XCTAssertEqual(queue.dropped, 1)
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
        XCTAssertEqual(line, "direct-bind audit: peer=100.64.0.9:5555 node=box user=user@example.com tags=- would=allow reason=matched served=deny enforced=false")
        XCTAssertEqual(log.entries.first?["event"], .string("direct_bind_whois"))
        XCTAssertEqual(log.entries.first?["enforced"], .bool(false))
        let health = HTTPRequest(method: "GET", path: "/healthz", query: "", headers: [:], body: Data())
        let none = await audit.record(peerIP: "100.64.0.9", peerPort: 5555, request: health)
        XCTAssertNil(none)
        XCTAssertEqual(log.entries.count, 1)
    }

    /// A renewal whose load fails once after the bundle was written is retried on the next run, and an unchanged
    /// bundle that loaded is not loaded again.
    func testRenewalRetriesALoadThatFailedAfterTheBundleWasWritten() throws {
        let pair = try makeCertificate(names: "box.example.ts.net", prefix: "renew-retry")
        let copy = fakeCert(from: pair)
        let runner: FirstRunSetup.TailscaleCommandRunner = { cli, args, timeout in
            if args.first == "status" {
                return .finished(output: Data(#"{"Self":{"DNSName":"box.example.ts.net."}}"#.utf8), status: 0)
            }
            return copy(cli, args, timeout)
        }
        let loads = DirectBindCallCounter()
        let installs = DirectBindCallCounter()
        let renewal = DirectBindRenewal(
            cli: "/fake/tailscale", runner: runner, directory: dir, log: { _ in },
            onIdentity: { _ in installs.bump() },
            loadIdentity: { url in
                loads.bump()
                if loads.value == 1 { throw SimulatedLoadFailure() }
                return try DirectBindCertificate.identity(bundleURL: url)
            })
        var fqdn: String?
        var loaded: Data?
        XCTAssertEqual(renewal.step(fqdn: &fqdn, loaded: &loaded), DirectBindRenewal.retryEvery)
        XCTAssertNil(loaded)
        XCTAssertEqual(installs.value, 0)
        XCTAssertEqual(renewal.step(fqdn: &fqdn, loaded: &loaded), DirectBindRenewal.renewEvery)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(installs.value, 1, "the bundle whose first load failed is loaded on the retry")
        XCTAssertEqual(renewal.step(fqdn: &fqdn, loaded: &loaded), DirectBindRenewal.renewEvery)
        XCTAssertEqual(loads.value, 2, "unchanged bytes after a good load are not loaded again")
        XCTAssertEqual(installs.value, 1)
    }

    // MARK: - TLS listener on loopback

    func testTLSListenerServesHealthOverTheDirectIdentity() async throws {
        let fixture = try makeCertificate(names: "localhost", prefix: "tls")
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "tls-bundle"))
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x"))
        let lines = LogLines()
        let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                            log: { lines.add($0) }, identity: identity)
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { lines.contains("listening") }
        XCTAssertTrue(ready)
        let bound = try XCTUnwrap(server.port)
        XCTAssertNotEqual(bound, 0, "the listener reports its assigned port once ready")

        let reply = try await tlsExchange(port: bound, anchor: try anchor(for: fixture),
                                          raw: "GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), reply)
        XCTAssertTrue(reply.hasSuffix("ok\n"), reply)
    }

    /// Forged identity headers on the direct listener: an allow list with no bearer must still refuse a request that
    /// claims an allowed login, because the listener drops the claim before the policy runs.
    func testForgedTailscaleLoginOnTheDirectListenerIsRefused() async throws {
        let fixture = try makeCertificate(names: "localhost", prefix: "forged")
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "forged-bundle"))
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []),
                                       auth: AuthPolicy(allowedLogins: ["user@example.com"]))
        let lines = LogLines()
        let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                            log: { lines.add($0) }, identity: identity)
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { lines.contains("listening") }
        XCTAssertTrue(ready)
        let bound = try XCTUnwrap(server.port)
        let raw = "POST /mcp HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n"
            + "Tailscale-User-Login: user@example.com\r\nX-Forwarded-For: 127.0.0.1\r\n"
            + "Content-Length: \(Self.initializeBody.utf8.count)\r\nConnection: close\r\n\r\n\(Self.initializeBody)"
        let reply = try await tlsExchange(port: bound, anchor: try anchor(for: fixture), raw: raw)
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 401"), reply)
    }

    /// Port conflict: a plain socket holds the port, so the first bind fails asynchronously. The listener must retry
    /// and serve once the port is free.
    func testBindFailureIsRetriedUntilThePortIsFree() async throws {
        let (blocker, port) = try blockerSocket()
        var blockerOpen = true
        defer { if blockerOpen { Darwin.close(blocker) } }
        let fixture = try makeCertificate(names: "localhost", prefix: "conflict")
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "conflict-bundle"))
        let lines = LogLines()
        let listener = DirectBindListener(address: { "127.0.0.1" }, port: port,
                                          endpoint: MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []),
                                                                    auth: AuthPolicy(bearerToken: "x")),
                                          log: { lines.add($0) }, whois: { _, _, _ in nil }, retryDelay: 0.2)
        listener.install(identity: identity)
        let failed = await waitUntil { lines.contains("bind failed") }
        XCTAssertTrue(failed, "the held port must fail the first bind")
        XCTAssertFalse(lines.contains("listening on the tailnet address"))
        Darwin.close(blocker)
        blockerOpen = false
        let serving = await waitUntil { lines.contains("listening on the tailnet address") }
        XCTAssertTrue(serving, "the retry must bind once the port is free")
        let reply = try await tlsExchange(port: port, anchor: try anchor(for: fixture),
                                          raw: "GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), reply)
    }

    /// Failed renewal: the replacement cannot bind (192.0.2.1 is a documentation address this host does not own), so
    /// the working identity must come back on its own address, and the replacement must take over once the address
    /// works.
    func testAFailedRenewalRollsBackToTheWorkingListenerAndRetries() async throws {
        let first = try makeCertificate(names: "localhost", prefix: "renew-a")
        let second = try makeCertificate(names: "localhost", prefix: "renew-b")
        let firstIdentity = try DirectBindCertificate.identity(bundleURL: try makeBundle(first, name: "renew-a-bundle"))
        let secondIdentity = try DirectBindCertificate.identity(bundleURL: try makeBundle(second, name: "renew-b-bundle"))
        let port = try freePort()
        let good = FlagBox(open: true)
        let lines = LogLines()
        let listener = DirectBindListener(
            address: { good.isOpen ? "127.0.0.1" : "192.0.2.1" },
            port: port,
            endpoint: MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x")),
            log: { lines.add($0) }, whois: { _, _, _ in nil }, retryDelay: 1.0)

        listener.install(identity: firstIdentity)
        let started = await waitUntil { lines.contains("listening on the tailnet address") }
        XCTAssertTrue(started)
        let health = "GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        let before = try await tlsExchange(port: port, anchor: try anchor(for: first), raw: health)
        XCTAssertTrue(before.hasPrefix("HTTP/1.1 200"), before)

        good.close()
        listener.install(identity: secondIdentity)
        let rolledBack = await waitUntil { lines.contains("the working certificate is serving again") }
        XCTAssertTrue(rolledBack, "the failed replacement must roll back")
        XCTAssertTrue(lines.contains("bind failed"))
        let during = try await tlsExchange(port: port, anchor: try anchor(for: first), raw: health)
        XCTAssertTrue(during.hasPrefix("HTTP/1.1 200"), "the working identity must serve again: \(during)")

        good.open()
        let replaced = await waitUntil { lines.contains("renewed certificate is serving") }
        XCTAssertTrue(replaced, "the replacement must take over once it can bind")
        let after = try await tlsExchange(port: port, anchor: try anchor(for: second), raw: health)
        XCTAssertTrue(after.hasPrefix("HTTP/1.1 200"), after)
    }

    /// Plain socket bound to 127.0.0.1 on an ephemeral port, without SO_REUSEPORT. Returns (fd, port).
    private func blockerSocket() throws -> (Int32, UInt16) {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 1) == 0 else {
            Darwin.close(fd)
            throw CocoaError(.fileWriteUnknown)
        }
        var out = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &out) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &len) }
        }
        return (fd, UInt16(bigEndian: out.sin_port))
    }

    /// A port that was free a moment ago.
    private func freePort() throws -> UInt16 {
        let (fd, port) = try blockerSocket()
        Darwin.close(fd)
        return port
    }

    private func waitUntil(_ seconds: Double = 20, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    /// One raw request over TLS with `anchor` as the only trusted certificate. Returns the raw response.
    private func tlsExchange(port: UInt16, anchor: SecCertificate, raw: String) async throws -> String {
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
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(raw.utf8), completion: .contentProcessed { error in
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
private struct SimulatedLoadFailure: Error {}

private final class DirectBindCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

/// Log lines from the listener, readable from the test while the listener runs.
private final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
    func contains(_ fragment: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return lines.contains { $0.contains(fragment) }
    }
}

/// A switch the address closure reads from the listener's queue.
private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool
    init(open: Bool) { self.flag = open }
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    func open() { lock.lock(); flag = true; lock.unlock() }
    func close() { lock.lock(); flag = false; lock.unlock() }
}
