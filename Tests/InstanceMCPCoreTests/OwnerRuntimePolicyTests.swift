import Foundation
import XCTest
@testable import InstanceMCPCore

/// The Swift oracle for `conformance/owner_runtime_vectors.json`, which the Rust
/// `owner_auth` test reads too. The vector file is not edited to fit the code.
final class OwnerRuntimePolicyTests: XCTestCase {
    func testRefusalMessageMatchesConformanceVector() throws {
        let doc = try loadConformanceVector("owner_runtime_vectors.json")
        XCTAssertEqual(doc["refusal_message"] as? String, OwnerRuntimePolicy.refusalMessage)
    }

    func testEveryVectorCaseMatchesTheAllowList() throws {
        let doc = try loadConformanceVector("owner_runtime_vectors.json")
        let cases = try XCTUnwrap(doc["cases"] as? [[String: String]])
        XCTAssertGreaterThanOrEqual(cases.count, 20)
        for c in cases {
            let runtime = try XCTUnwrap(c["runtime"])
            let expect = try XCTUnwrap(c["expect"])
            let got = OwnerRuntimePolicy.allowedString(runtime)
            XCTAssertEqual(got, expect == "allow", "\(runtime) expected \(expect)")
        }
    }

    func testIdentityPathVectorsMatchPolicy() throws {
        let doc = try loadConformanceVector("owner_runtime_vectors.json")
        let cases = try XCTUnwrap(doc["identity_cases"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 8)
        for c in cases {
            let runtime = try XCTUnwrap(c["runtime"] as? String)
            let verified = try XCTUnwrap(c["tailnet_verified"] as? Bool)
            let expect = try XCTUnwrap(c["expect"] as? String)
            let url = try XCTUnwrap(URL(string: runtime))
            let got = OwnerRuntimePolicy.allowed(url, tailnetHostVerified: verified)
            XCTAssertEqual(got, expect == "allow", "\(runtime) (verified=\(verified)) expected \(expect)")
        }
    }

    /// C4: a refused owner runtime is a 400 before the gate is asked and before anything is minted.
    func testARefusedOwnerRuntimeIsRejectedBeforeTheGate() async {
        for runtime in ["ws://127.0.0.1:9", "wss://pod.example.test", "wss://user@127.0.0.1:9"] {
            let gate = FakeOwnerGate(.allowed)
            let mint = MintCounter()
            let mgr = AttachManager(server: fullServer(), ownerGate: gate, mint: mint.mint)
            do {
                _ = try await mgr.createOwner(
                    AttachManager.Request(runtime: URL(string: runtime)!, session: "c4", profile: .owner,
                                          ttl: 60, secret: nil, adminCredential: "fake-admin"),
                    principal: "a@b")
                XCTFail("\(runtime) must be refused")
            } catch let f as AttachManager.Failure {
                XCTAssertEqual(f, .badRequest(OwnerRuntimePolicy.refusalMessage), runtime)
            } catch {
                XCTFail("unexpected \(error)")
            }
            XCTAssertEqual(gate.callCount, 0, runtime)
            XCTAssertEqual(mint.count, 0, runtime)
        }
    }

    /// C6: the allow-list never applies to observe, so the same loopback ws:// runtime still attaches.
    func testObserveIsNotCheckedAgainstTheAllowList() async throws {
        let mgr = AttachManager(server: fullServer())
        let g = try await mgr.create(
            AttachManager.Request(runtime: URL(string: "ws://127.0.0.1:9")!, session: "c6", profile: .observe,
                                  ttl: 60, secret: "fake-secret", adminCredential: nil, legacySlot: true),
            principal: "a@b")
        XCTAssertEqual(g.profile, .observe)
        await mgr.revoke(g.id)
    }
}
