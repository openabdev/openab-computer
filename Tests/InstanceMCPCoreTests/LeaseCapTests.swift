import Foundation
import XCTest
@testable import InstanceMCPCore

/// The configurable lease cap: 24 h by default, raised only by `--max-lease` (1 h ... 365 d).
final class LeaseCapTests: XCTestCase {
    // MARK: parser (cases in conformance/lease_cap_vectors.json, shared with scripts/test-packaging.sh and the
    // Linux `lease_cap::parse`)

    func testParseMatchesTheSharedVectors() throws {
        let doc = try loadConformanceVector("lease_cap_vectors.json")
        XCTAssertEqual(doc["default_secs"] as? Int, LeaseCap.defaultSecs)
        XCTAssertEqual(doc["min_secs"] as? Int, LeaseCap.minSecs)
        XCTAssertEqual(doc["max_secs"] as? Int, LeaseCap.maxSecs)
        let cases = try XCTUnwrap(doc["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 27)
        for c in cases {
            let text = try XCTUnwrap(c["text"] as? String)
            XCTAssertEqual(LeaseCap.parse(text), c["secs"] as? Int, "'\(text)'")
        }
    }

    func testServeOptions() {
        XCTAssertEqual(ServeOptions.parse(maxLease: nil), .success(ServeOptions(maxLeaseSecs: nil)))
        XCTAssertEqual(ServeOptions.parse(maxLease: "7d"), .success(ServeOptions(maxLeaseSecs: 604_800)))
        XCTAssertEqual(ServeOptions.parse(maxLease: "59m"), .failure(.invalidMaxLease("59m")))
        XCTAssertEqual(ServeOptions.parse(maxLease: "366d"), .failure(.invalidMaxLease("366d")))
        XCTAssertEqual(ServeOptions.parse(maxLease: ""), .failure(.invalidMaxLease("")))
        XCTAssertEqual(ServeOptions.ParseError.invalidMaxLease("366d").description, "--max-lease 366d: must be 1h..365d")
    }

    // MARK: endpoint

    private func endpoint(maxLease: TimeInterval? = nil,
                          mint: (@Sendable (URL, String, String, TimeInterval) async throws -> (secret: String, expiresIn: TimeInterval))? = nil)
        -> (MCPHTTPEndpoint, AttachManager) {
        let mgr = maxLease.map { AttachManager(server: fullServer(), mint: mint, maxLease: $0) }
            ?? AttachManager(server: fullServer(), mint: mint)
        return (MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: mgr), mgr)
    }

    private func post(_ ep: MCPHTTPEndpoint, _ body: JSONValue) async -> HTTPResponse {
        await ep.handle(HTTPRequest(method: "POST", path: "/attach", query: nil,
                                    headers: ["content-type": "application/json", "tailscale-user-login": "a@b", "x-forwarded-for": "100.1.1.1"],
                                    body: try! JSONCoding.encoder.encode(body)), remoteIsLoopback: true)
    }

    private func get(_ ep: MCPHTTPEndpoint) async -> HTTPResponse {
        await ep.handle(HTTPRequest(method: "GET", path: "/attach", query: nil,
                                    headers: ["tailscale-user-login": "a@b", "x-forwarded-for": "100.1.1.1"], body: Data()),
                        remoteIsLoopback: true)
    }

    private func secretBody(ttl: Int) -> JSONValue {
        ["runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x", "ttl_secs": .number(Double(ttl))]
    }

    func testDefaultStaysTwentyFourHoursWithTheOldTextAndTheNewField() async {
        let (ep, _) = endpoint()
        for ttl in [86_401, 604_800, 0] {
            let r = await post(ep, secretBody(ttl: ttl))
            XCTAssertEqual(r.status, 400, "\(ttl)")
            let j = decodeJSON(r.body)
            XCTAssertEqual(j["error"]?.stringValue, "ttl_secs must be 1...86400", "\(ttl)")
            XCTAssertEqual(j["max_ttl_secs"]?.intValue, 86_400, "\(ttl)")
        }
        let ok = await post(ep, secretBody(ttl: 86_400))
        XCTAssertEqual(ok.status, 202, String(decoding: ok.body, as: UTF8.self))
    }

    func testGetReportsTheCapAndOldKeysStay() async {
        let (def, _) = endpoint()
        let defResp = await get(def)
        let a = decodeJSON(defResp.body)
        XCTAssertEqual(a["max_lease_secs"]?.intValue, 86_400)
        XCTAssertNotNil(a["grants"]?.arrayValue)
        let (raised, _) = endpoint(maxLease: 2_592_000)
        let raisedResp = await get(raised)
        XCTAssertEqual(decodeJSON(raisedResp.body)["max_lease_secs"]?.intValue, 2_592_000)
    }

    func testConfiguredCapAcceptsUpToTheCapAndRejectsAboveWithTheNewMessage() async {
        let (ep, mgr) = endpoint(maxLease: 604_800)
        let ok = await post(ep, secretBody(ttl: 604_800))
        XCTAssertEqual(ok.status, 202, String(decoding: ok.body, as: UTF8.self))
        XCTAssertEqual(decodeJSON(ok.body)["expires_in_secs"]?.intValue.map { $0 > 604_790 }, true)
        let over = await post(ep, secretBody(ttl: 604_801))
        XCTAssertEqual(over.status, 400)
        let j = decodeJSON(over.body)
        XCTAssertEqual(j["error"]?.stringValue, "ttl_secs must be 1...604800")
        XCTAssertEqual(j["max_ttl_secs"]?.intValue, 604_800)
        for g in await mgr.list() { await mgr.revoke(g.id) }
    }

    func testThreeSixtyFiveDaysReachesTheGrantDeadlineAsISO8601() async throws {
        let (ep, mgr) = endpoint(maxLease: Double(LeaseCap.maxSecs))
        let r = await post(ep, secretBody(ttl: LeaseCap.maxSecs))
        XCTAssertEqual(r.status, 202)
        let j = decodeJSON(r.body)
        let expires = try XCTUnwrap(ISO8601DateFormatter().date(from: try XCTUnwrap(j["expires_at"]?.stringValue)))
        XCTAssertEqual(expires.timeIntervalSinceNow, Double(LeaseCap.maxSecs), accuracy: 5)
        for g in await mgr.list() { await mgr.revoke(g.id) }
    }

    func testStartupWiringReachesBothRoutes() async {
        guard case .success(let opts) = ServeOptions.parse(maxLease: "7d") else { return XCTFail("parse") }
        let mgr = makeAttachManager(options: opts, server: fullServer(), store: nil, audit: nil, log: { _ in })
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: mgr)
        let listed = await get(ep)
        XCTAssertEqual(decodeJSON(listed.body)["max_lease_secs"]?.intValue, 604_800)
        let over = await post(ep, secretBody(ttl: 604_801))
        XCTAssertEqual(over.status, 400)
        let exact = await post(ep, secretBody(ttl: 604_800))
        XCTAssertEqual(exact.status, 202)
        for g in await mgr.list() { await mgr.revoke(g.id) }
        let plain = makeAttachManager(options: ServeOptions(maxLeaseSecs: nil), server: fullServer(), store: nil, audit: nil, log: { _ in })
        XCTAssertEqual(plain.maxLease, 86_400)
    }

