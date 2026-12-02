import Foundation
import Network
import XCTest
@testable import InstanceMCPCore

/// A loopback server that answers one request with 201 headers, then dribbles the
/// body one byte every `interval` seconds, so only a total (not idle) timeout can
/// end the exchange.
private final class DripServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "drip-http")
    private let interval: TimeInterval
    private(set) var port: UInt16 = 0

    init(interval: TimeInterval) throws {
        self.interval = interval
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        listener = try NWListener(using: params, on: .any)
        let sem = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.port = self?.listener.port?.rawValue ?? 0; sem.signal() }
            if case .failed = st { sem.signal() }
        }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.start(queue: queue)
        sem.wait()
    }

    func stop() { listener.cancel() }

    private func accept(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] st in
            if case .ready = st { self?.read(conn, Data()) }
        }
        conn.start(queue: queue)
    }

    private func read(_ conn: NWConnection, _ buf: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, _ in
            guard let self else { return }
            var b = buf
            if let data { b.append(data) }
            if b.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.drip(conn)
            } else if done {
                conn.cancel()
            } else {
                self.read(conn, b)
            }
        }
    }

    private func drip(_ conn: NWConnection) {
        let head = "HTTP/1.1 201 Created\r\nContent-Length: 1000\r\n\r\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] _ in
            self?.dripByte(conn)
        })
    }

    private func dripByte(_ conn: NWConnection) {
        queue.asyncAfter(deadline: .now() + interval) { [weak self] in
            guard let self else { return }
            conn.send(content: Data("x".utf8), completion: .contentProcessed { [weak self] _ in
                self?.dripByte(conn)
            })
        }
    }
}

/// #235: the admin-credential path must validate the raw runtime before minting,
/// bound the mint reply, and never retain the admin credential as the attach secret.
/// All credentials in this file are fake test values.
final class MintValidationTests: XCTestCase {
    private let credential = "fake-admin-credential-235"
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mint-validation-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    private func endpoint(manager: AttachManager) -> MCPHTTPEndpoint {
        MCPHTTPEndpoint(
            server: fullServer(),
            auth: AuthPolicy(allowedLogins: ["a@example.com"]),
            attach: manager)
    }

    private func postAttach(
        _ ep: MCPHTTPEndpoint,
        runtime: String,
        session: String = "s",
        credential: String
    ) async throws -> HTTPResponse {
        let payload: JSONValue = [
            "runtime": .string(runtime),
            "session": .string(session),
            "admin_credential": .string(credential),
        ]
        return await ep.handle(
            HTTPRequest(
                method: "POST",
                path: "/attach",
                query: nil,
                headers: [
                    "content-type": "application/json",
                    "tailscale-user-login": "a@example.com",
                    "x-forwarded-for": "100.1.1.1",
                ],
                body: try JSONCoding.encoder.encode(payload)),
            remoteIsLoopback: true)
    }

    private func store(_ secrets: InMemorySecretStore) -> FileGrantStore {
        FileGrantStore(url: dir.appendingPathComponent("grants.json"), secrets: secrets)
    }

    private func jsonEscaped(_ text: String) -> String {
        text.unicodeScalars.map { scalar in
            let hex = String(scalar.value, radix: 16)
            return "\\u" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
        }.joined()
    }

