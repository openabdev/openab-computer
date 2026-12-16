import Foundation
import XCTest
@testable import InstanceMCPCore

final class FakeAppleEventsScriptRunner: AppleEventsScriptRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _running: Set<AppleEventsBrowser> = [.chrome, .safari]
    private var _requests: [AppleEventsScriptRequest] = []
    private var _handler: @Sendable (AppleEventsScriptRequest) throws -> String = { _ in
        "{\"ok\":true,\"v\":true,\"t\":false}"
    }

    var running: Set<AppleEventsBrowser> {
        get { lock.withLock { _running } }
        set { lock.withLock { _running = newValue } }
    }

    var requests: [AppleEventsScriptRequest] { lock.withLock { _requests } }

    func onRun(_ handler: @escaping @Sendable (AppleEventsScriptRequest) throws -> String) {
        lock.withLock { _handler = handler }
    }

    func isRunning(_ browser: AppleEventsBrowser) -> Bool {
        lock.withLock { _running.contains(browser) }
    }

    func run(_ request: AppleEventsScriptRequest) async throws -> String {
        let h = lock.withLock { () -> (@Sendable (AppleEventsScriptRequest) throws -> String) in
            _requests.append(request)
            return _handler
        }
        return try h(request)
    }
}

final class MemoryAppleEventsTargetStore: AppleEventsTargetStore, @unchecked Sendable {
    private let lock = NSLock()
    private var browser: AppleEventsBrowser
    init(_ browser: AppleEventsBrowser = .chrome) { self.browser = browser }
    func load() -> AppleEventsBrowser { lock.withLock { browser } }
    func save(_ browser: AppleEventsBrowser) { lock.withLock { self.browser = browser } }
}

final class AppleEventsBackendTests: XCTestCase {
    func testStatusNeverPromptsWhenUnprobedAndBecomesReadyAfterProbe() async {
        let runner = FakeAppleEventsScriptRunner()
        let backend = AppleEventsBackend(runner: runner, targetStore: MemoryAppleEventsTargetStore(.chrome))

        let initial = await backend.status()
        XCTAssertEqual(initial, .needsSetup("apple_events_automation_needed"))
        XCTAssertTrue(runner.requests.isEmpty, "status() must never trigger a probe/prompt")
        let peeked = await backend.peekStatus()
        XCTAssertNil(peeked)

        runner.onRun { req in
            if case .executeJS(let js, _, _) = req.action, js == "String(1+1)" {
                return "2"
            }
            return "{\"ok\":true,\"v\":true,\"t\":false}"
        }
        let probeState = await backend.probe()
        XCTAssertEqual(probeState, .ready)
        let after = await backend.status()
        XCTAssertEqual(after, .ready)
        let peekedAfter = await backend.peekStatus()
        XCTAssertEqual(peekedAfter, .ready)
    }

    func testStatusReportsNotRunningWhenTargetBrowserNotRunning() async {
        let runner = FakeAppleEventsScriptRunner()
        runner.running = [.safari]
        let backend = AppleEventsBackend(
            runner: runner,
            targetStore: MemoryAppleEventsTargetStore(.chrome),
            initialProbeStates: [.chrome: .ready]
        )
        let st = await backend.status()
        XCTAssertEqual(st, .unavailable("browser_not_running"))
    }

    func testProbeMapsErrorsForChromeAndSafari() async {
        let runner = FakeAppleEventsScriptRunner()
        let targetStore = MemoryAppleEventsTargetStore(.safari)
        let backend = AppleEventsBackend(runner: runner, targetStore: targetStore)

        runner.onRun { _ in throw AppleEventsRunnerError.automationDenied }
        let denied = await backend.probe()
        XCTAssertEqual(denied, .automationDenied)
        let st1 = await backend.status()
        XCTAssertEqual(st1, .needsSetup("apple_events_automation_denied"))

        runner.onRun { _ in throw AppleEventsRunnerError.jsDisabled }
        let jsOff = await backend.probe()
        XCTAssertEqual(jsOff, .jsDisabled(nil))
        let st2 = await backend.status()
        XCTAssertEqual(st2, .needsSetup("apple_events_js_disabled"))

        runner.onRun { _ in throw AppleEventsRunnerError.blockedByDialog }
        let dlg = await backend.probe()
        XCTAssertEqual(dlg, .blockedByDialog)

        runner.onRun { _ in throw AppleEventsRunnerError.noWindow }
        let noWin = await backend.probe()
        XCTAssertEqual(noWin, .noWindow)

        runner.onRun { _ in "2" }
        let ok = await backend.probe(browser: .safari)
        XCTAssertEqual(ok, .ready)
    }