    func testOwnerIsCappedAtThirtyDaysWhileOtherProfilesKeepTheDaemonCeiling() async {
        let (ep, mgr) = endpoint(maxLease: Double(LeaseCap.maxSecs))
        let over = await post(ep, ownerBody(ttl: LeaseCap.ownerMaxSecs + 86_400))
        XCTAssertEqual(over.status, 400)
        let j = decodeJSON(over.body)
        XCTAssertEqual(j["error"]?.stringValue, "ttl_secs must be 1...2592000")
        XCTAssertEqual(j["max_ttl_secs"]?.intValue, 2_592_000)
        let exact = await post(ep, ownerBody(ttl: LeaseCap.ownerMaxSecs))
        XCTAssertEqual(exact.status, 202, String(decoding: exact.body, as: UTF8.self))
        let observe = await post(ep, secretBody(ttl: LeaseCap.maxSecs))
        XCTAssertEqual(observe.status, 202, String(decoding: observe.body, as: UTF8.self))
        for g in await mgr.list() { await mgr.revoke(g.id) }
    }

    func testOwnerCapFollowsALowerDaemonCeiling() async {
        let (ep, mgr) = endpoint(maxLease: 604_800)
        let over = await post(ep, ownerBody(ttl: 604_801))
        XCTAssertEqual(over.status, 400)
        XCTAssertEqual(decodeJSON(over.body)["max_ttl_secs"]?.intValue, 604_800)
        for g in await mgr.list() { await mgr.revoke(g.id) }
    }