    func testValidRuntimeFormsProduceTheMintRequestPath() throws {
        let cases = [
            ("wss://runtime.example/base/", "https://runtime.example/base/admin/sessions/mac/tools-attach"),
            ("wss://runtime.example/pod%20a", "https://runtime.example/pod%20a/admin/sessions/mac/tools-attach"),
        ]
        for (runtime, expected) in cases {
            XCTAssertNoThrow(
                try AttachManager.validateMintInputs(
                    runtime: runtime, session: "mac", credential: credential))
            let url = try XCTUnwrap(URL(string: runtime))
            let req = try XCTUnwrap(
                AttachManager.runtimeMintRequest(
                    runtime: url, session: "mac", credential: credential, ttl: 60))
            XCTAssertEqual(req.url?.absoluteString, expected)
            XCTAssertEqual(req.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        }
    }

    func testUnsafeRawRuntimesAreRejectedBeforeMint() async throws {
        let counter = Counter()
        let manager = AttachManager(server: fullServer()) { _, _, _, _ in
            counter.increment()
            return ("fake-attach-secret", 60)
        }
        let badRuntimes = [
            "ws://user@127.0.0.1:9/base",
            "ws://127.0.0.1:9/base?x=1",
            "ws://127.0.0.1:9/base#frag",
            "ws://127.0.0.1:9/po d",
            "ws://127.0.0.1:9/po\u{0001}d",
            "ws://127.0.0.1:9/po \u{0301}d",
            "ws://127.0.0.1:9/pod%zz",
            "ws://127.0.0.1:9/pod%2",
            "ws://127.0.0.1%3A9/base",
            "ws://127.0.0.1%\u{0301}:9/base",
            "ws://127.0.0.1:9/pod%40evil",
            "ws://127.0.0.1:9/pod%3Fq",
            "ws://127.0.0.1:9/pod%23f",
            "ws://127.0.0.1:9/pod%5Cevil",
            "ws://127.0.0.1:9/pod%00",
            "ws://runtime.example\\@other.example/base",
            "ws://127.0.0.1:9/pod@\u{0301}",
            "ws://127.0.0.1:9/pod?\u{0301}",
            "ws://127.0.0.1:9/pod#\u{0301}",
            "ws://127.0.0.1:9/pod\\\u{0301}",
            "ws:///\u{0301}path",
        ]
        for raw in badRuntimes {
            // The HTTP boundary rejects strings `URL(string:)` cannot parse, so
            // those go straight to the validator. Everything else must reach
            // `create` with the one matching URL, so the validator — not the
            // runtime equality guard — is what rejects it.
            guard let url = URL(string: raw) else {
                XCTAssertThrowsError(
                    try AttachManager.validateMintInputs(
                        runtime: raw, session: "s", credential: credential),
                    raw)
                continue
            }
            let req = AttachManager.Request(
                runtime: url,
                session: "s",
                profile: .observe,
                ttl: 60,
                secret: nil,
                adminCredential: credential,
                runtimeText: raw)
            do {
                _ = try await manager.create(req, principal: "a@example.com")
                XCTFail("accepted raw runtime \(raw)")
            } catch let f as AttachManager.Failure {
                guard case .badRequest = f else {
                    XCTFail("wrong failure for \(raw): \(f)")
                    continue
                }
                XCTAssertFalse(f.description.contains(credential))
            }
        }
        XCTAssertEqual(counter.value, 0, "validation must happen before the mint request")
    }

    func testCombiningMarksCannotHideCredentialBytes() throws {
        let markedCredential = credential + "\u{0301}"
        let encoded = credential.replacingOccurrences(of: "-", with: "%2D")
        let cases = [
            ("wss://runtime.example/\(markedCredential)", "mac"),
            ("wss://runtime.example/\(encoded)%CC%81", "mac"),
            ("wss://runtime.example/base", "mac-\(markedCredential)"),
        ]
        for (runtime, session) in cases {
            XCTAssertThrowsError(
                try AttachManager.validateMintInputs(
                    runtime: runtime, session: session, credential: credential),
                runtime)
        }
    }

    func testCredentialInRawOrDecodedRuntimeOrSessionIsRejectedBeforeAnyRequest() async throws {
        let stub = try StubHTTPServer { _ in
            HTTPResponse(status: 201, body: Data(#"{"secret":"fake-attach-secret"}"#.utf8))
        }
        defer { stub.stop() }
        let manager = AttachManager(server: fullServer())
        let ep = endpoint(manager: manager)
        let encoded = credential.replacingOccurrences(of: "-", with: "%2D")
        let cases = [
            ("ws://127.0.0.1:\(stub.port)/\(credential)", "s"),
            ("ws://127.0.0.1:\(stub.port)/\(encoded)", "s"),
            ("ws://127.0.0.1:\(stub.port)", "s-\(credential)"),
        ]
        for (runtime, session) in cases {
            let response = try await postAttach(
                ep, runtime: runtime, session: session, credential: credential)
            XCTAssertEqual(response.status, 400, runtime)
            let text = String(decoding: response.body, as: UTF8.self)
            XCTAssertFalse(text.contains(credential), text)
            XCTAssertFalse(text.contains(encoded), text)
        }
        XCTAssertTrue(stub.requests.isEmpty)
        let grants = await manager.list()
        XCTAssertTrue(grants.isEmpty)
    }

    func testControlCredentialIsRejectedBeforeAnyRequest() async throws {
        let stub = try StubHTTPServer { _ in HTTPResponse(status: 201, body: Data(#"{"secret":"x"}"#.utf8)) }
        defer { stub.stop() }
        let manager = AttachManager(server: fullServer())
        let badCredential = "fake-admin\r\nX-Evil: 1"
        let response = try await postAttach(
            endpoint(manager: manager),
            runtime: "ws://127.0.0.1:\(stub.port)",
            credential: badCredential)
        XCTAssertEqual(response.status, 400)
        let text = String(decoding: response.body, as: UTF8.self)
        XCTAssertFalse(text.contains(badCredential))
        XCTAssertTrue(text.contains("control character"))
        XCTAssertTrue(stub.requests.isEmpty)
    }

    func testPercentEncodedAuthorityIsRejectedWithoutCrashingTheRequestBuilder() throws {
        let raw = "ws://127.0.0.1%3A8090/x"
        XCTAssertThrowsError(
            try AttachManager.validateMintInputs(runtime: raw, session: "s", credential: credential))
        let url = try XCTUnwrap(URL(string: raw))
        XCTAssertNil(
            AttachManager.runtimeMintRequest(
                runtime: url, session: "s", credential: credential, ttl: 60))
    }

    func testOversizedMintReplyIsRefusedWithoutPersistingAGrantOrSecret() async throws {
        let oversized = Data(repeating: UInt8(ascii: "x"), count: AttachManager.mintMaxBody + 1)
        let stub = try StubHTTPServer { _ in HTTPResponse(status: 201, body: oversized) }
        defer { stub.stop() }
        let secrets = InMemorySecretStore()
        let manager = AttachManager(server: fullServer(), store: store(secrets))
        do {
            _ = try await manager.create(
                .init(
                    runtime: URL(string: "ws://127.0.0.1:\(stub.port)")!,
                    session: "s",
                    profile: .observe,
                    ttl: 60,
                    secret: nil,
                    adminCredential: credential,
                    runtimeText: "ws://127.0.0.1:\(stub.port)"),
                principal: "a@example.com")
            XCTFail("expected oversized mint reply to be refused")
        } catch let f as AttachManager.Failure {
            guard case .mintResponseInvalid(let message) = f else {
                return XCTFail("wrong failure: \(f)")
            }
            XCTAssertTrue(message.contains("exceeds"), message)
            XCTAssertFalse(message.contains(credential))
        }
        let grants = await manager.list()
        XCTAssertTrue(grants.isEmpty)
        XCTAssertTrue(secrets.accounts.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store(secrets).url.path))
    }

    func testReturnedSecretContainingCredentialIsRefused() async throws {
        let plain = try JSONCoding.encoder.encode(JSONValue.object([
            "secret": .string(credential),
            "expires_in_secs": .number(60),
        ]))
        let escaped = Data(
            "{\"secret\":\"\(jsonEscaped(credential))\",\"expires_in_secs\":60}".utf8)
        let decoded = try JSONCoding.decoder.decode(JSONValue.self, from: escaped)
        XCTAssertEqual(decoded["secret"]?.stringValue, credential)

        let marked = try JSONCoding.encoder.encode(JSONValue.object([
            "secret": .string(credential + "\u{0301}"),
            "expires_in_secs": .number(60),
        ]))

        for body in [plain, escaped, marked] {
            let stub = try StubHTTPServer { _ in HTTPResponse(status: 201, body: body) }
            defer { stub.stop() }
            let secrets = InMemorySecretStore()
            let manager = AttachManager(server: fullServer(), store: store(secrets))
            do {
                _ = try await manager.create(
                    .init(
                        runtime: URL(string: "ws://127.0.0.1:\(stub.port)")!,
                        session: "s",
                        profile: .observe,
                        ttl: 60,
                        secret: nil,
                        adminCredential: credential,
                        runtimeText: "ws://127.0.0.1:\(stub.port)"),
                    principal: "a@example.com")
                XCTFail("expected credential echo to be refused")
            } catch let f as AttachManager.Failure {
                guard case .mintResponseInvalid(let message) = f else {
                    XCTFail("wrong failure: \(f)")
                    continue
                }
                XCTAssertTrue(message.contains("refused"), message)
                XCTAssertFalse(message.contains(credential))
            }
            let grants = await manager.list()
            XCTAssertTrue(grants.isEmpty)
            XCTAssertTrue(secrets.accounts.isEmpty)
        }
    }

    func testMintRefusesRedirectsWithoutForwardingTheCredential() async throws {
        let target = try StubHTTPServer { _ in
            HTTPResponse(status: 201, body: Data(#"{"secret":"fake-attach-secret"}"#.utf8))
        }
        defer { target.stop() }
        for status in [301, 302, 307, 308] {
            let redirector = try StubHTTPServer { _ in
                HTTPResponse(
                    status: status,
                    headers: [("Location", "http://127.0.0.1:\(target.port)/admin/sessions/s/tools-attach")],
                    body: Data())
            }
            defer { redirector.stop() }
            let secrets = InMemorySecretStore()
            let manager = AttachManager(server: fullServer(), store: store(secrets))
            do {
                _ = try await manager.create(
                    .init(
                        runtime: URL(string: "ws://127.0.0.1:\(redirector.port)")!,
                        session: "s",
                        profile: .observe,
                        ttl: 60,
                        secret: nil,
                        adminCredential: credential,
                        runtimeText: "ws://127.0.0.1:\(redirector.port)"),
                    principal: "a@example.com")
                XCTFail("expected redirect refusal for \(status)")
            } catch let f as AttachManager.Failure {
                guard case .mintResponseInvalid(let message) = f else {
                    XCTFail("wrong failure for \(status): \(f)")
                    continue
                }
                XCTAssertTrue(message.contains("redirect"), message)
                XCTAssertFalse(message.contains(credential))
            }
            XCTAssertEqual(redirector.requests.count, 1, "status \(status)")
            let grants = await manager.list()
            XCTAssertTrue(grants.isEmpty)
            XCTAssertTrue(secrets.accounts.isEmpty)
        }
        XCTAssertTrue(target.requests.isEmpty, "the redirect target must never be contacted")
    }

    func testMintTotalTimeoutCutsOffASlowDrip() async throws {
        // One byte every 5 s keeps the 15 s idle timeout alive; only the 30 s
        // total resource timeout can end the mint.
        let drip = try DripServer(interval: 5)
        defer { drip.stop() }
        let secrets = InMemorySecretStore()
        let manager = AttachManager(server: fullServer(), store: store(secrets))
        let start = Date()
        do {
            _ = try await manager.create(
                .init(
                    runtime: URL(string: "ws://127.0.0.1:\(drip.port)")!,
                    session: "s",
                    profile: .observe,
                    ttl: 60,
                    secret: nil,
                    adminCredential: credential,
                    runtimeText: "ws://127.0.0.1:\(drip.port)"),
                principal: "a@example.com")
            XCTFail("expected the slow drip to hit the total timeout")
        } catch let f as AttachManager.Failure {
            guard case .mintFailed(let status) = f, status == 0 else {
                return XCTFail("wrong failure: \(f)")
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThanOrEqual(elapsed, AttachManager.mintTotalTimeout - 5)
        XCTAssertLessThan(elapsed, AttachManager.mintTotalTimeout + 20)
        let grants = await manager.list()
        XCTAssertTrue(grants.isEmpty)
        XCTAssertTrue(secrets.accounts.isEmpty)
    }
}