    func testToolsMatchesExactTierACatalog() async {
        let backend = AppleEventsBackend(
            runner: FakeAppleEventsScriptRunner(),
            initialProbeStates: [.chrome: .ready]
        )
        let tools = await backend.tools()
        let names = Set(tools.compactMap { $0["name"]?.stringValue })
        let expected = Set(BrowserToolCatalog.tierA.filter { $0.support != .no }.map(\.name))
        XCTAssertEqual(names, expected)
        XCTAssertEqual(names.count, 16)
        XCTAssertFalse(names.contains("browser_take_screenshot"))
        XCTAssertFalse(names.contains("browser_run_code_unsafe"))
    }

    func testUnsupportedToolThrowsBackendError() async {
        let backend = AppleEventsBackend(
            runner: FakeAppleEventsScriptRunner(),
            initialProbeStates: [.chrome: .ready]
        )
        do {
            _ = try await backend.call("browser_take_screenshot", arguments: [:])
            XCTFail("Expected unsupported_tool error")
        } catch let err as BrowserBackendError {
            XCTAssertEqual(err, BrowserBackendError("unsupported_tool", setupLost: false))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testNavigateValidatesSchemeAndEncodesPayloadSafely() async throws {
        let runner = FakeAppleEventsScriptRunner()
        let backend = AppleEventsBackend(
            runner: runner,
            initialProbeStates: [.chrome: .ready]
        )

        for bad in ["javascript:alert(1)", "data:text/html,hi", "file:///etc/passwd", "chrome://settings", "view-source:https://a.com"] {
            let res = try await backend.call("browser_navigate", arguments: ["url": .string(bad)])
            XCTAssertEqual(res["isError"]?.boolValue, true)
            XCTAssertTrue(res["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("unsupported_scheme") == true)
        }
        XCTAssertTrue(runner.requests.isEmpty)

        runner.onRun { _ in "{\"ok\":true,\"v\":{\"url\":\"https://example.com\"},\"t\":false}" }
        let okRes = try await backend.call("browser_navigate", arguments: ["url": "https://example.com/?q=a\u{2028}b\u{2029}c</script>"])
        XCTAssertNil(okRes["isError"])
        XCTAssertEqual(runner.requests.count, 1)
        if case .executeJS(let js, _, _) = runner.requests[0].action {
            XCTAssertTrue(js.contains("\\u2028"))
            XCTAssertTrue(js.contains("\\u2029"))
            XCTAssertFalse(js.contains("</script>"))
        } else {
            XCTFail("Expected executeJS")
        }
    }

    func testSnapshotRefsClickTypeAndFillForm() async throws {
        let runner = FakeAppleEventsScriptRunner()
        let backend = AppleEventsBackend(
            runner: runner,
            initialProbeStates: [.chrome: .ready]
        )

        // Click before snapshot -> stale_ref
        do {
            _ = try await backend.call("browser_click", arguments: ["ref": "e1"])
            XCTFail("Expected stale_ref")
        } catch let err as BrowserBackendError {
            XCTAssertEqual(err.errorClass, "stale_ref")
        }

        runner.onRun { _ in
            "{\"ok\":true,\"v\":{\"url\":\"https://example.com\",\"timeOrigin\":1000,\"nodes\":[{\"ref\":\"e1\",\"role\":\"button\",\"tag\":\"button\",\"name\":\"Go\",\"depth\":0,\"text\":\"\"},{\"ref\":\"e2\",\"role\":\"textbox\",\"tag\":\"input\",\"name\":\"Password\",\"depth\":0,\"text\":\"<hidden>\"}]},\"t\":false}"
        }
        let snap = try await backend.call("browser_snapshot", arguments: [:])
        let snapText = snap["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        XCTAssertTrue(snapText.contains("untrusted page content"))
        XCTAssertTrue(snapText.contains("[ref=e1]"))
        XCTAssertTrue(snapText.contains("value=\"<hidden>\""))

        // Non-left button refused
        let rightClick = try await backend.call("browser_click", arguments: ["ref": "e1", "button": "right"])
        XCTAssertEqual(rightClick["isError"]?.boolValue, true)

        // Valid click sets untrusted: true
        runner.onRun { _ in "{\"ok\":true,\"v\":true,\"t\":false}" }
        let clickRes = try await backend.call("browser_click", arguments: ["ref": "e1"])
        XCTAssertEqual(clickRes["structuredContent"]?["untrusted"]?.boolValue, true)

        // browser_type refuses slowly: true
        let slowType = try await backend.call("browser_type", arguments: ["ref": "e2", "text": "secret-pw", "slowly": true])
        XCTAssertEqual(slowType["isError"]?.boolValue, true)

        // browser_type never echoes value
        let typeRes = try await backend.call("browser_type", arguments: ["ref": "e2", "text": "secret-pw"])
        let typeText = typeRes["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        XCTAssertFalse(typeText.contains("secret-pw"))

        // browser_fill_form never echoes values
        let fillRes = try await backend.call("browser_fill_form", arguments: [
            "fields": [["ref": "e2", "value": "secret-pw"]],
        ])
        let fillText = fillRes["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        XCTAssertFalse(fillText.contains("secret-pw"))
    }

    func testTabsListParsesWithBrowserTabCoordinator() async throws {
        let runner = FakeAppleEventsScriptRunner()
        runner.onRun { _ in
            "0\ttrue\tExample\thttps://example.com\n1\tfalse\tDocs\thttps://example.com/docs"
        }
        let backend = AppleEventsBackend(
            runner: runner,
            initialProbeStates: [.chrome: .ready]
        )
        let res = try await backend.call("browser_tabs", arguments: ["action": "list"])
        let parsed = BrowserTabCoordinator.parseTabs(from: res)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0], .init(index: 0, title: "Example", url: "https://example.com", isCurrent: true))
        XCTAssertEqual(parsed[1], .init(index: 1, title: "Docs", url: "https://example.com/docs", isCurrent: false))
    }

    func testEvaluateCapsAndErrorHandling() async throws {
        let runner = FakeAppleEventsScriptRunner()
        let backend = AppleEventsBackend(
            runner: runner,
            initialProbeStates: [.chrome: .ready]
        )

        let hugeFn = String(repeating: "a", count: AppleEventsBackend.maxFunctionBytes + 1)
        do {
            _ = try await backend.call("browser_evaluate", arguments: ["function": .string(hugeFn)])
            XCTFail("Expected argument_function_exceeds_limit")
        } catch let err as BrowserBackendError {
            XCTAssertEqual(err.errorClass, "argument_function_exceeds_limit")
        }

        runner.onRun { _ in "not-json" }
        do {
            _ = try await backend.call("browser_evaluate", arguments: ["function": "() => 1"])
            XCTFail("Expected script_error")
        } catch let err as BrowserBackendError {
            XCTAssertEqual(err.errorClass, "script_error")
        }
    }

    func testRouterSelectsAppleEventsAndHandlesSetupLost() async {
        let runner = FakeAppleEventsScriptRunner()
        runner.onRun { _ in "{\"ok\":true,\"v\":{\"url\":\"https://example.com\"},\"t\":false}" }
        let backend = AppleEventsBackend(
            runner: runner,
            targetStore: MemoryAppleEventsTargetStore(.safari),
            initialProbeStates: [.safari: .ready]
        )
        let router = BrowserRouter(
            appleEvents: backend,
            playwright: nil,
            store: MemoryPreferenceStore(.auto)
        )
        let conn = BrowserConnection(key: "c1")
        let tools = await router.tools(conn)
        XCTAssertEqual(tools.count, 16)
        let navProps = tools.first { $0["name"]?.stringValue == "browser_navigate" }?["inputSchema"]?["properties"]?.objectValue
        XCTAssertNotNil(navProps?["tab"])
        XCTAssertNotNil(navProps?["group"])

        let res = await router.call("browser_navigate", arguments: ["url": "https://example.com"], conn)
        XCTAssertNil(res["isError"])
        XCTAssertEqual(res["structuredContent"]?["backend"]?.stringValue, "appleEvents")

        // Simulate automation revoked during call -> setupLost
        runner.onRun { _ in throw AppleEventsRunnerError.automationDenied }
        let deniedRes = await router.call("browser_navigate", arguments: ["url": "https://example.com"], conn)
        XCTAssertEqual(deniedRes["isError"]?.boolValue, true)
        let statusAfter = await backend.status()
        XCTAssertEqual(statusAfter, .needsSetup("apple_events_automation_denied"))
    }

    func testEncodeJSStringLiteralBoundaryCases() {
        let cases = ["</", "foo</", "</</", "<//script>", "</script>"]
        for input in cases {
            let encoded = AppleEventsBackend.encodeJSStringLiteral(input)
            XCTAssertFalse(encoded.contains("</"), "Unescaped </ in \(encoded)")
            XCTAssertTrue(encoded.contains("<\\/"), "Missing <\\/ in \(encoded)")
        }
        let lineSep = AppleEventsBackend.encodeJSStringLiteral("a\u{2028}b\u{2029}c")
        XCTAssertTrue(lineSep.contains("\\u2028"))
        XCTAssertTrue(lineSep.contains("\\u2029"))
    }

    func testNestedArgumentSizeCapAndFailClosedEncoding() async throws {
        let runner = FakeAppleEventsScriptRunner()
        let backend = AppleEventsBackend(
            runner: runner,
            initialProbeStates: [.chrome: .ready]
        )

        // Nested 20 KiB fields[].value (total < 256 KiB) must be rejected with argument_fields_exceeds_limit (F1)
        let nested20KiB = String(repeating: "x", count: 20 * 1024)
        do {
            _ = try await backend.call("browser_fill_form", arguments: [
                "fields": .array([
                    .object(["ref": .string("e1"), "value": .string(nested20KiB)])
                ])
            ])
            XCTFail("Expected argument_fields_exceeds_limit")
        } catch let err as BrowserBackendError {
            XCTAssertEqual(err.errorClass, "argument_fields_exceeds_limit")
        }
        XCTAssertTrue(runner.requests.isEmpty)

        // Non-encodable JSONValue (.number(.nan)) must fail closed rather than skipping total size check (F1)
        do {
            _ = try await backend.call("browser_navigate", arguments: [
                "url": "https://example.com",
                "bad": .number(.nan)
            ])
            XCTFail("Expected fail-closed rejection for non-encodable JSONValue")
        } catch let err as BrowserBackendError {
            XCTAssertEqual(err.errorClass, "arguments_invalid")
        }
        XCTAssertTrue(runner.requests.isEmpty)
    }

    func testRunnerStderrCapAndNeverStoresRawStderr() async throws {
        // mapOSAScriptError must not retain raw stderr in .jsDisabled (F2)
        let mapped = OSAScriptRunner.mapOSAScriptError("Executing JavaScript through AppleScript is turned off. secret-raw-stderr")
        XCTAssertEqual(mapped, .jsDisabled)

        // > 1 MiB stderr must trigger outputLimitExceeded (F2)
        do {
            _ = try await OSAScriptRunner.executeProcess(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "head -c 1100000 /dev/zero >&2"],
                script: nil,
                timeout: 5.0
            )
            XCTFail("Expected outputLimitExceeded for >1 MiB stderr")
        } catch let err as AppleEventsRunnerError {
            XCTAssertEqual(err, .outputLimitExceeded)
        }
    }
}