    func testDiscoveryReportsTheOwnerCeilingNextToTheDaemonCeiling() async {
        for (daemon, owner) in [(86_400, 86_400), (604_800, 604_800), (LeaseCap.maxSecs, LeaseCap.ownerMaxSecs)] {
            let (ep, _) = endpoint(maxLease: Double(daemon))
            let j = decodeJSON(await get(ep).body)
            XCTAssertEqual(j["max_lease_secs"]?.intValue, daemon, "\(daemon)")
            XCTAssertEqual(j["owner_max_lease_secs"]?.intValue, owner, "\(daemon)")
        }
    }

    func testARejectionNamesTheProfileWhoseCeilingItReports() async {
        let (ep, _) = endpoint(maxLease: Double(LeaseCap.maxSecs))
        let owner = decodeJSON(await post(ep, ownerBody(ttl: LeaseCap.ownerMaxSecs + 1)).body)
        XCTAssertEqual(owner["max_ttl_profile"]?.stringValue, "owner")
        let observe = decodeJSON(await post(ep, secretBody(ttl: LeaseCap.maxSecs + 1)).body)
        XCTAssertEqual(observe["max_ttl_secs"]?.intValue, LeaseCap.maxSecs)
        XCTAssertEqual(observe["max_ttl_profile"]?.stringValue, "observe")
    }

    /// The per-profile cases in conformance/lease_cap_vectors.json, shared with the Linux daemon and
    /// scripts/test-packaging.sh: each case's effective ceiling and its status over POST /attach.
    func testProfileCasesMatchTheSharedVectors() async throws {
        let doc = try loadConformanceVector("lease_cap_vectors.json")
        XCTAssertEqual(doc["owner_max_secs"] as? Int, LeaseCap.ownerMaxSecs)
        let cases = try XCTUnwrap(doc["profile_cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 8)
        for c in cases {
            let name = try XCTUnwrap(c["profile"] as? String)
            let profile = try XCTUnwrap(ToolProfile(rawValue: name))
            let daemon = try XCTUnwrap(c["daemon_secs"] as? Int)
            let requested = try XCTUnwrap(c["requested_secs"] as? Int)
            let status = try XCTUnwrap(c["status"] as? Int)
            let effective = try XCTUnwrap(c["effective_max_secs"] as? Int)
            let label = "\(name) on \(daemon)s, requested \(requested)s"
            XCTAssertEqual(Int(LeaseCap.ceiling(for: profile, daemon: TimeInterval(daemon))), effective, label)
            let (ep, mgr) = endpoint(maxLease: Double(daemon))
            let r = await post(ep, ["runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x",
                                    "ttl_secs": .number(Double(requested)), "profile": .string(name)])
            XCTAssertEqual(r.status, status, label)
            if status == 400 {
                XCTAssertEqual(decodeJSON(r.body)["max_ttl_secs"]?.intValue, effective, label)
                XCTAssertEqual(decodeJSON(r.body)["max_ttl_profile"]?.stringValue, name, label)
            }
            for g in await mgr.list() { await mgr.revoke(g.id) }
        }
    }

    /// A new grant whose stored lease is longer than 24 h is audited with its profile, cap and deadline. A
    /// 24-hour grant is not.
    func testALeaseOverTheDefaultIsAuditedWithItsCapAndDeadline() async throws {
        let audit = InMemoryAuditLog()
        let mgr = AttachManager(server: fullServer(), audit: audit, maxLease: TimeInterval(LeaseCap.maxSecs))
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: mgr)
        let r = await post(ep, ownerBody(ttl: LeaseCap.ownerMaxSecs))
        XCTAssertEqual(r.status, 202, String(decoding: r.body, as: UTF8.self))
        XCTAssertEqual(audit.entries.count, 1)
        let entry = try XCTUnwrap(audit.entries.first)
        XCTAssertEqual(entry["event"]?.stringValue, "lease_over_default")
        XCTAssertEqual(entry["profile"]?.stringValue, "owner")
        XCTAssertEqual(entry["cap_secs"]?.intValue, LeaseCap.ownerMaxSecs)
        let deadline = try XCTUnwrap(entry["expires_at_epoch_secs"]?.intValue)
        XCTAssertEqual(Double(deadline), Date().addingTimeInterval(Double(LeaseCap.ownerMaxSecs)).timeIntervalSince1970, accuracy: 5)
        let short = await post(ep, secretBody(ttl: LeaseCap.defaultSecs))
        XCTAssertEqual(short.status, 202)
        XCTAssertEqual(audit.entries.count, 1)
        for g in await mgr.list() { await mgr.revoke(g.id) }
    }

    /// An unknown profile is refused before the TTL is checked: on POST /attach, and in `AttachManager.create`
    /// (where the TTL check used to run first). No `max_ttl_secs` is sent for the profile error.
    func testAnUnknownProfileWinsOverAnOverLongTTL() async throws {
        let (ep, mgr) = endpoint(maxLease: Double(LeaseCap.maxSecs))
        let r = await post(ep, ["runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x",
                                "ttl_secs": 999_999_999, "profile": "sandbox"])
        XCTAssertEqual(r.status, 400)
        let j = decodeJSON(r.body)
        XCTAssertEqual(j["error"]?.stringValue, ToolProfile.rejectionMessage)
        XCTAssertNil(j["max_ttl_secs"])
        let req = AttachManager.Request(runtime: URL(string: "ws://127.0.0.1:9")!, session: "s", profile: .owner,
                                        ttl: 999_999_999, secret: "x", requestedProfile: "sandbox")
        do {
            _ = try await mgr.create(req, principal: "a@b")
            XCTFail("an unknown profile was accepted")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .badRequest(ToolProfile.rejectionMessage))
        }
    }

