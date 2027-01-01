import Darwin
import Foundation
import Network
import XCTest
@testable import InstanceMCPCore

/// Direct-bind mode (openabdev/openab-computer#257). Certificates come from the system openssl in a temporary
/// directory; no test reads or writes the real Tailscale state or `~/.config/oab-computer`.
final class DirectBindTests: XCTestCase {
    private var dir: URL!

    /// The CLI's output directory for these tests: inside the temporary directory, never `~/.kube`.
    private var cliStage: URL { dir.appendingPathComponent("cli-staging") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("direct-bind-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private static let whoisJSON = Data(#"{"Node":{"Name":"box.example.ts.net."},"UserProfile":{"LoginName":"User@Example.com"}}"#.utf8)
    private static let initializeBody = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#
    private static let health = "GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"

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

    func testDefaultIsOffOnPort8444() {
        let config = DirectBindConfig()
        XCTAssertFalse(config.enabled)
        XCTAssertEqual(config.port, 8444)
    }

    func testOnlyTailnetIPv4IsAccepted() {
        XCTAssertTrue(DirectBindConfig.isTailnetIPv4("100.64.0.7"))
        XCTAssertTrue(DirectBindConfig.isTailnetIPv4("100.127.255.255"), "the top of the range is inside")
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("100.128.0.1"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("192.0.2.5"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("0.0.0.0"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("127.0.0.1"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("not an address"))
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("100.64.0.bad.7"), "a bad component must not be dropped")
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("100.64.0.bad"), "a non-numeric component")
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("100.64..7"), "an empty component")
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("100.64.0.7.1"), "an extra component")
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("+100.64.0.1"), "a sign is not canonical decimal")
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("100.064.0.1"), "a leading zero is not canonical decimal")
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("100.0064.0.1"), "more than three digits")
        XCTAssertTrue(DirectBindConfig.isTailnetIPv4("100.64.0.0"), "zero is a valid octet")
        XCTAssertFalse(DirectBindConfig.isTailnetIPv4("100.128.0.0"), "just past 100.64.0.0/10")
        XCTAssertEqual(DirectBindConfig.tailnetIPv4(fromCLIOutput: Data("100.64.0.7\n".utf8)), "100.64.0.7")
        XCTAssertNil(DirectBindConfig.tailnetIPv4(fromCLIOutput: Data("192.0.2.5\n".utf8)))
    }

    func testTheBundleIsPrivateAndRenewalWithUnchangedBytesReportsNoChange() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "fixture")
        let target = dir.appendingPathComponent("direct-bind")
        let runner = fakeCert(from: fixture)
        let first = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: runner,
                                                           directory: target, fqdn: "box.example.ts.net", cliStaging: cliStage)
        XCTAssertTrue(first)
        let dirMode = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int
        XCTAssertEqual(dirMode, 0o700)
        let bundle = target.appendingPathComponent("box.example.ts.net.pem")
        let mode = try FileManager.default.attributesOfItem(atPath: bundle.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("box.example.ts.net.crt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("box.example.ts.net.key").path))
        let second = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: runner,
                                                            directory: target, fqdn: "box.example.ts.net", cliStaging: cliStage)
        XCTAssertFalse(second, "same bytes must not count as a renewal")
    }

    /// Fault injection: the CLI writes the certificate and then fails before the key exists.
    func testAFailedIssueLeavesTheLiveBundleAlone() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "fixture2")
        let target = dir.appendingPathComponent("direct-bind")
        _ = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: fakeCert(from: fixture),
                                                   directory: target, fqdn: "box.example.ts.net", cliStaging: cliStage)
        let live = target.appendingPathComponent("box.example.ts.net.pem")
        let liveBefore = try Data(contentsOf: live)
        let partial: FirstRunSetup.TailscaleCommandRunner = { _, args, _ in
            if let c = args.firstIndex(of: "--cert-file") {
                try? FileManager.default.copyItem(at: fixture.cert, to: URL(fileURLWithPath: args[c + 1]))
            }
            return .finished(output: Data(), status: 1)
        }
        XCTAssertThrowsError(try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: partial,
                                                                    directory: target, fqdn: "box.example.ts.net", cliStaging: cliStage))
        XCTAssertEqual(try Data(contentsOf: live), liveBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent(".staging/box.example.ts.net.pem").path))
    }

    func testAKeyThatDoesNotMatchTheCertificateIsRefused() throws {
        let good = try makeCertificate(names: "box.example.ts.net", prefix: "pair-a")
        let other = try makeCertificate(names: "box.example.ts.net", prefix: "pair-b")
        let target = dir.appendingPathComponent("direct-bind")
        _ = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: fakeCert(from: good),
                                                   directory: target, fqdn: "box.example.ts.net", cliStaging: cliStage)
        let live = target.appendingPathComponent("box.example.ts.net.pem")
        let liveBefore = try Data(contentsOf: live)
        XCTAssertThrowsError(try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale",
                                                                    runner: fakeCert(from: (cert: good.cert, key: other.key)),
                                                                    directory: target, fqdn: "box.example.ts.net", cliStaging: cliStage)) { error in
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

    /// Startup removes the `identity-*.p12` leftovers of a killed run and nothing else in `.staging/`.
    func testStartupSweepRemovesLeftoverIdentityPKCS12() throws {
        let staging = dir.appendingPathComponent("direct-bind/.staging")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let leftover = staging.appendingPathComponent("identity-\(UUID().uuidString).p12")
        let other = staging.appendingPathComponent("other.txt")
        try Data("key".utf8).write(to: leftover)
        try Data("keep".utf8).write(to: other)
        DirectBindCertificate.sweepStaging(directory: dir.appendingPathComponent("direct-bind"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        // A missing staging directory is not an error.
        DirectBindCertificate.sweepStaging(directory: dir.appendingPathComponent("never-created"))
    }

    /// `--state-dir` moves the bundle and the audit file under the given directory, and nothing is written to the
    /// home directory the defaults would use.
    func testStateDirectoryMovesTheBundleAndTheAudit() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "state-dir")
        let state = dir.appendingPathComponent("state").path
        let home = dir.appendingPathComponent("home").path
        let target = StatePaths.directBindDirectory(stateDirectory: state, home: home)
        XCTAssertEqual(target.path, state + "/direct-bind")
        XCTAssertTrue(try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: fakeCert(from: fixture),
                                                             directory: target, fqdn: "box.example.ts.net", cliStaging: cliStage))
        XCTAssertTrue(FileManager.default.fileExists(atPath: state + "/direct-bind/box.example.ts.net.pem"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/.config/oab-computer/direct-bind"))

        let audit = FileAuditLog(url: StatePaths.auditURL(stateDirectory: state))
        audit.append(.object(["event": .string("test")]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: state + "/audit.jsonl"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home + "/Library/Application Support/oab-computer/audit.jsonl"))
    }

    /// A failed `tailscale cert` run is logged with its exit status and its stderr, not only as the catch-all text.
    func testCLIFailureLogsExitStatusAndStderr() {
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, args, _ in
            if args.first == "status" {
                return .finished(output: Data(#"{"Self":{"DNSName":"box.example.ts.net."}}"#.utf8), status: 0)
            }
            return .finished(output: Data("Error: no certificate for this node\n".utf8), status: 2)
        }
        let lines = LogLines()
        let renewal = DirectBindRenewal(cli: "/fake/tailscale", runner: runner, directory: dir, cliStaging: cliStage,
                                        log: { lines.add($0) }, onIdentity: { _ in })
        var fqdn: String?
        var loaded: Data?
        XCTAssertEqual(renewal.step(fqdn: &fqdn, loaded: &loaded), DirectBindRenewal.retryEvery)
        XCTAssertTrue(lines.contains("certificate not updated: tailscale cert: exit status 2: Error: no certificate for this node"),
                      "\(lines.all)")
    }

    /// The per-run CLI directory is removed when the run ends, on success and on failure.
    func testCLIOutputIsRemovedAfterEachRun() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "cleanup")
        _ = try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: fakeCert(from: fixture),
                                                   directory: dir.appendingPathComponent("direct-bind"),
                                                   fqdn: "box.example.ts.net", cliStaging: cliStage)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cliStage.path), [])
        XCTAssertThrowsError(try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale",
                                                                    runner: { _, _, _ in .finished(output: Data(), status: 1) },
                                                                    directory: dir.appendingPathComponent("direct-bind"),
                                                                    fqdn: "box.example.ts.net", cliStaging: cliStage))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cliStage.path), [])
    }

    /// A killed run leaves its directory behind; the startup sweep removes stale entries older than `maxAge` while
    /// keeping fresh in-flight directories from another daemon intact.
    func testStartupSweepRemovesOnlyStaleCLIOutput() throws {
        let stale = cliStage.appendingPathComponent("stale-run", isDirectory: true)
        let active = cliStage.appendingPathComponent("active-run", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        try Data("key".utf8).write(to: stale.appendingPathComponent("box.example.ts.net.key"))
        try Data("key".utf8).write(to: active.appendingPathComponent("box.example.ts.net.key"))
        let past = Date().addingTimeInterval(-(DirectBindCertificate.cliTimeout * 2 + 10))
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: stale.path)

        let logs = LogLines()
        DirectBindCertificate.sweepCLIStaging(cliStaging: cliStage, log: { logs.add($0) })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cliStage.path), ["active-run"])
        XCTAssertTrue(logs.contains("removed 1 stale entry(ies), 0 failed"))
        DirectBindCertificate.sweepCLIStaging(cliStaging: dir.appendingPathComponent("never-created"))
    }

    /// A symbolic link at the CLI staging path is refused, so nothing is written through it.
    func testSymlinkedCLIStagingIsRefused() throws {
        let fixture = try makeCertificate(names: "box.example.ts.net", prefix: "symlink")
        let elsewhere = dir.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: cliStage, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: fakeCert(from: fixture),
                                                                    directory: dir.appendingPathComponent("direct-bind"),
                                                                    fqdn: "box.example.ts.net", cliStaging: cliStage))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), [])
    }

    /// Long output keeps its last part, where the cause usually is. The timeout and launch failure have their own text.
    func testFailureDescriptionKeepsTailAndCoversTimeoutAndLaunch() throws {
        let long = String(repeating: "a", count: 500) + " END-CAUSE"
        let failing: [(FirstRunSetup.TailscaleRun, String)] = [
            (.finished(output: Data(long.utf8), status: 3), "exit status 3:"),
            (.timeout, "timed out after 60 seconds"),
            (.launchFailed, "could not be started"),
        ]
        for (run, expected) in failing {
            XCTAssertThrowsError(try DirectBindCertificate.issueOrRenew(cli: "/fake/tailscale", runner: { _, _, _ in run },
                                                                        directory: dir.appendingPathComponent("direct-bind"),
                                                                        fqdn: "box.example.ts.net", cliStaging: cliStage)) { error in
                let text = String(describing: error)
                XCTAssertTrue(text.contains(expected), text)
                if case .finished = run { XCTAssertTrue(text.hasSuffix("END-CAUSE"), text) }
            }
        }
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
        XCTAssertTrue(DirectBindWhoIs.decide(id, allowLogins: []) == ("allow", "no-binding"))
        XCTAssertTrue(DirectBindWhoIs.decide(nil, allowLogins: []) == ("allow", "no-binding"))
        XCTAssertTrue(DirectBindWhoIs.decide(tagged, allowLogins: allow) == ("deny", "tagged-node-no-user"))
        XCTAssertTrue(DirectBindWhoIs.decide(id, allowLogins: allow) == ("allow", "user-matched"))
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
        let clock = DirectBindClock(Date())
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner, clock: { clock.now })
        let first = await cache.lookup(ip: "100.64.0.9")
        clock.advance(3)
        let second = await cache.lookup(ip: "100.64.0.9")
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second)
        XCTAssertEqual(calls.value, 1)
        clock.advance(3)
        _ = await cache.lookup(ip: "100.64.0.9")
        XCTAssertEqual(calls.value, 2)
    }

    /// A removed node's login stops being accepted once the 5 s positive TTL expires. The first lookup sees the node;
    /// after it is removed, WhoIs fails, and a lookup past the TTL asks the CLI again and gets no identity.
    func testRemovedNodeLoginIsNotAcceptedAfterTheAuthTTL() async {
        let calls = DirectBindCallCounter()
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, _, _ in
            calls.bump()
            return calls.value == 1 ? .finished(output: Self.whoisJSON, status: 0) : .finished(output: Data(), status: 1)
        }
        let clock = DirectBindClock(Date())
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner, clock: { clock.now })
        let first = await cache.lookup(ip: "100.64.0.9")
        XCTAssertNotNil(first)
        clock.advance(4)
        let within = await cache.lookup(ip: "100.64.0.9")
        XCTAssertNotNil(within, "within the 5 s TTL the cached login is still served")
        XCTAssertEqual(calls.value, 1)
        clock.advance(2)
        let past = await cache.lookup(ip: "100.64.0.9")
        XCTAssertNil(past, "past the 5 s TTL the removed node is no longer accepted")
        XCTAssertEqual(calls.value, 2)
    }

    func testWhoIsFailuresAreCachedForFiveSeconds() async {
        let calls = DirectBindCallCounter()
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, _, _ in
            calls.bump()
            return .finished(output: Data(), status: 1)
        }
        let clock = DirectBindClock(Date())
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner, clock: { clock.now })
        let first = await cache.lookup(ip: "100.64.0.9")
        XCTAssertNil(first)
        clock.advance(4)
        _ = await cache.lookup(ip: "100.64.0.9")
        XCTAssertEqual(calls.value, 1, "a failure within 5 seconds is served from the cache")
        clock.advance(2)
        _ = await cache.lookup(ip: "100.64.0.9")
        XCTAssertEqual(calls.value, 2)
    }

    /// The TTL runs from when the answer arrived. A failed CLI call that takes 2 s is stored at the end of the call,
    /// so it is still a hit 4 s after it was stored, and a miss 6 s after.
    func testWhoIsCacheStoresTheTimeAfterTheLookup() async {
        let calls = DirectBindCallCounter()
        let clock = DirectBindClock(Date(timeIntervalSince1970: 1_000))
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, _, _ in
            calls.bump()
            clock.advance(2)
            return .finished(output: Data(), status: 1)
        }
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner, clock: { clock.now })
        _ = await cache.lookup(ip: "100.64.0.9")
        clock.advance(4)
        _ = await cache.lookup(ip: "100.64.0.9")
        XCTAssertEqual(calls.value, 1, "the failure is 4 s old, inside its 5 s TTL")
        clock.advance(2)
        _ = await cache.lookup(ip: "100.64.0.9")
        XCTAssertEqual(calls.value, 2, "the failure is 6 s old, past its TTL")
    }

    /// A retagged node's old user login stops being accepted once the 5 s positive TTL expires: after the retag, WhoIs
    /// reports a tagged node with no user, so the request is refused.
    func testRetaggedNodeLoginIsNotAcceptedAfterTheAuthTTL() async {
        let calls = DirectBindCallCounter()
        let tagged = Data(#"{"Node":{"Name":"box.example.ts.net.","Tags":["tag:x"]},"UserProfile":{"LoginName":"tagged-devices"}}"#.utf8)
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, _, _ in
            calls.bump()
            return .finished(output: calls.value == 1 ? Self.whoisJSON : tagged, status: 0)
        }
        let clock = DirectBindClock(Date())
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner, clock: { clock.now })
        let before = await cache.lookup(ip: "100.64.0.9")
        XCTAssertEqual(before?.user, "user@example.com")
        clock.advance(6)
        let after = await cache.lookup(ip: "100.64.0.9")
        XCTAssertNil(after?.user, "after the TTL the retagged node has no user, so it is refused")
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
        let clock = DirectBindClock(Date())
        let cache = DirectBindWhoIsCache(cli: "/fake/tailscale", runner: runner, clock: { clock.now })
        _ = await cache.lookup(ip: "100.64.0.1")
        _ = await cache.lookup(ip: "100.64.0.2")
        let before = await cache.entryCount
        XCTAssertEqual(before, 2)
        // The failure for .2 and the success for .1 are both past their 5 s TTL and go; only .3 remains.
        clock.advance(6)
        _ = await cache.lookup(ip: "100.64.0.3")
        let mid = await cache.entryCount
        XCTAssertEqual(mid, 1)
        // Now .3 (6 s old) is expired; only the new .4 entry remains.
        clock.advance(6)
        _ = await cache.lookup(ip: "100.64.0.4")
        let after = await cache.entryCount
        XCTAssertEqual(after, 1)
    }

    func testAuditQueueDropsAndCountsWhenFull() {
        let queue = DirectBindAuditQueue(limit: 2)
        XCTAssertEqual(queue.acquire(), .acquired)
        XCTAssertEqual(queue.acquire(), .acquired)
        XCTAssertEqual(queue.acquire(), .refused(total: 1))
        XCTAssertEqual(queue.dropped, 1)
        queue.release()
        XCTAssertEqual(queue.acquire(), .acquired)
        XCTAssertEqual(queue.dropped, 1)
    }

    /// Refusals that happen at the same time each get their own running total, so no drop record is written twice
    /// or skipped.
    func testDroppedCountsAreNumberedOncePerRefusal() {
        let queue = DirectBindAuditQueue(limit: 0)
        let totals = DirectBindCallCounter()
        let lock = NSLock()
        var seen: [Int] = []
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            if case .refused(let total) = queue.acquire() {
                lock.lock(); seen.append(total); lock.unlock()
                totals.bump()
            }
        }
        XCTAssertEqual(totals.value, 8)
        XCTAssertEqual(seen.sorted(), Array(1...8))
        XCTAssertEqual(queue.dropped, 8)
    }

    func testAuditRecordNamesIdentityAndDecision() async {
        let log = InMemoryAuditLog()
        let audit = DirectBindAudit(allowLogins: ["user@example.com"], auditLog: log)
        let request = HTTPRequest(method: "POST", path: "/mcp", query: "", headers: [:], body: Data())
        let id = DirectBindWhoIs.parse(Self.whoisJSON)
        let line = audit.record(peerIP: "100.64.0.9", peerPort: 5555, request: request, auth: "deny", identity: id)
        XCTAssertEqual(line, "direct-bind audit: peer=100.64.0.9:5555 node=box user=user@example.com tags=- path=/mcp would=allow reason=user-matched match_kind=login auth=deny enforced=true")
        XCTAssertEqual(log.entries.first?["event"], .string("direct_bind_whois"))
        XCTAssertEqual(log.entries.first?["path"], .string("/mcp"))
        XCTAssertEqual(log.entries.first?["match_kind"], .string("login"))
        XCTAssertEqual(log.entries.first?["enforced"], .bool(true))
        let health = HTTPRequest(method: "GET", path: "/healthz", query: "", headers: [:], body: Data())
        let none = audit.record(peerIP: "100.64.0.9", peerPort: 5555, request: health, auth: "allow", identity: id)
        XCTAssertNil(none)
        XCTAssertEqual(log.entries.count, 1)
    }

    func testTagAllowEntryParsing() {
        XCTAssertEqual(TagAllowEntry.parse("tag:computer"), TagAllowEntry(tag: "tag:computer", node: nil))
        XCTAssertEqual(TagAllowEntry.parse("\ntag:computer\n"), TagAllowEntry(tag: "tag:computer", node: nil))
        XCTAssertEqual(TagAllowEntry.parse("TAG:Computer@nExampleNode123"), TagAllowEntry(tag: "tag:computer", node: "nExampleNode123"))
        XCTAssertEqual(TagAllowEntry.parse("tag:computer@workstation"), TagAllowEntry(tag: "tag:computer", node: "workstation"))
        for bad in ["", "computer", "tag:", "tag:computer@", "tag:computer@a@b", "tag:bad name", "tag:computer@bad node"] {
            XCTAssertNil(TagAllowEntry.parse(bad), "expected nil for \(bad)")
        }
    }

    func testMixedTypeAndMalformedTagsNeverDegradeToUserLogin() {
        let mixed = DirectBindWhoIs.parse(Data(#"{"Node":{"Name":"box.example.ts.net.","StableID":" nMixed1 ","Tags":["tag:computer",123]},"UserProfile":{"LoginName":"alice@example.com"}}"#.utf8))
        XCTAssertEqual(mixed, WhoIsIdentity(node: "box", nodeID: "nMixed1", user: nil, tags: ["tag:computer"]))

        let allMalformed = DirectBindWhoIs.parse(Data(#"{"Node":{"Name":"box.example.ts.net.","Tags":[123]},"UserProfile":{"LoginName":"alice@example.com"}}"#.utf8))
        XCTAssertEqual(allMalformed, WhoIsIdentity(node: "box", nodeID: nil, user: nil, tags: []))
    }

    func testTagOnlyValidateAndPairingRedemptionFallback() throws {
        // Tag-only policy (no allowedLogins) passes validate().
        let tagOnly = AuthPolicy(allowedTags: [TagAllowEntry(tag: "tag:computer")], bearerToken: "secret")
        XCTAssertNoThrow(try tagOnly.validate())

        // Programmatically constructed invalid tag entry fails validate().
        let badTag = AuthPolicy(allowedTags: [TagAllowEntry(tag: "computer")], bearerToken: "secret")
        XCTAssertThrowsError(try badTag.validate())

        // Pairing redemption via peerIdentity uses tailnet-node:<node> principal.
        let id = WhoIsIdentity(node: "Workstation", nodeID: "nExampleNode123", user: nil, tags: ["tag:computer"])
        XCTAssertEqual(tagOnly.decide(headers: [:], remoteIsLoopback: false, direct: true,
                                      peerIdentity: id, isPairingRedemption: true),
                       .allow(principal: "tailnet-node:workstation"))

        // Empty-node peerIdentity falls back to valid peerNode.
        let emptyNodeID = WhoIsIdentity(node: "", nodeID: "nExampleNode123", user: nil, tags: ["tag:computer"])
        XCTAssertEqual(tagOnly.decide(headers: [:], remoteIsLoopback: false, direct: true,
                                      peerNode: "fallback-node", peerIdentity: emptyNodeID, isPairingRedemption: true),
                       .allow(principal: "tailnet-node:fallback-node"))
        XCTAssertEqual(tagOnly.decide(headers: [:], remoteIsLoopback: false, direct: true,
                                      peerNode: nil, peerIdentity: emptyNodeID, isPairingRedemption: true),
                       .forbidden(reason: "pairing code redemption requires a verified direct tailnet connection"))
    }

    func testTagAllowListMatchMatrixAndAuditFields() {
        let user = DirectBindWhoIs.parse(Data(#"{"Node":{"Name":"laptop.example.ts.net.","StableID":"nUser1","Tags":[]},"UserProfile":{"LoginName":"alice@example.com"}}"#.utf8))!
        let computerA = DirectBindWhoIs.parse(Data(#"{"Node":{"Name":"workstation.example.ts.net.","StableID":"nExampleNode123","Tags":["tag:computer"]},"UserProfile":{"LoginName":"tagged-devices"}}"#.utf8))!
        let computerB = DirectBindWhoIs.parse(Data(#"{"Node":{"Name":"other-box.example.ts.net.","StableID":"nOtherNode456","Tags":["tag:computer"]},"UserProfile":{"LoginName":"tagged-devices"}}"#.utf8))!
        let computerC = DirectBindWhoIs.parse(Data(#"{"Node":{"Name":"third-box.example.ts.net.","StableID":"nThirdNode789","Tags":["tag:computer"]},"UserProfile":{"LoginName":"tagged-devices"}}"#.utf8))!
        let multiTag = DirectBindWhoIs.parse(Data(#"{"Node":{"Name":"multi.example.ts.net.","StableID":"nMulti1","Tags":["tag:computer","tag:agent"]},"UserProfile":{"LoginName":"tagged-devices"}}"#.utf8))!
        let unrelatedTag = DirectBindWhoIs.parse(Data(#"{"Node":{"Name":"bot.example.ts.net.","StableID":"nBot789","Tags":["tag:other"]},"UserProfile":{"LoginName":"tagged-devices"}}"#.utf8))!
        let noUserNoTags = WhoIsIdentity(node: "anon", nodeID: "nAnon", user: nil, tags: [])

        let allowLogins: Set<String> = ["alice@example.com"]
        let unboundTag = [TagAllowEntry(tag: "tag:computer")]
        let boundByID = [TagAllowEntry(tag: "tag:computer", node: "nExampleNode123")]
        let boundByName = [TagAllowEntry(tag: "tag:computer", node: "Workstation")]
        let twoBindings = [TagAllowEntry(tag: "tag:computer", node: "nExampleNode123"), TagAllowEntry(tag: "tag:computer", node: "nOtherNode456")]
        let overlap = [TagAllowEntry(tag: "tag:computer"), TagAllowEntry(tag: "tag:computer", node: "nExampleNode123")]
        let mixedMultiTag = [TagAllowEntry(tag: "tag:computer", node: "nExampleNode123"), TagAllowEntry(tag: "tag:agent")]

        // Login entry match
        XCTAssertEqual(DirectBindWhoIs.evaluate(user, allowLogins: allowLogins, allowTags: unboundTag),
                       .init(decision: "allow", reason: "user-matched", matchKind: "login"))
        // Unbound tag match (tagged-node-no-user must NOT fire)
        XCTAssertEqual(DirectBindWhoIs.evaluate(computerA, allowLogins: allowLogins, allowTags: unboundTag),
                       .init(decision: "allow", reason: "tag-matched", matchKind: "tag", matchedTag: "tag:computer"))
        // Node-bound tag match by node ID
        XCTAssertEqual(DirectBindWhoIs.evaluate(computerA, allowLogins: allowLogins, allowTags: boundByID),
                       .init(decision: "allow", reason: "tag-node-matched", matchKind: "tag+node", matchedTag: "tag:computer", matchedNode: "nExampleNode123"))
        // Node-bound tag match by node name (case-insensitive)
        XCTAssertEqual(DirectBindWhoIs.evaluate(computerA, allowLogins: allowLogins, allowTags: boundByName),
                       .init(decision: "allow", reason: "tag-node-matched", matchKind: "tag+node", matchedTag: "tag:computer", matchedNode: "Workstation"))
        // Node-bound mismatch
        XCTAssertEqual(DirectBindWhoIs.evaluate(computerB, allowLogins: allowLogins, allowTags: boundByID),
                       .init(decision: "deny", reason: "tag-node-mismatch"))
        // Two bindings for the same tag: nodeB allowed, nodeC tag-node-mismatch
        XCTAssertEqual(DirectBindWhoIs.evaluate(computerB, allowLogins: allowLogins, allowTags: twoBindings),
                       .init(decision: "allow", reason: "tag-node-matched", matchKind: "tag+node", matchedTag: "tag:computer", matchedNode: "nOtherNode456"))
        XCTAssertEqual(DirectBindWhoIs.evaluate(computerC, allowLogins: allowLogins, allowTags: twoBindings),
                       .init(decision: "deny", reason: "tag-node-mismatch"))
        // Pure either-match overlap: nodeB matches unbound tag:computer -> allowed; nodeA reports more-specific tag+node match
        XCTAssertEqual(DirectBindWhoIs.evaluate(computerB, allowLogins: allowLogins, allowTags: overlap),
                       .init(decision: "allow", reason: "tag-matched", matchKind: "tag", matchedTag: "tag:computer"))
        XCTAssertEqual(DirectBindWhoIs.evaluate(computerA, allowLogins: allowLogins, allowTags: overlap),
                       .init(decision: "allow", reason: "tag-node-matched", matchKind: "tag+node", matchedTag: "tag:computer", matchedNode: "nExampleNode123"))
        // Multi-tag caller: tag:computer bound-mismatches, tag:agent matches unbound -> allowed under either-match
        XCTAssertEqual(DirectBindWhoIs.evaluate(multiTag, allowLogins: allowLogins, allowTags: mixedMultiTag),
                       .init(decision: "allow", reason: "tag-matched", matchKind: "tag", matchedTag: "tag:agent"))
        // Unrelated tag deny
        XCTAssertEqual(DirectBindWhoIs.evaluate(unrelatedTag, allowLogins: allowLogins, allowTags: unboundTag),
                       .init(decision: "deny", reason: "tag-not-in-allow-list"))
        // No identity (nil) deny
        XCTAssertEqual(DirectBindWhoIs.evaluate(nil, allowLogins: allowLogins, allowTags: unboundTag),
                       .init(decision: "deny", reason: "no-whois"))
        // Legacy no-user / no-tag-rules deny
        XCTAssertEqual(DirectBindWhoIs.evaluate(noUserNoTags, allowLogins: allowLogins, allowTags: unboundTag),
                       .init(decision: "deny", reason: "tagged-node-no-user"))
        XCTAssertEqual(DirectBindWhoIs.evaluate(computerA, allowLogins: allowLogins, allowTags: []),
                       .init(decision: "deny", reason: "tagged-node-no-user"))

        // AuthPolicy direct-bind integration
        let policy = AuthPolicy(allowedLogins: allowLogins, allowedTags: boundByID, bearerToken: "secret")
        let headers = ["authorization": "Bearer secret"]
        XCTAssertEqual(policy.decide(headers: headers, remoteIsLoopback: false, direct: true, peerIdentity: user),
                       .allow(principal: "alice@example.com"))
        XCTAssertEqual(policy.decide(headers: headers, remoteIsLoopback: false, direct: true, peerIdentity: computerA),
                       .allow(principal: "tailnet-node:workstation"))
        XCTAssertEqual(policy.decide(headers: headers, remoteIsLoopback: false, direct: true, peerIdentity: computerB),
                       .forbidden(reason: "tag-node-mismatch"))
        XCTAssertEqual(policy.decide(headers: headers, remoteIsLoopback: false, direct: true, peerIdentity: unrelatedTag),
                       .forbidden(reason: "tag-not-in-allow-list"))

        // Audit record fields on allow (tag / tag+node) and all deny paths
        let log = InMemoryAuditLog()
        let req = HTTPRequest(method: "POST", path: "/auth/token", query: "", headers: [:], body: Data())
        let auditUnbound = DirectBindAudit(allowLogins: allowLogins, allowTags: unboundTag, auditLog: log)
        let lineTag = auditUnbound.record(peerIP: "100.64.0.1", peerPort: 2222, request: req, auth: "allow", identity: computerA)
        XCTAssertTrue(lineTag?.contains("reason=tag-matched match_kind=tag matched_tag=tag:computer") == true)
        XCTAssertEqual(log.entries[0]["match_kind"], .string("tag"))
        XCTAssertEqual(log.entries[0]["matched_tag"], .string("tag:computer"))
        XCTAssertEqual(log.entries[0]["matched_node"], .null)

        let auditBound = DirectBindAudit(allowLogins: allowLogins, allowTags: boundByID, auditLog: log)
        let lineTagNode = auditBound.record(peerIP: "100.64.0.2", peerPort: 3333, request: req, auth: "allow", identity: computerA)
        XCTAssertTrue(lineTagNode?.contains("reason=tag-node-matched match_kind=tag+node matched_tag=tag:computer matched_node=nExampleNode123") == true)
        XCTAssertEqual(log.entries[1]["match_kind"], .string("tag+node"))
        XCTAssertEqual(log.entries[1]["matched_tag"], .string("tag:computer"))
        XCTAssertEqual(log.entries[1]["matched_node"], .string("nExampleNode123"))

        let lineDenyMismatch = auditBound.record(peerIP: "100.64.0.3", peerPort: 4444, request: req, auth: "deny", identity: computerB)
        XCTAssertTrue(lineDenyMismatch?.contains("reason=tag-node-mismatch") == true)
        XCTAssertFalse(lineDenyMismatch?.contains("match_kind=") == true)
        XCTAssertEqual(log.entries[2]["reason"], .string("tag-node-mismatch"))
        XCTAssertEqual(log.entries[2]["match_kind"], .null)

        let lineDenyUnrelated = auditUnbound.record(peerIP: "100.64.0.4", peerPort: 5555, request: req, auth: "deny", identity: unrelatedTag)
        XCTAssertTrue(lineDenyUnrelated?.contains("reason=tag-not-in-allow-list") == true)
        XCTAssertEqual(log.entries[3]["reason"], .string("tag-not-in-allow-list"))
        XCTAssertEqual(log.entries[3]["match_kind"], .null)

        let lineDenyNoUser = auditUnbound.record(peerIP: "100.64.0.5", peerPort: 6666, request: req, auth: "deny", identity: noUserNoTags)
        XCTAssertTrue(lineDenyNoUser?.contains("reason=tagged-node-no-user") == true)
        XCTAssertEqual(log.entries[4]["reason"], .string("tagged-node-no-user"))
        XCTAssertEqual(log.entries[4]["match_kind"], .null)

        let lineDenyNoWhoIs = auditUnbound.record(peerIP: "100.64.0.6", peerPort: 7777, request: req, auth: "deny", identity: nil)
        XCTAssertTrue(lineDenyNoWhoIs?.contains("reason=no-whois") == true)
        XCTAssertEqual(log.entries[5]["reason"], .string("no-whois"))
        XCTAssertEqual(log.entries[5]["match_kind"], .null)
    }

    /// Each drop that reaches a power of two (1, 2, 4, 8) writes one drop record with the running total. Other totals
    /// write nothing.
    func testDropRecordIsWrittenAtEachPowerOfTwo() {
        let log = InMemoryAuditLog()
        let lines = LogLines()
        let audit = DirectBindAudit(allowLogins: [], auditLog: log, log: { lines.add($0) })
        for n in 1...9 { audit.recordDrop(dropped: n) }
        let dropped = log.entries
            .filter { $0["event"] == .string("direct_bind_audit_dropped") }
            .compactMap { $0["dropped"]?.intValue }
        XCTAssertEqual(dropped, [1, 2, 4, 8])
        XCTAssertEqual(lines.count(of: "line dropped, audit queue full"), 4)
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
        let fqdnCallbacks = DirectBindCallCounter()
        let renewal = DirectBindRenewal(
            cli: "/fake/tailscale", runner: runner, directory: dir, cliStaging: cliStage, log: { _ in },
            onIdentity: { _ in installs.bump() },
            onFQDN: { _ in fqdnCallbacks.bump() },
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
        XCTAssertEqual(fqdnCallbacks.value, 0, "onFQDN must not fire before identity load succeeds")
        XCTAssertEqual(renewal.step(fqdn: &fqdn, loaded: &loaded), DirectBindRenewal.renewEvery)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(installs.value, 1, "the bundle whose first load failed is loaded on the retry")
        XCTAssertEqual(fqdnCallbacks.value, 1, "onFQDN fires once identity load succeeds")
        XCTAssertEqual(renewal.step(fqdn: &fqdn, loaded: &loaded), DirectBindRenewal.renewEvery)
        XCTAssertEqual(loads.value, 2, "unchanged bytes after a good load are not loaded again")
        XCTAssertEqual(installs.value, 1)
        XCTAssertEqual(fqdnCallbacks.value, 1)
    }

    /// The node name is read on every step. A change is logged, and the new name gets its own certificate.
    func testNameChangeIsLoggedAndReissued() throws {
        let pair = try makeCertificate(names: "localhost", prefix: "rename")
        let copy = fakeCert(from: pair)
        let statuses = DirectBindCallCounter()
        let runner: FirstRunSetup.TailscaleCommandRunner = { cli, args, timeout in
            if args.first == "status" {
                let name = statuses.value == 0 ? "first.example.ts.net" : "second.example.ts.net"
                statuses.bump()
                return .finished(output: Data(#"{"Self":{"DNSName":"\#(name)."}}"#.utf8), status: 0)
            }
            return copy(cli, args, timeout)
        }
        let lines = LogLines()
        let renewal = DirectBindRenewal(cli: "/fake/tailscale", runner: runner, directory: dir, cliStaging: cliStage,
                                        log: { lines.add($0) }, onIdentity: { _ in })
        var fqdn: String?
        var loaded: Data?
        _ = renewal.step(fqdn: &fqdn, loaded: &loaded)
        _ = renewal.step(fqdn: &fqdn, loaded: &loaded)
        XCTAssertTrue(lines.contains("certificate name changed first.example.ts.net -> second.example.ts.net"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("first.example.ts.net.pem").path),
                       "the retired name bundle is removed once the new identity loads")
        XCTAssertEqual(lines.count(of: "certificate name changed"), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("second.example.ts.net.pem").path))
        XCTAssertEqual(fqdn, "second.example.ts.net")
    }

    /// The tailnet address is read on its own schedule. A certificate step that keeps failing does not stop the reads,
    /// and the reads do not run the certificate step: the CLI is asked for `status` once, by the first step.
    func testAddressReadsContinueWhileTheCertificateStepFails() async throws {
        let statusCalls = DirectBindCallCounter()
        let runner: FirstRunSetup.TailscaleCommandRunner = { _, args, _ in
            if args.first == "status" { statusCalls.bump() }
            return .finished(output: Data(), status: 1)
        }
        let ticks = DirectBindCallCounter()
        let renewal = DirectBindRenewal(cli: "/fake/tailscale", runner: runner, directory: dir, cliStaging: cliStage, log: { _ in },
                                        onIdentity: { _ in }, onTick: { ticks.bump() }, addressEvery: 0.02)
        renewal.start()
        let certFailed = await waitUntil(10) { statusCalls.value >= 1 }
        guard certFailed else {
            renewal.stop()
            XCTFail("expected the certificate step to run at least once")
            return
        }
        let baseTicks = ticks.value
        let tickedAfterFailure = await waitUntil(10) { ticks.value >= baseTicks + 15 }
        renewal.stop()
        XCTAssertTrue(tickedAfterFailure, "expected at least 15 address-read ticks after the certificate step failed (base=\(baseTicks), final=\(ticks.value))")
        XCTAssertGreaterThanOrEqual(ticks.value - baseTicks, 15)
        XCTAssertEqual(statusCalls.value, 1, "the certificate step runs once; its retry is ten minutes away")
    }

    /// A bundle of a name retired across a restart is swept by the next step. The live bundle is kept.
    func testRetiredBundleLeftByARestartIsSwept() throws {
        let pair = try makeCertificate(names: "box.example.ts.net", prefix: "sweep")
        let copy = fakeCert(from: pair)
        let runner: FirstRunSetup.TailscaleCommandRunner = { cli, args, timeout in
            if args.first == "status" {
                return .finished(output: Data(#"{"Self":{"DNSName":"box.example.ts.net."}}"#.utf8), status: 0)
            }
            return copy(cli, args, timeout)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stale = dir.appendingPathComponent("old.example.ts.net.pem")
        try Data("stale".utf8).write(to: stale)
        let renewal = DirectBindRenewal(cli: "/fake/tailscale", runner: runner, directory: dir, cliStaging: cliStage,
                                        log: { _ in }, onIdentity: { _ in })
        var fqdn: String?
        var loaded: Data?
        _ = renewal.step(fqdn: &fqdn, loaded: &loaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("box.example.ts.net.pem").path))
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
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 403"), reply)
    }

    /// The direct listener as the app wires it with `--allow-login` and `--token`: the login for each peer comes from
    /// `identify` (`tailscale whois`), and the client's own identity headers are dropped.
    private func verifiedDirectListener(prefix: String, login: String?) async throws -> (LoopbackHTTPServer, UInt16, (cert: URL, key: URL)) {
        let fixture = try makeCertificate(names: "localhost", prefix: prefix)
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "\(prefix)-bundle"))
        let lines = LogLines()
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []),
                                       auth: AuthPolicy(allowedLogins: ["user@example.com"], bearerToken: "x"),
                                       log: { lines.add($0) })
        let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                            log: { lines.add($0) }, identity: identity,
                                            identify: { _ in login.map { WhoIsIdentity(node: "box", user: $0, tags: []) } })
        server.start()
        let ready = await waitUntil { lines.contains("listening") }
        XCTAssertTrue(ready)
        return (server, try XCTUnwrap(server.port), fixture)
    }

    /// A valid bearer and an allowed WhoIs login pass on the direct listener.
    func testValidBearerAndAllowedLoginPassOnTheDirectListener() async throws {
        let (server, port, fixture) = try await verifiedDirectListener(prefix: "login-ok", login: "user@example.com")
        defer { server.stop() }
        let anc = try anchor(for: fixture)
        let session = try await mintSessionToken(port: port, anchor: anc, bootstrap: "x")
        let reply = try await tlsExchange(port: port, anchor: anc, raw: Self.mcpRaw(bearer: session))
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), reply)
    }

    /// A valid bearer with a WhoIs login that is not on the allow list is refused with 403.
    func testValidBearerAndDisallowedLoginAreRefusedOnTheDirectListener() async throws {
        let (server, port, fixture) = try await verifiedDirectListener(prefix: "login-bad", login: "evil@example.com")
        defer { server.stop() }
        let reply = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.authTokenRaw(bearer: "x"))
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 403"), reply)
    }

    /// A client that sends an allowed `Tailscale-User-Login` header with a valid bearer gets no credit for it on the
    /// direct listener: the header is dropped, and WhoIs reports no login for this peer, so the request is refused.
    func testClientSuppliedLoginHeaderIsIgnoredOnTheDirectListener() async throws {
        let (server, port, fixture) = try await verifiedDirectListener(prefix: "spoof", login: nil)
        defer { server.stop() }
        let raw = Self.authTokenRaw(bearer: "x").replacingOccurrences(
            of: "Content-Length:", with: "Tailscale-User-Login: user@example.com\r\nContent-Length:")
        let reply = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: raw)
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 403"), reply)
    }

    /// An invalid bearer is refused even when the WhoIs login is allowed.
    func testInvalidBearerIsRefusedOnTheDirectListener() async throws {
        let (server, port, fixture) = try await verifiedDirectListener(prefix: "bearer-bad", login: "user@example.com")
        defer { server.stop() }
        let reply = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.mcpRaw(bearer: "wrong"))
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 401"), reply)
    }

    /// A valid bearer with no WhoIs login (lookup failed, or a tagged node) is refused with 403 (`no-whois` / `tagged-node-no-user`).
    func testMissingLoginIsRefusedOnTheDirectListener() async throws {
        let (server, port, fixture) = try await verifiedDirectListener(prefix: "login-none", login: nil)
        defer { server.stop() }
        let reply = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.authTokenRaw(bearer: "x"))
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 403"), reply)
    }

    /// Tagged-node peers (WhoIs resolves a node with no user login) never silently drop after TLS:
    /// with --allow-login, /healthz is 200 (unaudited), unknown path is 404 (audited), /mcp valid bearer is 403
    /// (`tagged-node-no-user`) with daemon log + audit (`node`, `peer`, `path`, `reason`), and wrong bearer is 401.
    func testTaggedNodeWithNoLoginGetsHTTPResponsesAndAuditWithAllowLogin() async throws {
        let fixture = try makeCertificate(names: "localhost", prefix: "tagged-allow")
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "tagged-allow-bundle"))
        let lines = LogLines()
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []),
                                       auth: AuthPolicy(allowedLogins: ["user@example.com"], bearerToken: "x"),
                                       log: { lines.add($0) })
        let auditLog = InMemoryAuditLog()
        let audit = DirectBindAudit(allowLogins: ["user@example.com"], auditLog: auditLog, log: { lines.add($0) })
        let tagged = WhoIsIdentity(node: "tagged-box", user: nil, tags: ["tag:bot"])
        let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                            log: { lines.add($0) }, identity: identity,
                                            identify: { _ in tagged },
                                            whois: { ip, port, req, auth, id in
                                                audit.record(peerIP: ip, peerPort: port, request: req, auth: auth, identity: id)
                                            })
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { lines.contains("listening") }
        XCTAssertTrue(ready)
        let port = try XCTUnwrap(server.port)
        let anc = try anchor(for: fixture)

        let health = try await tlsExchange(port: port, anchor: anc, raw: Self.health)
        XCTAssertTrue(health.hasPrefix("HTTP/1.1 200"), health)

        let nope = try await tlsExchange(port: port, anchor: anc,
                                         raw: "GET /nope HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer x\r\nConnection: close\r\n\r\n")
        XCTAssertTrue(nope.hasPrefix("HTTP/1.1 404"), nope)

        let mcp403 = try await tlsExchange(port: port, anchor: anc, raw: Self.authTokenRaw(bearer: "x"))
        XCTAssertTrue(mcp403.hasPrefix("HTTP/1.1 403"), mcp403)

        let mcp401 = try await tlsExchange(port: port, anchor: anc, raw: Self.authTokenRaw(bearer: "wrong"))
        XCTAssertTrue(mcp401.hasPrefix("HTTP/1.1 401"), mcp401)

        let audited = await waitUntil { auditLog.entries.count >= 3 }
        XCTAssertTrue(audited)
        XCTAssertEqual(auditLog.entries.count, 3, "healthz must not be audited")
        XCTAssertEqual(auditLog.entries[0]["path"], .string("/nope"))
        XCTAssertEqual(auditLog.entries[1]["node"], .string("tagged-box"))
        XCTAssertEqual(auditLog.entries[1]["path"], .string("/auth/token"))
        XCTAssertEqual(auditLog.entries[1]["reason"], .string("tagged-node-no-user"))
        XCTAssertEqual(auditLog.entries[1]["auth"], .string("deny"))
        XCTAssertTrue(lines.contains("deny POST /auth/token from local: tagged-node-no-user"))
        XCTAssertTrue(lines.contains("reason=tagged-node-no-user"))
        XCTAssertFalse(lines.contains("peer-has-no-login"))
        XCTAssertTrue(lines.contains("bad token"))
        XCTAssertTrue(lines.contains("path=/auth/token"))
    }

    /// Each direct-bind 403 refusal cause emits the exact same canonical reason in the daemon `deny` log line,
    /// the `direct-bind audit:` log line, and the `audit.jsonl` record, distinguishing `no-whois` from `tagged-node-no-user`.
    func testDirectBindRefusalReasonsMatchBetweenDaemonLogAndAudit() async throws {
        let cases: [(label: String, identity: WhoIsIdentity?, expectedReason: String)] = [
            ("no-whois", nil, "no-whois"),
            ("tagged", WhoIsIdentity(node: "tagged-box", user: nil, tags: ["tag:bot"]), "tagged-node-no-user"),
            ("disallowed", WhoIsIdentity(node: "other-box", user: "evil@example.com", tags: []), "login-not-in-allow-list"),
        ]
        for c in cases {
            let fixture = try makeCertificate(names: "localhost", prefix: "reason-\(c.label)")
            let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "reason-\(c.label)-bundle"))
            let lines = LogLines()
            let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []),
                                           auth: AuthPolicy(allowedLogins: ["user@example.com"], bearerToken: "x"),
                                           log: { lines.add($0) })
            let auditLog = InMemoryAuditLog()
            let audit = DirectBindAudit(allowLogins: ["user@example.com"], auditLog: auditLog, log: { lines.add($0) })
            let whoisIdentity = c.identity
            let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                                log: { lines.add($0) }, identity: identity,
                                                identify: { _ in whoisIdentity },
                                                whois: { ip, port, req, auth, id in
                                                    audit.record(peerIP: ip, peerPort: port, request: req, auth: auth, identity: id)
                                                })
            server.start()
            defer { server.stop() }
            let ready = await waitUntil { lines.contains("listening") }
            XCTAssertTrue(ready, c.label)
            let port = try XCTUnwrap(server.port)

            let reply = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.authTokenRaw(bearer: "x"))
            XCTAssertTrue(reply.hasPrefix("HTTP/1.1 403"), "\(c.label): \(reply)")

            let audited = await waitUntil { auditLog.entries.count >= 1 && lines.contains("direct-bind audit:") }
            XCTAssertTrue(audited, c.label)
            XCTAssertEqual(auditLog.entries[0]["reason"], .string(c.expectedReason), c.label)
            XCTAssertEqual(auditLog.entries[0]["auth"], .string("deny"), c.label)
            XCTAssertTrue(lines.contains("deny POST /auth/token from local: \(c.expectedReason)"), "\(c.label): \(lines.all)")
            XCTAssertTrue(lines.contains("reason=\(c.expectedReason)"), "\(c.label): \(lines.all)")
            XCTAssertFalse(lines.contains("peer-has-no-login"), c.label)
        }
    }

    /// In token-only mode (no --allow-login), a tagged-node peer with a valid bearer is allowed and uses the node
    /// name as the auth principal; a wrong bearer is refused with 401.
    func testTaggedNodeWithNoLoginIsAllowedInTokenOnlyModeWithNodePrincipal() async throws {
        let auth = AuthPolicy(bearerToken: "x")
        XCTAssertEqual(auth.decide(headers: ["authorization": "Bearer x"], remoteIsLoopback: false,
                                   direct: true, peerNode: "tagged-box"),
                       .allow(principal: "tailnet-node:tagged-box"))

        let fixture = try makeCertificate(names: "localhost", prefix: "tagged-token")
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "tagged-token-bundle"))
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: auth)
        let lines = LogLines()
        let auditLog = InMemoryAuditLog()
        let audit = DirectBindAudit(allowLogins: [], auditLog: auditLog, log: { lines.add($0) })
        let tagged = WhoIsIdentity(node: "tagged-box", user: nil, tags: ["tag:bot"])
        let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                            log: { lines.add($0) }, identity: identity,
                                            identify: { _ in tagged },
                                            whois: { ip, port, req, auth, id in
                                                audit.record(peerIP: ip, peerPort: port, request: req, auth: auth, identity: id)
                                            })
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { lines.contains("listening") }
        XCTAssertTrue(ready)
        let port = try XCTUnwrap(server.port)
        let anc = try anchor(for: fixture)

        let session = try await mintSessionToken(port: port, anchor: anc, bootstrap: "x")
        let mcp200 = try await tlsExchange(port: port, anchor: anc, raw: Self.mcpRaw(bearer: session))
        XCTAssertTrue(mcp200.hasPrefix("HTTP/1.1 200"), mcp200)

        let mcp401 = try await tlsExchange(port: port, anchor: anc, raw: Self.mcpRaw(bearer: "wrong"))
        XCTAssertTrue(mcp401.hasPrefix("HTTP/1.1 401"), mcp401)

        let audited = await waitUntil { auditLog.entries.count >= 3 }
        XCTAssertTrue(audited)
        XCTAssertEqual(auditLog.entries[0]["path"], .string("/auth/token"))
        XCTAssertEqual(auditLog.entries[1]["node"], .string("tagged-box"))
        XCTAssertEqual(auditLog.entries[1]["path"], .string("/mcp"))
        XCTAssertEqual(auditLog.entries[1]["auth"], .string("allow"))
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
                                          log: { lines.add($0) }, whois: { _, _, _, _, _ in nil }, retryDelay: 0.2)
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

    /// Stop, bind, retry: a renewed identity whose address cannot bind leaves the port closed, so the old identity
    /// does not keep serving. The retry binds the new identity once the address works.
    func testAFailedRebindLeavesNoListenerUntilTheRetryBinds() async throws {
        let first = try makeCertificate(names: "localhost", prefix: "rebind-a")
        let second = try makeCertificate(names: "localhost", prefix: "rebind-b")
        let firstIdentity = try DirectBindCertificate.identity(bundleURL: try makeBundle(first, name: "rebind-a-bundle"))
        let secondIdentity = try DirectBindCertificate.identity(bundleURL: try makeBundle(second, name: "rebind-b-bundle"))
        let port = try freePort()
        let good = FlagBox(open: true)
        let lines = LogLines()
        let listener = DirectBindListener(
            address: { good.isOpen ? "127.0.0.1" : "192.0.2.1" },
            port: port,
            endpoint: MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x")),
            log: { lines.add($0) }, whois: { _, _, _, _, _ in nil }, retryDelay: 1.0)

        listener.install(identity: firstIdentity)
        let started = await waitUntil { lines.contains("listening on the tailnet address") }
        XCTAssertTrue(started)
        let before = try await tlsExchange(port: port, anchor: try anchor(for: first), raw: Self.health)
        XCTAssertTrue(before.hasPrefix("HTTP/1.1 200"), before)

        good.close()
        listener.install(identity: secondIdentity)
        let failed = await waitUntil { lines.contains("bind failed") }
        XCTAssertTrue(failed, "the replacement address must fail to bind")
        do {
            _ = try await tlsExchange(port: port, anchor: try anchor(for: first), raw: Self.health)
            XCTFail("the port must not keep serving the old identity after a failed rebind")
        } catch {
            // Expected: nothing is listening until the retry binds.
        }

        good.open()
        let rebound = await waitUntil { lines.count(of: "listening on the tailnet address") == 2 }
        XCTAssertTrue(rebound, "the retry must bind the new identity once the address works")
        let after = try await tlsExchange(port: port, anchor: try anchor(for: second), raw: Self.health)
        XCTAssertTrue(after.hasPrefix("HTTP/1.1 200"), after)
    }

    /// The address changes while the listener is still binding. The bind that finishes after the change must not
    /// serve the stale address: it rebinds to the current one.
    func testAddressChangeDuringBindIsRebound() async throws {
        let fixture = try makeCertificate(names: "localhost", prefix: "midbind")
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "midbind-bundle"))
        let port = try freePort()
        let reads = DirectBindCallCounter()
        let lines = LogLines()
        let listener = DirectBindListener(
            // The first read answers loopback. Every later read answers the wildcard, as if the address moved.
            address: { reads.bump(); return reads.value == 1 ? "127.0.0.1" : "0.0.0.0" },
            port: port,
            endpoint: MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x")),
            log: { lines.add($0) }, whois: { _, _, _, _, _ in nil }, retryDelay: 0.2)
        listener.install(identity: identity)
        // The tick runs before the first bind reports ready, so it sees a listener that is still starting.
        listener.tick()
        let rebound = await waitUntil { lines.count(of: "listening on the tailnet address") == 2 }
        XCTAssertTrue(rebound, "the listener must end up on the new address")
        let reply = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.health)
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), reply)
    }

    /// The tailnet address changes between renewal ticks: the listener rebinds to the new address on the next tick.
    func testAddressChangeRebindsOnTheRenewalTick() async throws {
        let fixture = try makeCertificate(names: "localhost", prefix: "addr")
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "addr-bundle"))
        let port = try freePort()
        let loopback = FlagBox(open: true)
        let lines = LogLines()
        let listener = DirectBindListener(
            address: { loopback.isOpen ? "127.0.0.1" : "0.0.0.0" },
            port: port,
            endpoint: MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x")),
            log: { lines.add($0) }, whois: { _, _, _, _, _ in nil }, retryDelay: 0.2)
        listener.install(identity: identity)
        let started = await waitUntil { lines.contains("listening on the tailnet address") }
        XCTAssertTrue(started)

        loopback.close()
        listener.tick()
        let rebound = await waitUntil { lines.count(of: "listening on the tailnet address") == 2 }
        XCTAssertTrue(rebound)
        XCTAssertTrue(lines.contains("tailnet address changed 127.0.0.1 -> 0.0.0.0; rebinding"))
        let reply = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.health)
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), reply)
    }

    /// `/healthz` never reaches the audit hook, so it takes no audit slot. Only the `/mcp` request is audited.
    func testHealthzTakesNoAuditSlot() async throws {
        let (server, port, fixture, served) = try await servedListener(prefix: "healthz")
        defer { server.stop() }
        let health = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.health)
        XCTAssertTrue(health.hasPrefix("HTTP/1.1 200"), health)
        let anc = try anchor(for: fixture)
        let session = try await mintSessionToken(port: port, anchor: anc, bootstrap: "x")
        let mcp = try await tlsExchange(port: port, anchor: anc,
                                        raw: Self.mcpRaw(bearer: session))
        XCTAssertTrue(mcp.hasPrefix("HTTP/1.1 200"), mcp)
        let audited = await waitUntil { served.all.count >= 1 }
        XCTAssertTrue(audited)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(served.all, ["allow", "allow"], "the health check must not be audited")
    }

    func testUnknownRouteReturns404AndAuditsByAuthResult() async throws {
        let (server, port, fixture, served) = try await servedListener(prefix: "notfound")
        defer { server.stop() }
        let authed = "GET /nope HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer x\r\nConnection: close\r\n\r\n"
        let replyAuthed404 = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: authed)
        XCTAssertTrue(replyAuthed404.hasPrefix("HTTP/1.1 404"), replyAuthed404)
        let unauthed = "GET /nope HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        let replyUnauthed404 = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: unauthed)
        XCTAssertTrue(replyUnauthed404.hasPrefix("HTTP/1.1 404"), replyUnauthed404)
        let replyKnown401 = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.mcpRaw(bearer: nil))
        XCTAssertTrue(replyKnown401.hasPrefix("HTTP/1.1 401"), replyKnown401)
        let audited = await waitUntil { served.all.count >= 3 }
        XCTAssertTrue(audited)
        XCTAssertEqual(served.all, ["allow", "deny", "deny"])
    }

    /// Loopback (`tailscale serve`) shares `MCPHTTPEndpoint` and must keep path-first responses: unknown paths return
    /// 404 without auth or with an invalid token, while known paths without valid auth return 401.
    func testLoopbackUnknownPathReturns404AndKnownPathReturns401() async {
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []),
                                       auth: AuthPolicy(bearerToken: "x", allowLocalUnauthenticated: false))
        let noAuthUnknown = HTTPRequest(method: "GET", path: "/nope", query: nil, headers: [:], body: Data())
        let badTokenUnknown = HTTPRequest(method: "GET", path: "/nope", query: nil,
                                          headers: ["authorization": "Bearer wrong"], body: Data())
        let noAuthKnown = HTTPRequest(method: "POST", path: "/mcp", query: nil,
                                      headers: ["content-type": "application/json"], body: Data())
        let badTokenKnown = HTTPRequest(method: "POST", path: "/mcp", query: nil,
                                        headers: ["content-type": "application/json", "authorization": "Bearer wrong"],
                                        body: Data())

        let r1 = await endpoint.handle(noAuthUnknown, remoteIsLoopback: true)
        let r2 = await endpoint.handle(badTokenUnknown, remoteIsLoopback: true)
        let r3 = await endpoint.handle(noAuthKnown, remoteIsLoopback: true)
        let r4 = await endpoint.handle(badTokenKnown, remoteIsLoopback: true)

        XCTAssertEqual(r1.status, 404)
        XCTAssertEqual(r2.status, 404)
        XCTAssertEqual(r3.status, 401)
        XCTAssertEqual(r4.status, 401)
    }

    func testDeniedRequestIsAuditedAsDeny() async throws {
        let (server, port, fixture, served) = try await servedListener(prefix: "deny")
        defer { server.stop() }
        let reply = try await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.mcpRaw(bearer: nil))
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 401"), reply)
        let audited = await waitUntil { served.all.count >= 1 }
        XCTAssertTrue(audited)
        XCTAssertEqual(served.all, ["deny"])
    }

    func testAllowedRequestIsAuditedAsAllow() async throws {
        let (server, port, fixture, served) = try await servedListener(prefix: "allow")
        defer { server.stop() }
        let anc = try anchor(for: fixture)
        let session = try await mintSessionToken(port: port, anchor: anc, bootstrap: "x")
        let reply = try await tlsExchange(port: port, anchor: anc, raw: Self.mcpRaw(bearer: session))
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), reply)
        let audited = await waitUntil { served.all.count >= 2 }
        XCTAssertTrue(audited)
        XCTAssertEqual(served.all, ["allow", "allow"])
    }

    /// The label is the auth result, not the route's status. An unknown session is `not-found` (the request passed
    /// auth and named a session this daemon does not hold). An invalid attach body passed auth, so it is `allow`
    /// while the response is 400.
    func testUnknownSessionAndInvalidAttachBodyAreAuditedByTheAuthResult() async throws {
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []),
                                       auth: AuthPolicy(bearerToken: "x"),
                                       attach: AttachManager(server: MCPServer(name: "t", version: "0", tools: [])))
        let mint = await endpoint.handle(
            HTTPRequest(method: "POST", path: "/auth/token", query: nil,
                        headers: ["authorization": "Bearer x"], body: Data()),
            remoteIsLoopback: false)
        let tok = try XCTUnwrap((try JSONSerialization.jsonObject(with: mint.body) as? [String: Any])?["token"] as? String)
        let served = LogLines()
        let headers = ["content-type": "application/json", "authorization": "Bearer \(tok)"]
        var unknown = HTTPRequest(method: "POST", path: "/mcp", query: nil,
                                  headers: headers.merging(["mcp-session-id": "no-such-session"]) { $1 },
                                  body: Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8))
        let notFound = await endpoint.handle(unknown, remoteIsLoopback: false, auditLabel: { served.add($0) })
        XCTAssertEqual(notFound.status, 404)
        unknown = HTTPRequest(method: "POST", path: "/attach", query: nil, headers: headers, body: Data("not json".utf8))
        let badAttach = await endpoint.handle(unknown, remoteIsLoopback: false, auditLabel: { served.add($0) })
        XCTAssertEqual(badAttach.status, 400)
        XCTAssertEqual(served.all, ["not-found", "allow"])
    }

    /// Over the cap, a direct connection is closed before TLS. Once an open one closes, its slot is free again.
    func testConnectionsOverTheCapAreRefusedAndTheSlotFreesOnClose() async throws {
        let fixture = try makeCertificate(names: "localhost", prefix: "cap")
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "cap-bundle"))
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x"))
        let lines = LogLines()
        let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                            log: { lines.add($0) }, identity: identity, connectionLimit: 2)
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { lines.contains("listening") }
        XCTAssertTrue(ready)
        let port = try XCTUnwrap(server.port)

        // Two raw sockets take the two slots without starting TLS.
        let first = try rawConnect(port)
        let second = try rawConnect(port)
        defer { Darwin.close(second) }
        // The third is closed by the server before any TLS.
        let third = try rawConnect(port)
        XCTAssertTrue(readsEndOfStream(third), "a refused connection must be closed")
        Darwin.close(third)
        XCTAssertTrue(lines.contains("connection limit reached, 1 refused so far"))

        // With the first closed, a new TLS request gets an answer once the server has seen the close.
        Darwin.close(first)
        var reply = ""
        for _ in 0..<100 {
            if let r = try? await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.health),
               r.hasPrefix("HTTP/1.1 200") {
                reply = r
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), "the freed slot must serve a new connection")
    }

    /// A connection that sends nothing is closed after the idle timeout, and its slot comes back.
    func testIdleConnectionFreesItsSlot() async throws {
        let fixture = try makeCertificate(names: "localhost", prefix: "idle")
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "idle-bundle"))
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x"))
        let lines = LogLines()
        let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                            log: { lines.add($0) }, identity: identity,
                                            connectionLimit: 1, idleTimeout: 0.5)
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { lines.contains("listening") }
        XCTAssertTrue(ready)
        let port = try XCTUnwrap(server.port)

        // One silent socket takes the only slot. After the idle timeout the server closes it and logs the timeout.
        let silent = try rawConnect(port)
        defer { Darwin.close(silent) }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertTrue(readsEndOfStream(silent), "an idle connection must be closed by the server")
        XCTAssertTrue(lines.contains("direct-bind: idle timeout from "), "\(lines.all)")

        var reply = ""
        for _ in 0..<100 {
            if let r = try? await tlsExchange(port: port, anchor: try anchor(for: fixture), raw: Self.health),
               r.hasPrefix("HTTP/1.1 200") {
                reply = r
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), "the idle slot must be free again")
    }

    /// All direct-bind connection-failure and pre-HTTP drop paths emit a `direct-bind:` daemon log line:
    /// `.failed` during TLS, receive error after `.ready`, idle timeout, pre-HTTP clean close, and pre-HTTP partial-request close.
    func testDirectBindConnectionFailureLogPaths() async throws {
        let fixture = try makeCertificate(names: "localhost", prefix: "diag-drops")
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "diag-drops-bundle"))
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x"))
        let lines = LogLines()
        let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                            log: { lines.add($0) }, identity: identity, idleTimeout: 0.4)
        server.start()
        defer { server.stop() }
        let ready = await waitUntil { lines.contains("listening") }
        XCTAssertTrue(ready)
        let port = try XCTUnwrap(server.port)
        let anc = try anchor(for: fixture)

        // 1. Connection `.failed`: plaintext HTTP bytes sent to the TLS listener fail the handshake.
        let badTLS = try rawConnect(port)
        _ = Data("GET /healthz HTTP/1.1\r\n\r\n".utf8).withUnsafeBytes { raw in
            Darwin.send(badTLS, raw.baseAddress!, raw.count, 0)
        }
        Darwin.close(badTLS)
        let sawFailed = await waitUntil { lines.contains("direct-bind: connection failed from ") }
        XCTAssertTrue(sawFailed, "\(lines.all)")

        // 2. Pre-HTTP clean close: complete TLS handshake, close cleanly with 0 HTTP bytes.
        let cleanConn = try await tlsConnect(port: port, anchor: anc)
        try await tlsCloseCleanly(cleanConn)
        let sawCleanClose = await waitUntil { lines.contains("direct-bind: peer closed before HTTP request from ") }
        XCTAssertTrue(sawCleanClose, "\(lines.all)")

        // 3. Pre-HTTP partial-request close (#280): send partial HTTP request, then close cleanly before `\r\n\r\n`.
        let partial = Data("POST /mcp HTTP/1.1\r\nHost: localhost".utf8)
        let partialConn = try await tlsConnect(port: port, anchor: anc)
        try await tlsSend(partialConn, data: partial)
        try await tlsCloseCleanly(partialConn)
        let sawPartialClose = await waitUntil {
            lines.contains("direct-bind: peer closed after partial HTTP request (\(partial.count) bytes) from ")
        }
        XCTAssertTrue(sawPartialClose, "\(lines.all)")

        // 4. Receive error after `.ready`: complete a keep-alive request so the server is guaranteed inside `readLoop`,
        // then force-reset the connection.
        let rstConn = try await tlsConnect(port: port, anchor: anc)
        try await tlsSend(rstConn, data: Data("GET /healthz HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8))
        let healthReply = try await tlsReceiveChunk(rstConn)
        XCTAssertTrue(healthReply.hasPrefix("HTTP/1.1 200"), healthReply)
        rstConn.forceCancel()
        let sawReceiveError = await waitUntil { lines.contains("direct-bind: receive error from ") }
        XCTAssertTrue(sawReceiveError, "\(lines.all)")

        // 5. Idle timeout after `.ready`: establish TLS and send nothing past `idleTimeout`.
        let idleConn = try await tlsConnect(port: port, anchor: anc)
        defer { idleConn.cancel() }
        let sawIdle = await waitUntil { lines.contains("direct-bind: idle timeout from ") }
        XCTAssertTrue(sawIdle, "\(lines.all)")
    }

    /// A TLS direct listener on loopback whose audit hook records each `served` label.
    private func servedListener(prefix: String) async throws -> (LoopbackHTTPServer, UInt16, (cert: URL, key: URL), LogLines) {
        let fixture = try makeCertificate(names: "localhost", prefix: prefix)
        let identity = try DirectBindCertificate.identity(bundleURL: try makeBundle(fixture, name: "\(prefix)-bundle"))
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x"))
        let lines = LogLines()
        let served = LogLines()
        let server = try LoopbackHTTPServer(host: "127.0.0.1", port: 0, endpoint: endpoint,
                                            log: { lines.add($0) }, identity: identity,
                                            identify: { _ in WhoIsIdentity(node: "test-box", user: "alice@example.com", tags: []) },
                                            whois: { _, _, _, label, _ in served.add(label); return nil })
        server.start()
        let ready = await waitUntil { lines.contains("listening") }
        XCTAssertTrue(ready)
        return (server, try XCTUnwrap(server.port), fixture, served)
    }

    private static func mcpRaw(bearer: String?) -> String {
        let auth = bearer.map { "Authorization: Bearer \($0)\r\n" } ?? ""
        return "POST /mcp HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n" + auth
            + "Content-Length: \(initializeBody.utf8.count)\r\nConnection: close\r\n\r\n\(initializeBody)"
    }

    private static func authTokenRaw(bearer: String?) -> String {
        let auth = bearer.map { "Authorization: Bearer \($0)\r\n" } ?? ""
        return "POST /auth/token HTTP/1.1\r\nHost: localhost\r\n" + auth
            + "Content-Length: 0\r\nConnection: close\r\n\r\n"
    }

    private func mintSessionToken(port: UInt16, anchor: SecCertificate, bootstrap: String) async throws -> String {
        let reply = try await tlsExchange(port: port, anchor: anchor, raw: Self.authTokenRaw(bearer: bootstrap))
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), reply)
        let parts = reply.components(separatedBy: "\r\n\r\n")
        let bodyData = Data((parts.dropFirst().joined(separator: "\r\n\r\n")).utf8)
        let json = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        return try XCTUnwrap(json?["token"] as? String, "missing minted token in: \(reply)")
    }

    /// A blocking TCP socket connected to 127.0.0.1:`port`, with a two second receive timeout.
    private func rawConnect(_ port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            throw CocoaError(.fileWriteUnknown)
        }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    /// True when the peer closes the socket within the receive timeout.
    private func readsEndOfStream(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        return Darwin.read(fd, &byte, 1) == 0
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

    /// Connects to 127.0.0.1:`port` over TLS with `anchor` as the only trusted certificate.
    private func tlsConnect(port: UInt16, anchor: SecCertificate) async throws -> NWConnection {
        let queue = DispatchQueue(label: "direct-bind.tests.tls")
        let tls = NWProtocolTLS.Options()
        let secOptions = tls.securityProtocolOptions
        sec_protocol_options_set_tls_server_name(secOptions, "localhost")
        sec_protocol_options_set_verify_block(secOptions, { _, trustRef, complete in
            let trust = sec_trust_copy_ref(trustRef).takeRetainedValue()
            SecTrustSetAnchorCertificates(trust, [anchor] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            complete(SecTrustEvaluateWithError(trust, nil))
        }, queue)
        let conn = NWConnection(host: NWEndpoint.Host("127.0.0.1"),
                                port: NWEndpoint.Port(rawValue: port)!,
                                using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
        // A connection can report `.waiting` and then `.failed`, or `.ready` and then `.failed`. The continuation is
        // resumed once; a second resume traps the test runner. Every error path cancels the connection.
        let once = OnceFlag()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.take() { cont.resume() }
                case .failed(let e), .waiting(let e):
                    conn.cancel()
                    if once.take() { cont.resume(throwing: e) }
                default: break
                }
            }
            conn.start(queue: queue)
        }
        return conn
    }

    private func tlsSend(_ conn: NWConnection, data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    conn.cancel()
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            })
        }
    }

    private func tlsCloseCleanly(_ conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                conn.cancel()
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            })
        }
    }

    private func tlsReceiveChunk(_ conn: NWConnection) async throws -> String {
        let data: Data = try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                if let error {
                    conn.cancel()
                    cont.resume(throwing: error)
                    return
                }
                cont.resume(returning: data ?? Data())
            }
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// One raw request over TLS with `anchor` as the only trusted certificate. Returns the raw response.
    private func tlsExchange(port: UInt16, anchor: SecCertificate, raw: String) async throws -> String {
        let conn = try await tlsConnect(port: port, anchor: anchor)
        try await tlsSend(conn, data: Data(raw.utf8))
        var collected = Data()
        while true {
            let (chunk, done): (Data?, Bool) = try await withCheckedThrowingContinuation { cont in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let error, !isComplete {
                        conn.cancel()
                        cont.resume(throwing: error)
                        return
                    }
                    cont.resume(returning: (data, isComplete))
                }
            }
            if let chunk { collected.append(chunk) }
            if done { break }
        }
        conn.cancel()
        return String(decoding: collected, as: UTF8.self)
    }

    func testDirectBindPresentsFullCertificateChainIncludingIntermediates() async throws {
        guard #available(macOS 15.0, *) else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("oab-chain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func runOpenSSL(_ args: [String]) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            p.arguments = args
            let out = Pipe()
            let err = Pipe()
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = out
            p.standardError = err
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                XCTFail("openssl \(args.joined(separator: " ")) failed: \(msg)")
                throw DirectBindCertificate.Failure.openssl(p.terminationStatus)
            }
            return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        }

        let caExt = dir.appendingPathComponent("ca.ext")
        try "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n".write(to: caExt, atomically: true, encoding: .utf8)
        let leafExt = dir.appendingPathComponent("leaf.ext")
        try "basicConstraints=CA:FALSE\nsubjectAltName=DNS:localhost,IP:127.0.0.1\n".write(to: leafExt, atomically: true, encoding: .utf8)

        let rootKey = dir.appendingPathComponent("root.key")
        let rootCrt = dir.appendingPathComponent("root.crt")
        _ = try runOpenSSL(["req", "-x509", "-newkey", "rsa:2048",
                            "-nodes", "-keyout", rootKey.path, "-out", rootCrt.path,
                            "-days", "1", "-subj", "/CN=TestRootCA", "-addext", "basicConstraints=critical,CA:TRUE"])

        let interKey = dir.appendingPathComponent("inter.key")
        let interCsr = dir.appendingPathComponent("inter.csr")
        let interCrt = dir.appendingPathComponent("inter.crt")
        _ = try runOpenSSL(["req", "-new", "-newkey", "rsa:2048",
                            "-nodes", "-keyout", interKey.path, "-out", interCsr.path, "-subj", "/CN=TestIntermediateCA"])
        _ = try runOpenSSL(["x509", "-req", "-in", interCsr.path, "-CA", rootCrt.path, "-CAkey", rootKey.path,
                            "-CAcreateserial", "-out", interCrt.path, "-days", "1", "-extfile", caExt.path])

        let leafKey = dir.appendingPathComponent("leaf.key")
        let leafCsr = dir.appendingPathComponent("leaf.csr")
        let leafCrt = dir.appendingPathComponent("leaf.crt")
        _ = try runOpenSSL(["req", "-new", "-newkey", "rsa:2048",
                            "-nodes", "-keyout", leafKey.path, "-out", leafCsr.path, "-subj", "/CN=localhost"])
        _ = try runOpenSSL(["x509", "-req", "-in", leafCsr.path, "-CA", interCrt.path, "-CAkey", interKey.path,
                            "-CAcreateserial", "-out", leafCrt.path, "-days", "1", "-extfile", leafExt.path])

        let bundleURL = dir.appendingPathComponent("chain.pem")
        let bundleText = [
            try String(contentsOf: leafCrt, encoding: .utf8),
            try String(contentsOf: interCrt, encoding: .utf8),
            try String(contentsOf: rootCrt, encoding: .utf8),
            try String(contentsOf: leafKey, encoding: .utf8),
        ].joined(separator: "\n")
        try bundleText.write(to: bundleURL, atomically: true, encoding: .utf8)

        let loaded = try DirectBindCertificate.identityAndChain(bundleURL: bundleURL)
        XCTAssertEqual(loaded.certificates.count, 3)

        let lines = LogLines()
        let endpoint = MCPHTTPEndpoint(server: MCPServer(name: "t", version: "0", tools: []), auth: AuthPolicy(bearerToken: "x"))
        let server = try LoopbackHTTPServer(
            host: "127.0.0.1",
            port: 0,
            endpoint: endpoint,
            log: { lines.add($0) },
            identity: loaded.identity,
            certificates: loaded.certificates
        )
        defer { server.stop() }
        server.start()
        let ready = await waitUntil { lines.contains("listening") }
        XCTAssertTrue(ready)
        let port = try XCTUnwrap(server.port)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        p.arguments = ["s_client", "-connect", "127.0.0.1:\(port)", "-CAfile", rootCrt.path, "-showcerts", "-servername", "localhost"]
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        try p.run()
        inPipe.fileHandleForWriting.write(Data("GET /healthz HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8))
        try inPipe.fileHandleForWriting.close()
        let sClientOut = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let sClientErr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "s_client failed:\n\(sClientErr)\n\(sClientOut)")
        // The bundle holds leaf + intermediate + root. The wire must carry exactly leaf and intermediate:
        // no duplicated leaf and no self-signed root.
        let chainLines = sClientOut.split(separator: "\n").map(String.init)
            .filter { $0.range(of: #"^\s*\d+ s:"#, options: .regularExpression) != nil }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        XCTAssertEqual(chainLines, ["0 s:/CN=localhost", "1 s:/CN=TestIntermediateCA"], "Unexpected Certificate chain:\n\(sClientOut)")
        let presentedCerts = sClientOut.components(separatedBy: "-----BEGIN CERTIFICATE-----").count - 1
        XCTAssertEqual(presentedCerts, 2, "Expected exactly leaf + intermediate on the wire:\n\(sClientOut)")
        XCTAssertTrue(sClientOut.contains("Verify return code: 0 (ok)"), "Expected strict chain verification to succeed:\n\(sClientOut)")
    }

    /// `chainTail` keeps cross-signed intermediates (subject != issuer) and drops only the identity's leaf
    /// and self-signed roots; `localIdentity` falls back to the plain identity when the chain constructor
    /// returns nil.
    func testChainTailKeepsCrossSignedIntermediatesAndFallsBackWhenChainIdentityIsNil() throws {
        guard #available(macOS 15.0, *) else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("oab-tail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = """
        set -e
        printf 'basicConstraints=critical,CA:TRUE\\nkeyUsage=critical,keyCertSign,cRLSign\\n' > ca.ext
        printf 'basicConstraints=CA:FALSE\\nsubjectAltName=DNS:localhost\\n' > leaf.ext
        openssl req -x509 -newkey rsa:2048 -nodes -keyout rootA.key -out rootA.crt -days 1 -subj /CN=RootA -addext basicConstraints=critical,CA:TRUE
        openssl req -x509 -newkey rsa:2048 -nodes -keyout rootB.key -out rootB.crt -days 1 -subj /CN=RootB -addext basicConstraints=critical,CA:TRUE
        openssl req -new -newkey rsa:2048 -nodes -keyout inter.key -out inter.csr -subj /CN=Inter
        openssl x509 -req -in inter.csr -CA rootA.crt -CAkey rootA.key -CAcreateserial -out inter.crt -days 1 -extfile ca.ext
        openssl x509 -req -in inter.csr -CA rootB.crt -CAkey rootB.key -CAcreateserial -out interCross.crt -days 1 -extfile ca.ext
        openssl req -new -newkey rsa:2048 -nodes -keyout leaf.key -out leaf.csr -subj /CN=localhost
        openssl x509 -req -in leaf.csr -CA inter.crt -CAkey inter.key -CAcreateserial -out leaf.crt -days 1 -extfile leaf.ext
        cat leaf.crt inter.crt interCross.crt rootA.crt leaf.key > bundle.pem
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script]
        p.currentDirectoryURL = dir
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)

        let loaded = try DirectBindCertificate.identityAndChain(bundleURL: dir.appendingPathComponent("bundle.pem"))
        XCTAssertEqual(loaded.certificates.count, 4)
        let tail = DirectBindTLS.chainTail(identity: loaded.identity, certificates: loaded.certificates)
        func subjectAndIssuerDiffer(_ c: SecCertificate) -> Bool {
            (SecCertificateCopyNormalizedSubjectSequence(c) as Data?) != (SecCertificateCopyNormalizedIssuerSequence(c) as Data?)
        }
        // leaf and self-signed RootA are dropped; Inter (signed by RootA) and its cross-signed twin (signed by RootB) stay, in order.
        XCTAssertEqual(tail.count, 2)
        XCTAssertTrue(tail.allSatisfy(subjectAndIssuerDiffer))
        let tailSubjects = tail.compactMap { SecCertificateCopySubjectSummary($0) as String? }
        XCTAssertEqual(tailSubjects, ["Inter", "Inter"])
        XCTAssertEqual(tail.map { SecCertificateCopyData($0) as Data },
                       [loaded.certificates[1], loaded.certificates[2]].map { SecCertificateCopyData($0) as Data })

        // A leaf-only bundle has an empty tail, so the plain identity is used.
        XCTAssertTrue(DirectBindTLS.chainTail(identity: loaded.identity, certificates: [loaded.certificates[0]]).isEmpty)

        // F3: the chain constructor returning nil still yields a local identity.
        var called = false
        let fallback = DirectBindTLS.localIdentity(identity: loaded.identity, certificates: loaded.certificates,
                                                   createWithCertificates: { _, _ in called = true; return nil })
        XCTAssertTrue(called)
        XCTAssertNotNil(fallback)
    }
}

