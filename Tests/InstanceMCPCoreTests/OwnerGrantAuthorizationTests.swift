import Foundation
import LocalAuthentication
import XCTest
@testable import InstanceMCPCore

/// an owner grant needs a presence check before it is minted, dialled or persisted.
/// Owner grants are not resumed after a restart. Every test here
/// uses a fake gate, a fake notifier and a temporary store. None calls LocalAuthentication or the Keychain.
final class OwnerGrantAuthorizationTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("owner-auth-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func store(_ secrets: SecretStore = InMemorySecretStore()) -> FileGrantStore {
        FileGrantStore(url: dir.appendingPathComponent("grants.json"), secrets: secrets)
    }

    private var recordFile: URL { dir.appendingPathComponent("grants.json") }

    private func expectFailure<T>(_ expected: AttachManager.Failure, _ body: () async throws -> T,
                                  file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let f as AttachManager.Failure {
            XCTAssertEqual(f, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
    }

    // MARK: A1 outcome mapping

    func testLAErrorCodesMapToOutcomes() {
        typealias Gate = LocalAuthOwnerGate
        XCTAssertEqual(Gate.outcome(success: true, errorCode: nil), .allowed)
        XCTAssertEqual(Gate.outcome(success: false, errorCode: LAError.Code.userCancel.rawValue), .cancelled)
        XCTAssertEqual(Gate.outcome(success: false, errorCode: LAError.Code.systemCancel.rawValue), .cancelled)
        XCTAssertEqual(Gate.outcome(success: false, errorCode: LAError.Code.appCancel.rawValue), .cancelled)
        XCTAssertEqual(Gate.outcome(success: false, errorCode: LAError.Code.authenticationFailed.rawValue), .denied)
        XCTAssertEqual(Gate.outcome(success: false, errorCode: LAError.Code.userFallback.rawValue), .denied)
        XCTAssertEqual(Gate.outcome(success: false, errorCode: LAError.Code.passcodeNotSet.rawValue), .unavailable)
        XCTAssertEqual(Gate.outcome(success: false, errorCode: LAError.Code.biometryNotAvailable.rawValue), .unavailable)
        XCTAssertEqual(Gate.outcome(success: false, errorCode: LAError.Code.notInteractive.rawValue), .unavailable)
        XCTAssertEqual(Gate.outcome(success: false, errorCode: nil), .unavailable)
        XCTAssertEqual(Gate.outcome(success: false, errorCode: 999_999), .unavailable)
    }

    // MARK: A2-A3 denied, cancelled, unavailable on create

    func testDeniedOwnerCreateMintsNothingAndPersistsNothing() async {
        let gate = FakeOwnerGate(.denied)
        let mint = MintCounter()
        let notes = RecordingGrantNotifier()
        let mgr = AttachManager(server: fullServer(), ownerGate: gate, notifier: notes,
                                mint: mint.mint, store: store())
        await expectFailure(.notAuthorized(.denied)) {
            try await mgr.createOwner(ownerRequest("s2", secret: nil, admin: "fake-admin"), principal: "a@b")
        }
        XCTAssertEqual(gate.callCount, 1)
        XCTAssertEqual(mint.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordFile.path))
        XCTAssertEqual(notes.recorded, [])
        let listed = await mgr.list()
        XCTAssertTrue(listed.isEmpty)
    }

    func testCancelledAndUnavailableOwnerCreatesFailTheSameWay() async {
        for outcome in [OwnerPresenceOutcome.cancelled, .unavailable] {
            let gate = FakeOwnerGate(outcome)
            let mint = MintCounter()
            let notes = RecordingGrantNotifier()
            let mgr = AttachManager(server: fullServer(), ownerGate: gate, notifier: notes,
                                    mint: mint.mint, store: store())
            await expectFailure(.notAuthorized(outcome)) {
                try await mgr.createOwner(ownerRequest("s3", secret: nil, admin: "fake-admin"), principal: "a@b")
            }
            XCTAssertEqual(mint.count, 0, "\(outcome)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: recordFile.path), "\(outcome)")
            XCTAssertEqual(notes.recorded, [], "\(outcome)")
        }
    }

    // MARK: A4 allowed create

    func testAllowedOwnerCreateMintsPersistsAndNotifiesOnce() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mint = MintCounter()
        let notes = RecordingGrantNotifier()
        let secrets = InMemorySecretStore()
        let mgr = AttachManager(server: fullServer(), ownerGate: gate, notifier: notes,
                                mint: mint.mint, store: store(secrets))
        let g = try await mgr.createOwner(ownerRequest("s4", secret: nil, admin: "fake-admin"), principal: "a@b")
        XCTAssertEqual(gate.callCount, 1)
        XCTAssertEqual(mint.count, 1)
        XCTAssertEqual(g.profile, .owner)
        XCTAssertTrue(secrets.accounts.isEmpty, "an owner secret reached the secret store")
        XCTAssertEqual(notes.recorded, ["created owner s4 a@b"])
        await mgr.revoke(g.id)
    }

    // MARK: A5 default gate

    func testTheDefaultGateRefusesOwnerGrants() async {
        let mint = MintCounter()
        let mgr = AttachManager(server: fullServer(), mint: mint.mint)
        await expectFailure(.notAuthorized(.unavailable)) {
            try await mgr.createOwner(ownerRequest("s5", secret: nil, admin: "fake-admin"), principal: "a@b")
        }
        XCTAssertEqual(mint.count, 0)
    }

    // MARK: A6 observe is unchanged

    func testObserveCreateSkipsTheGateAndNotifiesNothing() async throws {
        let gate = FakeOwnerGate(.denied)
        let notes = RecordingGrantNotifier()
        let mgr = AttachManager(server: fullServer(), ownerGate: gate, notifier: notes)
        let g = try await mgr.create(
            AttachManager.Request(runtime: URL(string: "ws://127.0.0.1:9")!, session: "s6", profile: .observe,
                                  ttl: 60, secret: "fake-secret", adminCredential: nil, legacySlot: true),
            principal: "a@b")
        XCTAssertEqual(g.profile, .observe)
        XCTAssertEqual(gate.callCount, 0)
        XCTAssertEqual(notes.recorded, [])
        await mgr.revoke(g.id)
    }

    // MARK: A7-A9 resume

    func testAnObserveResumeDoesNotAskTheGate() async throws {
        let secrets = InMemorySecretStore()
        let first = AttachManager(server: fullServer(), store: store(secrets))
        let observe = try await first.create(
            AttachManager.Request(runtime: URL(string: "ws://127.0.0.1:9")!, session: "s9", profile: .observe,
                                  ttl: 60, secret: "fake-secret", adminCredential: nil, legacySlot: true),
            principal: "a@b")

        let gate = FakeOwnerGate(.denied)
        let second = AttachManager(server: fullServer(), ownerGate: gate, store: store(secrets))
        let resumed = await second.resume()
        XCTAssertEqual(resumed, 1)
        XCTAssertEqual(gate.callCount, 0)
        await second.revoke(observe.id)
    }

    // MARK: A10 incumbent kept

    func testADeniedReplacementKeepsTheIncumbentGrant() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mgr = AttachManager(server: fullServer(), ownerGate: gate)
        let old = try await mgr.createOwner(ownerRequest("s10", secret: "old"), principal: "a@b")
        gate.set(.denied)
        await expectFailure(.notAuthorized(.denied)) {
            try await mgr.createOwner(ownerRequest("s10", secret: "new"), principal: "a@b")
        }
        let listed = await mgr.list()
        XCTAssertEqual(listed.map(\.id), [old.id])
        await mgr.revoke(old.id)
    }

    // MARK: A11 owner creation is local only (HTTP and in-process create)

    private func attachRequest(_ method: String, _ path: String, body: JSONValue? = nil) -> HTTPRequest {
        let headers = ["content-type": "application/json", "tailscale-user-login": "a@b", "x-forwarded-for": "100.1.1.1"]
        let data = body.map { try! JSONCoding.encoder.encode($0) } ?? Data()
        return HTTPRequest(method: method, path: path, query: nil, headers: headers, body: data)
    }

    func testAnOwnerPostOverAttachIsRefusedBeforeAnyMint() async throws {
        let gate = FakeOwnerGate(.allowed)
        let mint = MintCounter()
        let notes = RecordingGrantNotifier()
        let mgr = AttachManager(server: fullServer(), ownerGate: gate, notifier: notes, mint: mint.mint, store: store())
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: mgr)

        let withAdmin = await ep.handle(attachRequest("POST", "/attach", body: [
            "runtime": "wss://127.0.0.1:9", "session": "s11", "profile": "owner", "admin_credential": "fake-admin",
        ]), remoteIsLoopback: true)
        let withSecret = await ep.handle(attachRequest("POST", "/attach", body: [
            "runtime": "wss://127.0.0.1:9", "session": "s11", "profile": "owner", "secret": "fake-secret",
        ]), remoteIsLoopback: true)
        for r in [withAdmin, withSecret] {
            XCTAssertEqual(r.status, 403)
            XCTAssertEqual(decodeJSON(r.body)["error"]?.stringValue, AttachManager.ownerLocalOnlyMessage)
        }
        XCTAssertEqual(gate.callCount, 0, "the presence check ran for an HTTP owner request")
        XCTAssertEqual(mint.count, 0, "the runtime was asked to mint for an HTTP owner request")
        XCTAssertEqual(notes.recorded, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: recordFile.path))
        let listed = await mgr.list()
        XCTAssertTrue(listed.isEmpty)
    }

    func testAnObserverPostOverAttachStillCreates() async throws {
        let gate = FakeOwnerGate(.denied)
        let mgr = AttachManager(server: fullServer(), ownerGate: gate, store: store())
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: mgr)

        let r = await ep.handle(attachRequest("POST", "/attach", body: [
            "runtime": "ws://127.0.0.1:9", "session": "s11o", "profile": "observe", "secret": "fake-secret", "legacy_slot": true,
        ]), remoteIsLoopback: true)
        XCTAssertEqual(r.status, 202)
        XCTAssertEqual(decodeJSON(r.body)["profile"]?.stringValue, "observe")
        XCTAssertEqual(gate.callCount, 0)
        await mgr.revokeIfPresent(decodeJSON(r.body)["id"]?.stringValue ?? "")
    }

    func testTheAuthorizeRouteIsGone() async throws {
        let mgr = AttachManager(server: fullServer(), ownerGate: FakeOwnerGate(.allowed))
        let ep = MCPHTTPEndpoint(server: fullServer(), auth: AuthPolicy(allowedLogins: ["a@b"]), attach: mgr)
        let r = await ep.handle(attachRequest("POST", "/attach/some-id/authorize", body: ["passphrase": "x"]),
                                remoteIsLoopback: true)
        XCTAssertEqual(r.status, 404)
    }

    func testInProcessCreateRefusesAnOwnerGrantBeforeThePresenceCheck() async {
        let gate = FakeOwnerGate(.allowed)
        let mint = MintCounter()
        let mgr = AttachManager(server: fullServer(), ownerGate: gate, mint: mint.mint)
        await expectFailure(.ownerLocalOnly) {
            try await mgr.create(ownerRequest("s11c", secret: nil, admin: "fake-admin"), principal: "a@b")
        }
        XCTAssertEqual(gate.callCount, 0)
        XCTAssertEqual(mint.count, 0)
    }

    // MARK: A12 notification wording

    func testNotificationTextNamesTheClaimedPrincipalAndTheTarget() {
        let text = UserNotificationGrantNotifier.text(kind: "created", principal: "a@b", profile: "owner",
                                                      session: "kiro-1", runtimeHost: "127.0.0.1")
        XCTAssertTrue(text.contains("owner"))
        XCTAssertTrue(text.contains("kiro-1"))
        XCTAssertTrue(text.contains("127.0.0.1"))
        XCTAssertTrue(text.contains("Claimed by request header: a@b"))
        XCTAssertFalse(text.lowercased().contains("verified"))
    }
}