    private func ownerBody(ttl: Int) -> JSONValue {
        ["runtime": "ws://127.0.0.1:9", "session": "s", "secret": "x", "ttl_secs": .number(Double(ttl)), "profile": "owner"]
    }

    // MARK: the runtime's answer

    private func adminBody() -> JSONValue {
        ["runtime": "ws://127.0.0.1:9", "session": "s", "admin_credential": "cred", "ttl_secs": 604_800]
    }

    /// A 201 above 24 h is never refused by the daemon: the stored deadline is the shorter of the request and
    /// what the runtime reported (the runtime refuses an over-ceiling lease itself, with a 400).
    func testAShorterEqualOrLongerRuntimeLeaseAboveTwentyFourHoursIsAccepted() async {
        let cases: [(reported: Int, expected: Int)] = [
            (604_799, 604_799), (601_200, 601_200), (3600, 3600),   // shorter: follows the runtime
            (604_800, 604_800),                                     // equal
            (700_000, 604_800),                                     // longer: never past the request
        ]
        for c in cases {
            let (ep, mgr) = endpoint(maxLease: 604_800, mint: { _, _, _, _ in ("sec", TimeInterval(c.reported)) })
            let r = await post(ep, adminBody())
            XCTAssertEqual(r.status, 202, "\(c.reported)")
            let left = decodeJSON(r.body)["expires_in_secs"]?.intValue ?? -1
            XCTAssertTrue(left <= c.expected && left >= c.expected - 5, "\(c.reported): \(left)")
            for g in await mgr.list() { await mgr.revoke(g.id) }
        }
    }