/// Resumes a continuation once: `take` is true for the first caller only.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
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

/// A clock the tests move by hand. The WhoIs cache reads it through its injected `clock`.
private final class DirectBindClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Date
    init(_ start: Date) { self.t = start }
    var now: Date { lock.lock(); defer { lock.unlock() }; return t }
    func advance(_ seconds: TimeInterval) { lock.lock(); t = t.addingTimeInterval(seconds); lock.unlock() }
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
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    func contains(_ fragment: String) -> Bool { all.contains { $0.contains(fragment) } }
    func count(of fragment: String) -> Int { all.filter { $0.contains(fragment) }.count }
}

extension DirectBindTests {
    func testFollowUp473TrimAlignmentAndNewlines() throws {
        // Programmatic TagAllowEntry.init trims newlines just like parse.
        let built = TagAllowEntry(tag: " TAG:Computer\n", node: " nTrusted123\n")
        XCTAssertEqual(built.tag, "tag:computer")
        XCTAssertEqual(built.node, "nTrusted123")
        XCTAssertTrue(built.isValid)
        XCTAssertNoThrow(try AuthPolicy(allowedTags: [built], bearerToken: "t").validate())

        // DirectBindWhoIs.parse trims newlines from both StableID and LoginName.
        let json = #"{"Node":{"Name":"box.ts.net.","StableID":" nUser1\n"},"UserProfile":{"LoginName":" user@example.com\n"}}"#
        let id = try XCTUnwrap(DirectBindWhoIs.parse(Data(json.utf8)))
        XCTAssertEqual(id.nodeID, "nUser1")
        XCTAssertEqual(id.user, "user@example.com")
        let eval = DirectBindWhoIs.evaluate(id, allowLogins: ["user@example.com"])
        XCTAssertEqual(eval.decision, "allow")
        XCTAssertEqual(eval.reason, "user-matched")
    }

