import Foundation
import XCTest
@testable import InstanceMCPCore

/// Shared conformance vectors in `conformance/` (repo root). The Swift
/// implementation is the behavioural oracle; the Linux Rust port
/// (`poc/reverse-attach-linux`) runs the same files in its `cargo test`, so a
/// change to either side that alters behaviour fails one of the two suites.
/// Edit a vector only when the behaviour change is intended on **both** sides.
/// Load `conformance/<name>` from the repo root as a JSON object.
func loadConformanceVector(_ name: String) throws -> [String: Any] {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // InstanceMCPCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // repo root
    let data = try Data(contentsOf: root.appendingPathComponent("conformance/\(name)"))
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

final class ConformanceVectorTests: XCTestCase {
    private func load(_ name: String) throws -> [String: Any] { try loadConformanceVector(name) }

    func testAuthPolicyVectors() throws {
        let doc = try load("auth_vectors.json")
        let cases = try XCTUnwrap(doc["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 16)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let config = c["config"] as? [String: Any] ?? [:]
            let policy = AuthPolicy(
                allowedLogins: Set(config["allowedLogins"] as? [String] ?? []),
                bearerToken: config["bearerToken"] as? String,
                allowLocalUnauthenticated: config["allowLocalUnauthenticated"] as? Bool ?? false)
            if c["validate"] as? String == "error" {
                XCTAssertThrowsError(try policy.validate(), name)
                continue
            }
            var headers: [String: String] = [:]
            for (k, v) in c["headers"] as? [String: String] ?? [:] { headers[k.lowercased()] = v }
            let got = policy.decide(headers: headers,
                                    remoteIsLoopback: c["remoteIsLoopback"] as? Bool ?? false)
            let expect = c["expect"] as? [String: String] ?? [:]
            if let principal = expect["allow"] {
                XCTAssertEqual(got, .allow(principal: principal), name)
            } else if let reason = expect["deny"] {
                // A login refused by the allow list is `forbidden` (403); the shared vectors keep one `deny` key for it.
                let isLoginRefusal = reason.hasPrefix("login ") && reason.hasSuffix(" not allowed")
                let want: AuthPolicy.Decision = isLoginRefusal ? .forbidden(reason: reason) : .deny(reason: reason)
                XCTAssertEqual(got, want, name)
            } else {
                XCTFail("\(name): vector has no expect")
            }
        }
    }

    /// The owner lifetime cap in `owner_runtime_vectors.json` (`owner_ttl_cap`) must equal
    /// `AttachManager.ownerGrantMaxSeconds`, and the create path must refuse what the table refuses.
    func testOwnerTTLCapVectors() throws {
        let doc = try load("owner_runtime_vectors.json")
        let cap = try XCTUnwrap(doc["owner_ttl_cap"] as? [String: Any])
        let max = try XCTUnwrap(cap["max_seconds"] as? Int)
        XCTAssertEqual(AttachManager.ownerGrantMaxSeconds, TimeInterval(max))
        XCTAssertEqual(max, 31_536_000)
        let cases = try XCTUnwrap(cap["cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 5)
        for c in cases {
            let ttl = try XCTUnwrap(c["ttl_secs"] as? Int)
            let expect = try XCTUnwrap(c["expect"] as? String)
            XCTAssertEqual(AttachManager.ttlAllowed(TimeInterval(ttl), for: .owner), expect == "allow",
                           "owner ttl \(ttl)")
        }
        // Observe keeps its 24 h cap (Q3).
        XCTAssertTrue(AttachManager.ttlAllowed(AttachManager.maxTTL, for: .observe))
        XCTAssertFalse(AttachManager.ttlAllowed(AttachManager.maxTTL + 1, for: .observe))
    }

    /// A 366-day owner request is a 400 before the presence check and before any mint.
    func testA366DayOwnerRequestIsRefusedBeforeTheGate() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mint = MintCounter()
        let mgr = AttachManager(server: fullServer(), ownerGate: gate, mint: mint.mint)
        do {
            _ = try await mgr.createOwner(
                AttachManager.Request(runtime: URL(string: "wss://127.0.0.1:9")!, session: "cap366",
                                      profile: .owner, ttl: 366 * 24 * 3600,
                                      secret: nil, adminCredential: "fake-admin"),
                principal: "a@b")
            XCTFail("a 366-day owner grant must be refused")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .badRequest("ttl_secs must be 1...31536000"))
        }
        XCTAssertEqual(gate.callCount, 0)
        XCTAssertEqual(mint.count, 0)
    }

    func testReverseAttachVectors() throws {
        let doc = try load("reverse_attach_vectors.json")
        let terminals: [String: ReverseAttachClient.Terminal] = [
            "grantExpired": .grantExpired, "replaced": .replaced,
            "sessionEnded": .sessionEnded, "revoked": .revoked,
        ]
        var n = 0
        for c in try XCTUnwrap(doc["close_code"] as? [[String: Any]]) {
            n += 1
            let code = try XCTUnwrap(c["code"] as? Int)
            let expect = c["expect"] as? [String: Any] ?? [:]
            let want: ReverseAttachClient.Disposition =
                (expect["stop"] as? String).map { .stop(terminals[$0]!) } ?? .redial
            XCTAssertEqual(ReverseAttachClient.disposition(closeCode: code), want, "close \(code)")
        }
        for c in try XCTUnwrap(doc["handshake_status"] as? [[String: Any]]) {
            n += 1
            let status = try XCTUnwrap(c["status"] as? Int)
            let expect = c["expect"] as? [String: Any] ?? [:]
            let want: ReverseAttachClient.Disposition =
                (expect["stop_rejected"] as? Int).map { .stop(.handshakeRejected($0)) } ?? .redial
            XCTAssertEqual(ReverseAttachClient.disposition(handshakeStatus: status), want,
                           "handshake \(status)")
        }
        for c in try XCTUnwrap(doc["attach_url"] as? [[String: String]]) {
            n += 1
            let config = ReverseAttachClient.Config(
                runtime: URL(string: c["runtime"]!)!, session: c["session"]!, secret: "x",
                profile: .observe, deadline: Date(), computerId: c["computer_id"])
            XCTAssertEqual(config.attachURL.absoluteString, c["expect"])
        }
        for c in try XCTUnwrap(doc["computer_id_derive"] as? [[String: String]]) {
            n += 1
            let got = ComputerIdentity.derive(hostname: c["hostname"]!, machineId: c["machine_id"]!)
            XCTAssertEqual(got, c["expect"])
            XCTAssertTrue(ComputerIdentity.isValid(got), got)
        }
        for c in try XCTUnwrap(doc["computer_id_validation"] as? [[String: Any]]) {
            n += 1
            let id = try XCTUnwrap(c["id"] as? String)
            let valid = try XCTUnwrap(c["valid"] as? Bool)
            XCTAssertEqual(ComputerIdentity.isValid(id), valid, "computer_id \(id)")
        }
        for c in try XCTUnwrap(doc["mint_error_hints"] as? [[String: Any]]) {
            n += 1
            let status = try XCTUnwrap(c["status"] as? Int)
            let want = try XCTUnwrap(c["hint"] as? String)
            XCTAssertEqual(AttachManager.mintHint(status), want, "mint_error_hints \(status)")
        }
        for c in try XCTUnwrap(doc["mint_response"] as? [[String: Any]]) {
            n += 1
            let name = c["name"] as? String ?? "?"
            let status = try XCTUnwrap(c["status"] as? Int, name)
            let body = try XCTUnwrap(c["body"] as? String, name)
            let credential = try XCTUnwrap(c["credential"] as? String, name)
            let requestedTTL = try XCTUnwrap(c["requested_ttl"] as? Int, name)
            let expect = try XCTUnwrap(c["expect"] as? [String: Any], name)
            if expect["reject"] as? Bool == true {
                XCTAssertThrowsError(
                    try AttachManager.parseMintResponse(
                        status: status,
                        data: Data(body.utf8),
                        credential: credential,
                        requestedTTL: TimeInterval(requestedTTL)),
                    name)
            } else {
                let wantSecret = try XCTUnwrap(expect["secret"] as? String, name)
                let wantTTL = try XCTUnwrap(expect["expires_in_secs"] as? Int, name)
                let got = try AttachManager.parseMintResponse(
                    status: status,
                    data: Data(body.utf8),
                    credential: credential,
                    requestedTTL: TimeInterval(requestedTTL))
                XCTAssertEqual(got.secret, wantSecret, name)
                XCTAssertEqual(Int(got.expiresIn), wantTTL, name)
            }
        }
        XCTAssertGreaterThanOrEqual(n, 40)
    }

    func testMintValidationVectors() throws {
        let doc = try load("reverse_attach_vectors.json")
        let cases = try XCTUnwrap(doc["mint_validation"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let runtime = try XCTUnwrap(c["runtime"] as? String, name)
            let session = try XCTUnwrap(c["session"] as? String, name)
            let credential = try XCTUnwrap(c["credential"] as? String, name)
            switch c["expect"] as? String {
            case "accept":
                XCTAssertNoThrow(
                    try AttachManager.validateMintInputs(
                        runtime: runtime, session: session, credential: credential),
                    name)
            case "reject":
                XCTAssertThrowsError(
                    try AttachManager.validateMintInputs(
                        runtime: runtime, session: session, credential: credential),
                    name
                ) { error in
                    let text = (error as? AttachManager.Failure)?.description ?? "\(error)"
                    XCTAssertFalse(text.contains(credential), "\(name): error echoed credential")
                }
            default:
                XCTFail("\(name): vector has no accept/reject expectation")
            }
        }
    }

    /// `profile_vectors.json` (#59): names, default, mapping, rejection, persisted-grant
    /// resolution, membership and classes. The upstream half against a live fake is in
    /// `BrowserProfileTests`.
    func testProfileVectors() async throws {
        let doc = try load("profile_vectors.json")
        XCTAssertEqual(doc["profiles"] as? [String], ToolProfile.allCases.map(\.rawValue))
        XCTAssertEqual(doc["default_profile"] as? String, ToolProfile.defaultProfile.rawValue)
        XCTAssertEqual(doc["rejection_message"] as? String, ToolProfile.rejectionMessage)
        XCTAssertEqual(doc["owner_local_only_message"] as? String, AttachManager.ownerLocalOnlyMessage)
        let retired = try XCTUnwrap(doc["retired_warning"] as? String)
        XCTAssertEqual(retired, ToolProfile.retiredWarning)

        // Classes and the served catalog.
        let served = ToolCatalog.local(agentVersion: "test").map(\.name)
        let local = try XCTUnwrap((doc["local_tools"] as? [String: [String]])?["macos"])
        XCTAssertEqual(Set(served), Set(local))
        XCTAssertEqual(served.count, local.count)
        let classes = try XCTUnwrap((doc["tool_class"] as? [String: [String: [String]]])?["macos"])
        var want: [String: ToolProfile.ToolClass] = [:]
        for (cls, tools) in classes {
            let c = try XCTUnwrap(ToolProfile.ToolClass(rawValue: cls), cls)
            for t in tools { want[t] = c }
        }
        XCTAssertEqual(ToolProfile.localToolClass, want)

        // Membership.
        let fixture = try XCTUnwrap(doc["upstream_fixture"] as? [String])
        let unlisted = try XCTUnwrap(doc["unlisted_upstream"] as? [String])
        XCTAssertEqual(fixture.count, 32)
        let servedSpec = try XCTUnwrap(doc["served"] as? [String: [String: Any]])
        XCTAssertEqual(Set(servedSpec.keys), Set(ToolProfile.allCases.map(\.rawValue)))
        for profile in ToolProfile.allCases {
            let spec = try XCTUnwrap(servedSpec[profile.rawValue])
            let wantLocal = spec["local"] as? String == "all" ? local : (spec["local"] as? [String] ?? [])
            XCTAssertEqual(Set(local.filter(profile.allows)), Set(wantLocal), profile.rawValue)
            let upstream = fixture + unlisted
            let wantUp = spec["upstream"] as? String == "all" ? upstream : (spec["upstream"] as? [String] ?? [])
            XCTAssertEqual(Set(upstream.filter(profile.allows)), Set(wantUp), profile.rawValue)
            XCTAssertEqual(profile.isShellEquivalent, spec["shell_equivalent"] as? Bool, profile.rawValue)
        }

        // Attach requests through the real endpoint.
        let cases = try XCTUnwrap(doc["attach_requests"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 14)
        for (i, c) in cases.enumerated() {
            let name = c["name"] as? String ?? "?"
            let mgr = AttachManager(server: fullServer(), ownerGate: FakeOwnerGate())
            let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: mgr)
            var body = c["body"] as? [String: Any] ?? [:]
            body["runtime"] = "wss://127.0.0.1:9"; body["session"] = "v\(i)"; body["secret"] = "s"; body["legacy_slot"] = true
            let data = try JSONSerialization.data(withJSONObject: body)
            let r = await ep.handle(HTTPRequest(method: "POST", path: "/attach", query: nil,
                headers: ["content-type": "application/json", "tailscale-user-login": "a@b", "x-forwarded-for": "100.1.1.1"],
                body: data), remoteIsLoopback: true)
            let expect = try XCTUnwrap(c["expect"] as? [String: Any], name)
            XCTAssertEqual(Int(r.status), expect["status"] as? Int, name)
            let got = decodeJSON(r.body)
            if expect["status"] as? Int == 400 {
                XCTAssertEqual(got["error"]?.stringValue, ToolProfile.rejectionMessage, name)
                continue
            }
            if expect["status"] as? Int == 403 {
                XCTAssertEqual(got["error"]?.stringValue, doc["owner_local_only_message"] as? String, name)
                let listed = await mgr.list()
                XCTAssertEqual(listed.count, 0, name)
                continue
            }
            XCTAssertEqual(got["profile"]?.stringValue, expect["profile"] as? String, name)
            XCTAssertEqual(got["requested_profile"]?.stringValue, expect["requested_profile"] as? String, name)
            if expect["warning"] as? Bool == true {
                XCTAssertEqual(got["warning"]?.stringValue, retired, name)
            } else {
                XCTAssertNil(got["warning"], name)
            }
            if let id = got["id"]?.stringValue { await mgr.revoke(id) }
        }

        // Persisted rows.
        for c in try XCTUnwrap(doc["persisted_grants"] as? [[String: Any]]) {
            let name = c["name"] as? String ?? "?"
            let stored = try XCTUnwrap(c["stored"] as? [String: String], name)
            let expect = try XCTUnwrap(c["expect"] as? [String: Any], name)
            let r = ToolProfile.resolve(stored: stored["profile"]!, requested: stored["requested_profile"])
            if expect["outcome"] as? String == "drop" {
                XCTAssertNil(r, name)
                continue
            }
            let got = try XCTUnwrap(r, name)
            XCTAssertEqual(got.profile.rawValue, expect["profile"] as? String, name)
            XCTAssertEqual(got.requested, expect["requested_profile"] as? String, name)
            XCTAssertEqual(got.warning, expect["warning"] as? Bool == true ? retired : nil, name)
        }
    }

    func testReverseAttachGrantStatusTimestampsVector() throws {
        let doc = try load("reverse_attach_vectors.json")
        let cases = try XCTUnwrap(doc["grant_status_timestamps"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 3)
        let now = Date()
        for c in cases {
            let epoch = try XCTUnwrap(c["epoch_secs"] as? TimeInterval)
            let wantISO = try XCTUnwrap(c["iso8601"] as? String)
            let grant = AttachManager.Grant(
                id: "grant-test",
                runtime: URL(string: "wss://127.0.0.1:9")!,
                session: "s1",
                profile: .observe,
                requestedProfile: "observe",
                warning: nil,
                principal: "a@b",
                createdAt: now,
                expiresAt: now.addingTimeInterval(60),
                state: .waitingToRedial(seconds: 5),
                reconnectAttempts: 2,
                lastConnectedAt: Date(timeIntervalSince1970: epoch)
            )
            let json = grant.json
            XCTAssertEqual(json["last_connected_at"]?.stringValue, wantISO)
            XCTAssertEqual(json["reconnect_attempts"]?.intValue, 2)
            XCTAssertEqual(json["redial_in_secs"]?.intValue, 5)
        }
    }

    func testPairingCodeVectors() async throws {
        let doc = try load("pairing_code_vectors.json")
        let defaultCodeTTL = try XCTUnwrap(doc["default_code_ttl_secs"] as? Int)
        let prefix = try XCTUnwrap(doc["code_prefix"] as? String)
        let randomBytes = try XCTUnwrap(doc["code_random_bytes"] as? Int)
        let maxSeconds = try XCTUnwrap(doc["owner_grant_max_seconds"] as? Int)
        let messages = try XCTUnwrap(doc["messages"] as? [String: String])

        XCTAssertEqual(Int(AttachManager.defaultPairingCodeTTL), defaultCodeTTL)
        XCTAssertEqual(Int(AttachManager.ownerGrantMaxSeconds), maxSeconds)
        XCTAssertEqual(messages["owner_local_only"], AttachManager.ownerLocalOnlyMessage)
        XCTAssertEqual(messages["pairing_code_invalid"], AttachManager.Failure.pairingCodeInvalid.description)

        let mgr = AttachManager(server: fullServer(), ownerGate: FakeOwnerGate(.allowed))
        let created = try await mgr.createOwnerPairingCode(ttl: 60, sessionHint: "sess-a")
        XCTAssertTrue(created.code.hasPrefix(prefix))
        let hexSuffix = String(created.code.dropFirst(prefix.count))
        XCTAssertEqual(hexSuffix.count, randomBytes * 2)
        XCTAssertTrue(hexSuffix.allSatisfy { $0.isHexDigit && (!$0.isLetter || $0.isLowercase) })

        // Verify direct_tailnet_required message on non-direct /attach with pairing_code.
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: mgr)
        let reqBody = try JSONSerialization.data(withJSONObject: [
            "pairing_code": created.code,
            "runtime": "wss://127.0.0.1:9",
            "session": "sess-a",
        ])
        let nonDirectResp = await ep.handle(
            HTTPRequest(method: "POST", path: "/attach", query: nil,
                        headers: ["content-type": "application/json"], body: reqBody),
            remoteIsLoopback: false)
        XCTAssertEqual(nonDirectResp.status, 403)
        XCTAssertEqual(decodeJSON(nonDirectResp.body)["error"]?.stringValue, messages["direct_tailnet_required"])

        // Verify session_mismatch message on mismatched session redemption.
        let mismatchReq = AttachManager.Request(
            runtime: URL(string: "wss://127.0.0.1:9")!,
            session: "sess-b",
            profile: .owner,
            ttl: 60,
            secret: "s",
            adminCredential: "fake-admin")
        do {
            _ = try await mgr.redeemOwnerPairingCode(created.code, request: mismatchReq, principal: "a@b")
            XCTFail("mismatched session must be rejected")
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, .badRequest(messages["session_mismatch"] ?? ""))
        }
    }
}