    func testAMissingOrInvalidExpiresInIsTheRequestedLeaseCappedAtTwentyFourHours() async throws {
        let stub = try StubHTTPServer { _ in HTTPResponse(status: 201, body: Data(#"{"secret":"attach-1"}"#.utf8)) }
        defer { stub.stop() }
        let (ep, mgr) = endpoint(maxLease: 604_800)
        let r = await post(ep, ["runtime": .string("ws://127.0.0.1:\(stub.port)"), "session": "s",
                                "admin_credential": "cred", "ttl_secs": 604_800])
        XCTAssertEqual(r.status, 202, String(decoding: r.body, as: UTF8.self))
        let left = decodeJSON(r.body)["expires_in_secs"]?.intValue ?? -1
        XCTAssertTrue(left <= 86_400 && left >= 86_395, "\(left)")
        for g in await mgr.list() { await mgr.revoke(g.id) }
        let absent: JSONValue = ["secret": "s"]
        XCTAssertEqual(AttachManager.grantedLease(from: absent, requested: 604_800), 86_400)
        XCTAssertEqual(AttachManager.grantedLease(from: ["expires_in_secs": 0], requested: 604_800), 86_400)
        XCTAssertEqual(AttachManager.grantedLease(from: ["expires_in_secs": "7d"], requested: 604_800), 86_400)
        XCTAssertEqual(AttachManager.grantedLease(from: ["expires_in_secs": 604_799], requested: 604_800), 604_799)
        XCTAssertEqual(AttachManager.grantedLease(from: absent, requested: 3600), 3600)   // below 24 h: the request
    }

    func testALeaseOfTwentyFourHoursOrLessKeepsTheMinRule() async {
        let (ep, mgr) = endpoint(maxLease: 604_800, mint: { _, _, _, _ in ("sec", 3599) })
        let r = await post(ep, ["runtime": "ws://127.0.0.1:9", "session": "s", "admin_credential": "cred", "ttl_secs": 86_400])
        XCTAssertEqual(r.status, 202)
        XCTAssertEqual(decodeJSON(r.body)["expires_in_secs"]?.intValue.map { $0 <= 3599 }, true)
        for g in await mgr.list() { await mgr.revoke(g.id) }
    }

    private func ownerAdminBody() -> JSONValue {
        ["runtime": "ws://127.0.0.1:9", "session": "s", "admin_credential": "cred",
         "ttl_secs": .number(Double(LeaseCap.ownerMaxSecs)), "profile": "owner"]
    }

    /// An owner lease minted by the runtime is stored at the shorter of the 30-day request and the runtime's
    /// `expires_in_secs`. Without a positive field it is min(request, 24h).
    func testOwnerAdminMintStoresTheRuntimeLeaseOrTheRequestUpToTwentyFourHours() async throws {
        // Shorter than 30 days, through the real HTTP stub so the `expires_in_secs` parse in grantedLease runs.
        let shorter = try await ownerMintThroughStub(#"{"secret":"attach-owner","expires_in_secs":604799}"#)
        XCTAssertTrue(shorter <= 604_799 && shorter >= 604_794, "shorter: \(shorter)")
        // Zero is not a positive lease: min(request, 24h).
        let zero = try await ownerMintThroughStub(#"{"secret":"attach-owner","expires_in_secs":0}"#)
        XCTAssertTrue(zero <= 86_400 && zero >= 86_395, "zero: \(zero)")
        let cases: [(reported: Int, expected: Int)] = [
            (2_592_000, 2_592_000),      // equal
            (2_700_000, 2_592_000),      // longer: never past the request
        ]
        for c in cases {
            let (ep, mgr) = endpoint(maxLease: Double(LeaseCap.maxSecs), mint: { _, _, _, _ in ("sec", TimeInterval(c.reported)) })
            let r = await post(ep, ownerAdminBody())
            XCTAssertEqual(r.status, 202, "\(c.reported)")
            let left = decodeJSON(r.body)["expires_in_secs"]?.intValue ?? -1
            XCTAssertTrue(left <= c.expected && left >= c.expected - 5, "\(c.reported): \(left)")
            for g in await mgr.list() { await mgr.revoke(g.id) }
        }
        let stub = try StubHTTPServer { _ in HTTPResponse(status: 201, body: Data(#"{"secret":"attach-owner"}"#.utf8)) }
        defer { stub.stop() }
        let (ep, mgr) = endpoint(maxLease: Double(LeaseCap.maxSecs))
        let r = await post(ep, ["runtime": .string("ws://127.0.0.1:\(stub.port)"), "session": "s",
                                "admin_credential": "cred", "ttl_secs": .number(Double(LeaseCap.ownerMaxSecs)), "profile": "owner"])
        XCTAssertEqual(r.status, 202, String(decoding: r.body, as: UTF8.self))
        let left = decodeJSON(r.body)["expires_in_secs"]?.intValue ?? -1
        XCTAssertTrue(left <= 86_400 && left >= 86_395, "absent field: \(left)")
        for g in await mgr.list() { await mgr.revoke(g.id) }
    }

    /// Mints an owner lease from a runtime stub that answers 201 with `body`, and returns the lease granted.
    private func ownerMintThroughStub(_ body: String) async throws -> Int {
        let stub = try StubHTTPServer { _ in HTTPResponse(status: 201, body: Data(body.utf8)) }
        defer { stub.stop() }
        let (ep, mgr) = endpoint(maxLease: Double(LeaseCap.maxSecs))
        let r = await post(ep, ["runtime": .string("ws://127.0.0.1:\(stub.port)"), "session": "s",
                                "admin_credential": "cred", "ttl_secs": .number(Double(LeaseCap.ownerMaxSecs)), "profile": "owner"])
        XCTAssertEqual(r.status, 202, String(decoding: r.body, as: UTF8.self))
        for g in await mgr.list() { await mgr.revoke(g.id) }
        return decodeJSON(r.body)["expires_in_secs"]?.intValue ?? -1
    }

    private func lendThroughRuntime400(_ body: String, ttl: Int = 604_800) async throws -> HTTPResponse {
        let stub = try StubHTTPServer { _ in HTTPResponse(status: 400, body: Data(body.utf8)) }
        defer { stub.stop() }
        let (ep, _) = endpoint(maxLease: 604_800)
        return await post(ep, ["runtime": .string("ws://127.0.0.1:\(stub.port)"), "session": "s",
                               "admin_credential": "cred", "ttl_secs": .number(Double(ttl))])
    }

    func testARuntime400WithItsCapBecomesOurOwn400WithTheField() async throws {
        let r = try await lendThroughRuntime400(#"{"error":"x","max_ttl_secs":86400}"#)
        XCTAssertEqual(r.status, 400)
        let j = decodeJSON(r.body)
        XCTAssertEqual(j["error"]?.stringValue, "the runtime allows a lease of at most 86400 seconds")
        XCTAssertEqual(j["max_ttl_secs"]?.intValue, 86_400)
        XCTAssertEqual(j["max_ttl_profile"]?.stringValue, "runtime")
    }

    func testAnUnusableRuntimeCapKeepsToday502() async throws {
        let bad = [#"{"max_ttl_secs":"86400"}"#, #"{"max_ttl_secs":-5}"#, #"{"max_ttl_secs":0}"#, #"{"max_ttl_secs":3.5}"#,
                   #"{"max_ttl_secs":18446744073709551616}"#, #"{"max_ttl_secs":31536001}"#, #"{"max_ttl_secs":604800}"#,
                   #"{"max_ttl_secs":999999}"#, "not json", ""]
        for body in bad {
            let r = try await lendThroughRuntime400(body)
            XCTAssertEqual(r.status, 502, body)
            XCTAssertNil(decodeJSON(r.body)["max_ttl_secs"], body)
            XCTAssertEqual(decodeJSON(r.body)["error"]?.stringValue,
                           "runtime refused to mint (HTTP 400): the runtime rejected the request; check the session id and the requested lifetime", body)
        }
    }

    func testRuntimeCapParserOnlyTakesWholeSecondsInRange() {
        XCTAssertEqual(AttachManager.runtimeCap(from: Data(#"{"max_ttl_secs":1}"#.utf8)), 1)
        XCTAssertEqual(AttachManager.runtimeCap(from: Data(#"{"max_ttl_secs":31536000}"#.utf8)), 31_536_000)
        XCTAssertNil(AttachManager.runtimeCap(from: Data(#"{"max_ttl_secs":31536001}"#.utf8)))
        XCTAssertNil(AttachManager.runtimeCap(from: Data(#"[1]"#.utf8)))
    }
}