    func testFollowUp473TagBindingPrefixes() throws {
        XCTAssertNil(TagAllowEntry.parse("tag:computer@id:"))
        XCTAssertNil(TagAllowEntry.parse("tag:computer@name:"))
        XCTAssertFalse(TagAllowEntry(tag: "tag:computer", node: "id:").isValid)
        XCTAssertFalse(TagAllowEntry(tag: "tag:computer", node: "name:").isValid)

        let impostor = WhoIsIdentity(node: "nTrusted123", nodeID: "nOther999", user: nil, tags: ["tag:computer"])
        let real = WhoIsIdentity(node: "workstation", nodeID: "nTrusted123", user: nil, tags: ["tag:computer"])

        // Unprefixed legacy form still matches either.
        let legacy = try XCTUnwrap(TagAllowEntry.parse("tag:computer@nTrusted123"))
        XCTAssertTrue(legacy.matchesNode(real))
        XCTAssertTrue(legacy.matchesNode(impostor))

        // Strict id: prefix matches StableID only.
        let byID = try XCTUnwrap(TagAllowEntry.parse("tag:computer@id:nTrusted123"))
        XCTAssertTrue(byID.matchesNode(real))
        XCTAssertFalse(byID.matchesNode(impostor))
        let denied = DirectBindWhoIs.evaluate(impostor, allowLogins: [], allowTags: [byID])
        XCTAssertEqual(denied.decision, "deny")
        XCTAssertEqual(denied.reason, "tag-node-mismatch")
        let allowed = DirectBindWhoIs.evaluate(real, allowLogins: [], allowTags: [byID])
        XCTAssertEqual(allowed.decision, "allow")
        XCTAssertEqual(allowed.reason, "tag-node-matched")
        XCTAssertEqual(allowed.matchedNode, "id:nTrusted123")

        // Fail-closed: missing StableID (nodeID == nil) must deny on strict id: even if node name matches.
        let missingID = WhoIsIdentity(node: "nTrusted123", nodeID: nil, user: nil, tags: ["tag:computer"])
        XCTAssertFalse(byID.matchesNode(missingID))
        let deniedMissingID = DirectBindWhoIs.evaluate(missingID, allowLogins: [], allowTags: [byID])
        XCTAssertEqual(deniedMissingID.decision, "deny")
        XCTAssertEqual(deniedMissingID.reason, "tag-node-mismatch")

        // Strict name: prefix matches first DNS label case-insensitively only.
        let byName = try XCTUnwrap(TagAllowEntry.parse("tag:computer@name:Workstation"))
        XCTAssertTrue(byName.matchesNode(real))
        XCTAssertFalse(byName.matchesNode(impostor))
        let wrongName = WhoIsIdentity(node: "other", nodeID: "Workstation", user: nil, tags: ["tag:computer"])
        XCTAssertFalse(byName.matchesNode(wrongName))

        // Uppercase ID: / NAME: prefixes are NOT recognized as strict prefixes; they are treated as legacy unprefixed strings.
        let upperID = try XCTUnwrap(TagAllowEntry.parse("tag:computer@ID:nTrusted123"))
        XCTAssertEqual(upperID.node, "ID:nTrusted123")
        XCTAssertFalse(upperID.matchesNode(real))
        let upperName = try XCTUnwrap(TagAllowEntry.parse("tag:computer@NAME:Workstation"))
        XCTAssertEqual(upperName.node, "NAME:Workstation")
        XCTAssertFalse(upperName.matchesNode(real))
    }
}
