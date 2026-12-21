import Foundation
import XCTest
@testable import InstanceMCPCore

/// A child driven by the test, so the supervisor can be exercised without processes.
final class FakeChild: ManagedChild, @unchecked Sendable {
    let script = ScriptedChannel()
    var channel: any StdioChannel { script }
    private let lock = NSLock()
    private var _exit: ExitInfo?
    var stderrClass: StderrClass?
    var hasExited: Bool { lock.withLock { _exit != nil } }
    var exitInfo: ExitInfo? { lock.withLock { _exit } }
    func die(_ code: Int32 = 1) { lock.withLock { _exit = .exited(code) }; script.finish() }
    func terminate() async { if !hasExited { lock.withLock { _exit = .exited(0) }; script.finish() } }
    func healthy() {
        script.onSend = { [script] v in
            guard let id = v["id"]?.intValue else { return }
            let result = v["method"]?.stringValue == "tools/call" ? "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}" : "{}"
            script.feed("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}\n")
        }
    }
}

final class FakeLauncher: ChildLauncher, @unchecked Sendable {
    enum Behavior { case healthy, dieAtStart, silent }
    private let lock = NSLock()
    private var _launches = 0
    private var _behavior: Behavior
    private var _last: FakeChild?
    init(_ b: Behavior) { _behavior = b }
    var behavior: Behavior { get { lock.withLock { _behavior } } set { lock.withLock { _behavior = newValue } } }
    var launches: Int { lock.withLock { _launches } }
    var last: FakeChild? { lock.withLock { _last } }
    func launch(_ spec: ManagedLaunchSpec) throws -> any ManagedChild {
        let c = FakeChild()
        lock.withLock { _launches += 1; _last = c }
        switch behavior {
        case .healthy: c.healthy()
        case .dieAtStart: c.die(1)
        case .silent: break   // never answers initialize
        }
        return c
    }
}

private let noOpGate: ManagedLaunchGate = { _ in nil }
private let dummySpec = ManagedLaunchSpec(executable: "/bin/false", arguments: [], environment: [:], workingDirectory: "/tmp")

final class ManagedPlaywrightSupervisionTests: XCTestCase {
    private func klass(_ t: any PlaywrightTransport) async -> String {
        do { try await t.healthCheck(); return "ok" }
        catch let e as PlaywrightTransportError { return e.errorClass }
        catch { return "other" }
    }

    func testColdStartAndRoundTrip() async throws {
        let l = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, launchGate: noOpGate)
        try await t.healthCheck()
        try await t.healthCheck()   // a ping, not a second launch
        XCTAssertEqual(l.launches, 1)
        let r = try await t.callTool("browser_navigate", arguments: [:])
        XCTAssertEqual(r["content"]?.arrayValue?.first?["text"]?.stringValue, "ok")
        await t.shutdown()
        XCTAssertTrue(l.last?.hasExited == true)
    }

    func testServerProtocolListErrorsDoNotCountAsChildFailures() async throws {
        let l = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, launchGate: noOpGate)
        try await t.healthCheck()
        let child = try XCTUnwrap(l.last)
        // Endless distinct cursors (page cap), then the same cursor again (cycle), then a bad cursor, then pages of
        // 500 tools each (total tool cap).
        for (mode, want) in [("endless", "tools_list_too_many_pages"), ("cycle", "tools_list_cursor_cycle"),
                             ("bad", "tools_list_bad_cursor"), ("toomany", "tools_list_too_many_tools")] {
            child.script.onSend = { [script = child.script] v in
                guard let id = v["id"]?.intValue else { return }
                guard v["method"]?.stringValue == "tools/list" else {
                    script.feed("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{}}\n"); return
                }
                let cur = v["params"]?["cursor"]?.stringValue
                let n = cur.flatMap { Int($0.dropFirst()) } ?? 0
                let next: String
                if mode == "toomany" {
                    let tools = (0..<500).map { "{\"name\":\"t\(n * 500 + $0)\"}" }.joined(separator: ",")
                    script.feed("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[\(tools)],\"nextCursor\":\"c\(n + 1)\"}}\n")
                    return
                }
                switch mode {
                case "endless": next = "\"nextCursor\":\"c\(n + 1)\""
                case "cycle": next = "\"nextCursor\":\"same\""
                default: next = "\"nextCursor\":7"
                }
                script.feed("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[{\"name\":\"t\(n)\"}],\(next)}}\n")
            }
            for _ in 0..<6 {   // more than the latch limit
                do { _ = try await t.listTools(); XCTFail("expected \(want)") }
                catch let e as PlaywrightTransportError { XCTAssertEqual(e.errorClass, want) }
            }
        }
        let latched = await t.isLatched
        XCTAssertFalse(latched)
        let backoff = await t.nextBackoff
        XCTAssertEqual(backoff, 1, "no failure was recorded")
        XCTAssertFalse(child.hasExited, "the child was not terminated")
        XCTAssertEqual(l.launches, 1)
        let ok = await klass(t); XCTAssertEqual(ok, "ok")
    }

    func testBackoffDoublesAndCaps() async throws {
        let clock = TestClock()
        let l = FakeLauncher(.dieAtStart)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, clock: { clock.date() }, launchGate: noOpGate)
        var delays: [TimeInterval] = []
        for _ in 0..<4 {
            delays.append(await t.nextBackoff)
            let k = await klass(t); XCTAssertEqual(k, "playwright_exited")
            let gated = await klass(t); XCTAssertEqual(gated, "playwright_restarting")
            clock.advance(delays.last! + 0.01)
        }
        XCTAssertEqual(delays, [1, 2, 4, 8])
        XCTAssertEqual(l.launches, 4, "calls inside the gate do not launch")
        XCTAssertEqual(ManagedPlaywrightTransport.backoff.last, 30)
    }

    func testLatchesAfterFiveFailuresInTwoMinutesAndRetryClears() async throws {
        let clock = TestClock()
        let l = FakeLauncher(.dieAtStart)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, clock: { clock.date() }, launchGate: noOpGate)
        for d in [1.0, 2, 4, 8] { _ = await klass(t); clock.advance(d + 0.01) }
        _ = await klass(t)   // fifth failure
        let latched = await t.isLatched
        XCTAssertTrue(latched)
        let launches = l.launches
        let fast = await klass(t); XCTAssertEqual(fast, "playwright_unavailable")
        XCTAssertEqual(l.launches, launches, "no launch while latched")
        l.behavior = .healthy
        await t.retry()
        let ok = await klass(t); XCTAssertEqual(ok, "ok")
    }

    func testQuickCrashAfterInitDoesNotResetTheBackoff() async throws {
        let clock = TestClock()
        let l = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, clock: { clock.date() }, launchGate: noOpGate)
        try await t.healthCheck()
        l.last?.die(1)
        let g1 = await klass(t); XCTAssertEqual(g1, "playwright_restarting")   // failure 1: gate 1 s
        clock.advance(1.01)
        let up = await klass(t); XCTAssertEqual(up, "ok")                       // init succeeds again
        l.last?.die(1)
        let g2 = await klass(t); XCTAssertEqual(g2, "playwright_restarting")   // failure 2: gate 2 s
        clock.advance(1.01)
        let still = await klass(t)
        XCTAssertEqual(still, "playwright_restarting", "a successful init is not a stable run; the gate stays at 2 s")
        clock.advance(1.0)
        let back = await klass(t); XCTAssertEqual(back, "ok")
    }

    func testBackoffResetsAfterAStableRun() async throws {
        let clock = TestClock()
        let l = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, clock: { clock.date() }, launchGate: noOpGate)
        try await t.healthCheck()
        l.last?.die(1)
        _ = await klass(t)             // failure 1
        clock.advance(1.01)
        let up = await klass(t); XCTAssertEqual(up, "ok")
        clock.advance(ManagedPlaywrightTransport.stableRun + 1)
        l.last?.die(1)
        let gated = await klass(t); XCTAssertEqual(gated, "playwright_restarting")
        clock.advance(1.01)           // back to the 1 s step, not 2 s
        let back = await klass(t); XCTAssertEqual(back, "ok")
    }

    func testShutdownDuringStartTerminatesTheChildAndNothingRestarts() async throws {
        let l = FakeLauncher(.silent)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 3, launchGate: noOpGate)
        let call = Task { await self.klass(t) }
        for _ in 0..<100 where l.launches == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(l.launches, 1)
        let began = Date()
        await t.shutdown()
        XCTAssertLessThan(Date().timeIntervalSince(began), 2, "shutdown does not wait for the initialize timeout")
        XCTAssertTrue(l.last?.hasExited == true, "the child that was still starting is terminated")
        l.behavior = .healthy
        let after = await klass(t)
        XCTAssertEqual(after, "playwright_closed")
        XCTAssertEqual(l.launches, 1, "a shut-down transport does not start another child")
        _ = await call.value
    }

    func testRetryHandleClearsTheLatchOfTheCurrentTransport() async throws {
        let clock = TestClock()
        let l = FakeLauncher(.dieAtStart)
        let handle = ManagedTransportRetryHandle(launcher: l, clock: { clock.date() })
        let t = handle.make(dummySpec, noOpGate) { _ in }
        for d in [1.0, 2, 4, 8] { _ = await klass(t); clock.advance(d + 0.01) }
        _ = await klass(t)
        let latched = await t.isLatched
        XCTAssertTrue(latched)
        l.behavior = .healthy
        await handle.retry()
        let after = await t.isLatched
        XCTAssertFalse(after)
        let ok = await klass(t); XCTAssertEqual(ok, "ok")
        await t.shutdown()
    }

    func testFailuresOutsideTheWindowDoNotLatch() async throws {
        let clock = TestClock()
        let l = FakeLauncher(.dieAtStart)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, clock: { clock.date() }, launchGate: noOpGate)
        for _ in 0..<6 { _ = await klass(t); clock.advance(100) }
        let latched = await t.isLatched
        XCTAssertFalse(latched)
    }

    func testCrashMidCallThenRestartAfterBackoff() async throws {
        let clock = TestClock()
        let l = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, clock: { clock.date() }, launchGate: noOpGate)
        try await t.healthCheck()
        let child = try XCTUnwrap(l.last)
        child.script.onSend = { [child] v in if v["method"]?.stringValue == "tools/call" { child.die(9) } }
        do { _ = try await t.callTool("browser_navigate", arguments: [:]); XCTFail() }
        catch let e as PlaywrightTransportError { XCTAssertEqual(e.errorClass, "playwright_exited") }
        let gated = await klass(t); XCTAssertEqual(gated, "playwright_restarting")
        clock.advance(1.1)
        let back = await klass(t); XCTAssertEqual(back, "ok")
        XCTAssertEqual(l.launches, 2)
    }

    func testExitIsLoggedAsAClassOnly() async throws {
        let clock = TestClock()
        nonisolated(unsafe) var lines: [String] = []
        let lock = NSLock()
        let l = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, clock: { clock.date() },
                                           log: { s in lock.withLock { lines.append(s) } }, launchGate: noOpGate)
        try await t.healthCheck()
        let child = try XCTUnwrap(l.last)
        child.stderrClass = .profileLocked
        child.die(1)
        _ = await klass(t)
        XCTAssertTrue(lines.contains("browser: playwright_exit class=profile_locked status=1"), "\(lines)")
    }

    func testHungChildIsTerminatedAndRestartedUnderBackoff() async throws {
        let clock = TestClock()
        let lock = NSLock(); var lines: [String] = []
        let l = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, healthTimeout: 0.15,
                                           clock: { clock.date() }, log: { s in lock.withLock { lines.append(s) } }, launchGate: noOpGate)
        try await t.healthCheck()
        let hung = try XCTUnwrap(l.last)
        hung.script.onSend = nil   // alive, but answers nothing
        let k = await klass(t); XCTAssertEqual(k, "playwright_timeout")
        XCTAssertTrue(hung.hasExited, "the hung child was terminated")
        XCTAssertTrue(lock.withLock { lines }.contains { $0.hasPrefix("browser: playwright_hung") })
        let gated = await klass(t); XCTAssertEqual(gated, "playwright_restarting")
        XCTAssertEqual(l.launches, 1)
        clock.advance(1.01)
        let again = await klass(t); XCTAssertEqual(again, "ok")
        XCTAssertEqual(l.launches, 2, "restarted after the backoff")
        XCTAssertFalse(l.last === hung)
        await t.shutdown()
    }

    func testHungCallIsTerminatedOnlyWhenTheConfirmingPingAlsoTimesOut() async throws {
        let l = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: dummySpec, launcher: l, initializeTimeout: 2, healthTimeout: 0.15,
                                           callTimeout: 0.15, launchGate: noOpGate)
        try await t.healthCheck()
        let c = try XCTUnwrap(l.last)
        // A slow call on a child that still answers pings is not a hang.
        c.script.onSend = { [script = c.script] v in
            guard let id = v["id"]?.intValue, v["method"]?.stringValue == "ping" else { return }
            script.feed("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{}}\n")
        }
        do { _ = try await t.callTool("browser_navigate", arguments: [:]); XCTFail("expected a timeout") }
        catch let e as PlaywrightTransportError { XCTAssertEqual(e.errorClass, "playwright_timeout") }
        XCTAssertFalse(c.hasExited)
        // Now nothing is answered: the call and the confirming ping both time out.
        c.script.onSend = nil
        do { _ = try await t.callTool("browser_navigate", arguments: [:]); XCTFail("expected a timeout") }
        catch let e as PlaywrightTransportError { XCTAssertEqual(e.errorClass, "playwright_timeout") }
        XCTAssertTrue(c.hasExited)
        await t.shutdown()
    }
}

/// A temporary install tree whose `node` is a shell shim that runs the fake MCP server.
final class InstallTree {
    let root: URL
    init(mode: String = "normal", chromium: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("oab-pw-\(UUID().uuidString)")
        let v = root.appendingPathComponent("1.0")
        let fm = FileManager.default
        try fm.createDirectory(at: v.appendingPathComponent("node/bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: v.appendingPathComponent("pkg/node_modules/@playwright/mcp"), withIntermediateDirectories: true)
        try fm.createDirectory(at: v.appendingPathComponent("chromium"), withIntermediateDirectories: true)
        let node = v.appendingPathComponent("node/bin/node")
        try "#!/bin/sh\nexec \"\(fakeServerPath())\" \(mode)\n".write(to: node, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: node.path)
        try "// cli".write(to: v.appendingPathComponent("pkg/node_modules/@playwright/mcp/cli.js"), atomically: true, encoding: .utf8)
        if chromium {
            let c = v.appendingPathComponent("chromium/chrome")
            try "#!/bin/sh\n".write(to: c, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: c.path)
        }
        try "{\"version\":\"1.0\",\"chromiumExecutable\":\"chromium/chrome\"}".write(to: root.appendingPathComponent("install.json"), atomically: true, encoding: .utf8)
    }
    var locator: ManagedPlaywrightLocator { .init(root: root) }
    deinit { try? FileManager.default.removeItem(at: root) }
}

final class ManagedPlaywrightLocatorTests: XCTestCase {
    func testMissingInvalidAndEscapingInstalls() throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("oab-pw-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        guard case .failure(let e0) = ManagedPlaywrightLocator(root: empty).locate() else { return XCTFail() }
        XCTAssertEqual(e0.errorClass, "playwright_not_installed")

        let noChromium = try InstallTree(chromium: false)
        guard case .failure(let e1) = noChromium.locator.locate() else { return XCTFail() }
        XCTAssertEqual(e1.errorClass, "playwright_install_invalid")

        let bad = try InstallTree()
        try "{ nope".write(to: bad.root.appendingPathComponent("install.json"), atomically: true, encoding: .utf8)
        guard case .failure(let e2) = bad.locator.locate() else { return XCTFail() }
        XCTAssertEqual(e2.errorClass, "playwright_install_invalid")

        let esc = try InstallTree()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("oab-outside-\(UUID().uuidString)")
        try "#!/bin/sh\n".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outside.path)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = esc.root.appendingPathComponent("1.0/chromium/evil")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        try "{\"version\":\"1.0\",\"chromiumExecutable\":\"chromium/evil\"}".write(to: esc.root.appendingPathComponent("install.json"), atomically: true, encoding: .utf8)
        guard case .failure(let e3) = esc.locator.locate() else { return XCTFail() }
        XCTAssertEqual(e3.errorClass, "playwright_install_invalid")

        let dots = try InstallTree()
        try "{\"version\":\"../x\",\"chromiumExecutable\":\"chromium/chrome\"}".write(to: dots.root.appendingPathComponent("install.json"), atomically: true, encoding: .utf8)
        guard case .failure = dots.locator.locate() else { return XCTFail() }
    }

    func testLaunchVectorHasNoListenerFlagsAndAnAllowListEnvironment() throws {
        let t = try InstallTree()
        guard case .success(let spec) = t.locator.locate() else { return XCTFail() }
        let a = spec.arguments
        for banned in ["--port", "--host", "--allowed-hosts"] { XCTAssertFalse(a.contains(banned)) }
        XCTAssertTrue(a[0].hasSuffix("pkg/node_modules/@playwright/mcp/cli.js"))
        XCTAssertEqual(Array(a.dropFirst()).filter { $0.hasPrefix("--") },
                       ["--user-data-dir", "--output-dir", "--idle-timeout", "--browser", "--executable-path",
                        "--shared-browser-context", "--caps"])
        XCTAssertEqual(a[a.firstIndex(of: "--idle-timeout")! + 1], "1800000")
        XCTAssertEqual(a[a.firstIndex(of: "--caps")! + 1], "vision,pdf")
        XCTAssertEqual(Set(spec.environment.keys), ["HOME", "TMPDIR", "LANG", "PATH", "PWTEST_SERVER_REGISTRY"])
        XCTAssertTrue(spec.environment["PATH"]!.hasSuffix(":/usr/bin:/bin"))
        let expectedRegistry = t.root.appendingPathComponent("registry").path
        XCTAssertEqual(spec.environment["PWTEST_SERVER_REGISTRY"], expectedRegistry)
        let attrs = try FileManager.default.attributesOfItem(atPath: t.root.appendingPathComponent("profile").path)
        XCTAssertEqual((attrs[.posixPermissions] as? Int ?? 0) & 0o777, 0o700)
        let regAttrs = try FileManager.default.attributesOfItem(atPath: expectedRegistry)
        XCTAssertEqual((regAttrs[.posixPermissions] as? Int ?? 0) & 0o777, 0o700)
    }

    /// Regression test for #460: when `PWTEST_SERVER_REGISTRY` is unset, `@playwright/mcp` writes
    /// its server descriptor to `~/Library/Caches/ms-playwright/b/<guid>`, which hangs indefinitely
    /// under `launchd` when that path points to a TCC-blocked external volume. `launchSpec` must
    /// pin `PWTEST_SERVER_REGISTRY` inside `workingDirectory` so `tools/call` completes promptly.
    func testManagedChildReceivesIsolatedServerRegistryAndDoesNotHangOnFirstToolCall() async throws {
        let t = try InstallTree()
        let script = t.root.appendingPathComponent("fake-registry-check.sh")
        try """
        #!/bin/sh
        while IFS= read -r line; do
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{},"serverInfo":{"name":"fake","version":"0"}}}\\n'
              ;;
            *'"method":"tools/list"'*)
              printf '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"browser_tabs","description":"tabs","inputSchema":{"type":"object"}}]}}\\n'
              ;;
            *'"method":"tools/call"'*)
              if [ -z "$PWTEST_SERVER_REGISTRY" ] || [ ! -d "$PWTEST_SERVER_REGISTRY" ]; then
                # Simulate serverRegistry.create() stalling indefinitely when unisolated.
                sleep 30
              fi
              printf '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"registry-ok"}]}}\\n'
              ;;
          esac
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        guard case .success(let baseSpec) = t.locator.locate() else { return XCTFail() }
        let spec = ManagedPlaywrightLocator.launchSpec(
            node: "/bin/sh",
            cli: script.path,
            chromium: "/usr/bin/true",
            profile: t.root.appendingPathComponent("profile").path,
            output: t.root.appendingPathComponent("output").path,
            workingDirectory: baseSpec.workingDirectory
        )
        let proc = try ManagedProcess.spawn(
            executable: "/bin/sh",
            arguments: [script.path],
            environment: spec.environment,
            workingDirectory: spec.workingDirectory
        )
        let client = StdioMCPClient(channel: proc)
        do {
            _ = try await client.initialize(timeout: 3)
            _ = try await client.listTools(timeout: 3)
            let res = try await client.callTool("browser_tabs", arguments: ["action": "list"], timeout: 3)
            XCTAssertEqual(res["content"]?.arrayValue?.first?["text"]?.stringValue, "registry-ok")
        } catch {
            await client.close()
            await proc.terminate()
            throw error
        }
        await client.close()
        await proc.terminate()
    }
}

final class ManagedPlaywrightEndToEndTests: XCTestCase {
    func testRouterServesTheManagedChildThroughTheMCPServer() async throws {
        let t = try InstallTree()
        let backend = PlaywrightBackend(managed: t.locator)
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        let server = MCPServer(name: "t", version: "0", tools: ToolCatalog.local(agentVersion: "test"), browser: router)
        let owner = server.scoped(to: .owner)
        let names = Set(listedNames(try await serverRequest(owner, "tools/list")))
        XCTAssertTrue(names.isSuperset(of: ["browser_navigate", "browser_snapshot"]))
        let res = try await serverRequest(owner, "tools/call", params: ["name": "browser_navigate", "arguments": [:]])
        XCTAssertEqual(res?.result?["structuredContent"]?["backend"]?.stringValue, "playwright")
        XCTAssertEqual(res?.result?["content"]?.arrayValue?.first?["text"]?.stringValue, "fake did browser_navigate")
        // observe sees and reaches no browser tool.
        let observe = Set(listedNames(try await serverRequest(server.scoped(to: .observe), "tools/list")))
        XCTAssertTrue(observe.filter { $0.hasPrefix("browser_") }.isEmpty)
        // sys_info-style report names the mode without a URL.
        let rep = await router.report()
        XCTAssertEqual(rep.backends.first?.mode, "managed")
        XCTAssertEqual(rep.active, .playwright)
        await backend.shutdown()
    }

    func testNotInstalledListsNothingAndSaysSo() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("oab-pw-\(UUID().uuidString)")
        let backend = PlaywrightBackend(managed: ManagedPlaywrightLocator(root: empty))
        let apple = FakeBrowserBackend(.appleEvents)
        let router = BrowserRouter(appleEvents: apple, playwright: backend, store: MemoryPreferenceStore())
        // Router falls back to Apple Events when it is ready.
        let r = await router.call("browser_navigate", arguments: [:], BrowserConnection(key: "a"))
        XCTAssertEqual(r["structuredContent"]?["backend"]?.stringValue, "appleEvents")
        // With nothing else, the call says Playwright is not installed.
        let solo = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        let tools = await solo.tools(BrowserConnection(key: "b"))
        XCTAssertTrue(tools.isEmpty)
        let n = await solo.call("browser_navigate", arguments: [:], BrowserConnection(key: "b"))
        XCTAssertEqual(n["content"]?.arrayValue?.first?["text"]?.stringValue, BrowserRouter.notSetUp + " Playwright is not installed.")
        let rep = await solo.report()
        XCTAssertEqual(rep.line, "browser tools: playwright not installed")
        XCTAssertNil(rep.active)
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path), "reading state must not create the install dir")
    }

    func testManagedPreferredOverAppleEventsWhenBothReady() async throws {
        let t = try InstallTree()
        let backend = PlaywrightBackend(managed: t.locator)
        let router = BrowserRouter(appleEvents: FakeBrowserBackend(.appleEvents), playwright: backend, store: MemoryPreferenceStore())
        let r = await router.call("browser_navigate", arguments: [:], BrowserConnection(key: "a"))
        XCTAssertEqual(r["structuredContent"]?["backend"]?.stringValue, "playwright")
        await backend.shutdown()
    }

    func testChildStderrCanaryNeverReachesLogsOrResults() async throws {
        let t = try InstallTree(mode: "stderr-canary")
        nonisolated(unsafe) var lines: [String] = []
        let lock = NSLock()
        let backend = PlaywrightBackend(managed: t.locator, log: { s in lock.withLock { lines.append(s) } })
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore(), log: { s in lock.withLock { lines.append(s) } })
        let r = await router.call("browser_navigate", arguments: [:], BrowserConnection(key: "a"))
        let rep = await router.report()
        let all = String(decoding: jsonBody(r), as: UTF8.self) + String(decoding: jsonBody(rep.json), as: UTF8.self) + lines.joined()
        XCTAssertFalse(all.contains("CANARY"), all)
    }
}

/// Records the order of transport creation and shutdown.
final class RecordingTransport: PlaywrightTransport, @unchecked Sendable {
    let name: String
    let events: EventLog
    init(_ name: String, _ events: EventLog) { self.name = name; self.events = events; events.add("create \(name)") }
    func healthCheck() async throws {}
    func listTools() async throws -> [JSONValue] { [] }
    func callTool(_ name: String, arguments: JSONValue) async throws -> JSONValue { .object([:]) }
    func shutdown() async { try? await Task.sleep(nanoseconds: 50_000_000); events.add("shutdown \(name)") }
}
final class EventLog: @unchecked Sendable {
    private let lock = NSLock(); private var _e: [String] = []
    func add(_ s: String) { lock.withLock { _e.append(s) } }
    var all: [String] { lock.withLock { _e } }
}

final class ManagedInstallChangeTests: XCTestCase {
    func testChangedInstallShutsDownTheOldChildBeforeCreatingTheNewTransport() async throws {
        let t = try InstallTree()
        let events = EventLog()
        let n = NSLock(); var count = 0
        let backend = PlaywrightBackend(managed: t.locator, makeTransport: { _, _, _ in
            let i = n.withLock { count += 1; return count }
            return RecordingTransport("t\(i)", events)
        })
        _ = await backend.status()
        _ = await backend.status()
        XCTAssertEqual(events.all, ["create t1"], "an unchanged install keeps its transport")
        // A new version: copy 1.0 to 2.0 and repoint install.json.
        let fm = FileManager.default
        try fm.copyItem(at: t.root.appendingPathComponent("1.0"), to: t.root.appendingPathComponent("2.0"))
        try "{\"version\":\"2.0\",\"chromiumExecutable\":\"chromium/chrome\"}"
            .write(to: t.root.appendingPathComponent("install.json"), atomically: true, encoding: .utf8)
        _ = await backend.status()
        XCTAssertEqual(events.all, ["create t1", "shutdown t1", "create t2"])
        await backend.shutdown()
        XCTAssertEqual(events.all.last, "shutdown t2")
    }

    func testPeekStatusNeverReportsReadyBeforeHealthCheckAndDoesNotCreateDirectories() async throws {
        let t = try InstallTree()
        let fm = FileManager.default
        let profile = t.root.appendingPathComponent("profile")
        let output = t.root.appendingPathComponent("output")
        try? fm.removeItem(at: profile)
        try? fm.removeItem(at: output)
        let backend = PlaywrightBackend(managed: t.locator)
        let peek = await backend.peekStatus()
        XCTAssertNil(peek, "a never-checked install must not report ready")
        XCTAssertFalse(fm.fileExists(atPath: profile.path), "peekStatus must not create profile/")
        XCTAssertFalse(fm.fileExists(atPath: output.path), "peekStatus must not create output/")
        await backend.shutdown()
    }

    func testPeekStatusDoesNotBlockOnInstallChangeShutdown() async throws {
        final class SlowShutdownTransport: PlaywrightTransport, @unchecked Sendable {
            let events: EventLog
            init(_ events: EventLog) { self.events = events }
            func healthCheck() async throws {}
            func listTools() async throws -> [JSONValue] { [] }
            func callTool(_ name: String, arguments: JSONValue) async throws -> JSONValue { .object([:]) }
            func shutdown() async {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                events.add("slow_shutdown_done")
            }
        }
        let t = try InstallTree()
        let events = EventLog()
        let n = NSLock(); nonisolated(unsafe) var count = 0
        let backend = PlaywrightBackend(managed: t.locator, makeTransport: { _, _, _ in
            let i = n.withLock { count += 1; return count }
            if i == 1 { return SlowShutdownTransport(events) }
            return RecordingTransport("t\(i)", events)
        })
        let s1 = await backend.status()
        XCTAssertEqual(s1, .ready)

        let fm = FileManager.default
        try fm.copyItem(at: t.root.appendingPathComponent("1.0"), to: t.root.appendingPathComponent("2.0"))
        try "{\"version\":\"2.0\",\"chromiumExecutable\":\"chromium/chrome\"}"
            .write(to: t.root.appendingPathComponent("install.json"), atomically: true, encoding: .utf8)

        let t0 = Date()
        let peek = await backend.peekStatus()
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertNil(peek)
        XCTAssertLessThan(elapsed, 0.5, "peekStatus must not block on old-transport shutdown")
        XCTAssertFalse(events.all.contains("slow_shutdown_done"))
        await backend.shutdown()
    }

    func testStatusAndToolsDoNotReportReadyWhileRestartingOrLatched() async throws {
        final class StateTransport: PlaywrightTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var _latched = false
            private var _restarting = false
            var isLatched: Bool { get async { lock.withLock { _latched } } }
            var isRestarting: Bool { get async { lock.withLock { _restarting } } }
            func setRestarting(_ v: Bool) { lock.withLock { _restarting = v } }
            func setLatched(_ v: Bool) { lock.withLock { _latched = v } }
            func healthCheck() async throws {
                if await isLatched { throw PlaywrightTransportError(errorClass: "playwright_unavailable") }
                if await isRestarting { throw PlaywrightTransportError(errorClass: "playwright_restarting") }
            }
            func listTools() async throws -> [JSONValue] {
                if await isLatched { throw PlaywrightTransportError(errorClass: "playwright_unavailable") }
                if await isRestarting { throw PlaywrightTransportError(errorClass: "playwright_restarting") }
                return [.object(["name": .string("browser_navigate")])]
            }
            func callTool(_ name: String, arguments: JSONValue) async throws -> JSONValue {
                if await isLatched { throw PlaywrightTransportError(errorClass: "playwright_unavailable") }
                if await isRestarting { throw PlaywrightTransportError(errorClass: "playwright_restarting") }
                return .object([:])
            }
        }
        let t = try InstallTree()
        let st = StateTransport()
        let backend = PlaywrightBackend(managed: t.locator, makeTransport: { _, _, _ in st })
        let initialStatus = await backend.status()
        XCTAssertEqual(initialStatus, .ready)
        let initialTools = await backend.tools()
        XCTAssertEqual(initialTools.count, 1)

        // While restarting, cached health and toolCache must not report ready or cached tools.
        st.setRestarting(true)
        let restartingStatus = await backend.status()
        XCTAssertEqual(restartingStatus, .unavailable("playwright_restarting"))
        let restartingPeek = await backend.peekStatus()
        XCTAssertEqual(restartingPeek, .unavailable("playwright_restarting"))
        let restartingTools = await backend.tools()
        XCTAssertTrue(restartingTools.isEmpty)

        // While latched, cached health and toolCache must not report ready or cached tools.
        st.setRestarting(false)
        st.setLatched(true)
        let latchedStatus = await backend.status()
        XCTAssertEqual(latchedStatus, .unavailable("playwright_unavailable"))
        let latchedPeek = await backend.peekStatus()
        XCTAssertEqual(latchedPeek, .unavailable("playwright_unavailable"))
        let latchedTools = await backend.tools()
        XCTAssertTrue(latchedTools.isEmpty)
        await backend.shutdown()
    }

    func testUninstallShutdownDoesNotRaceWithReinstallTransport() async throws {
        final class SlowUninstallTransport: PlaywrightTransport, @unchecked Sendable {
            let name: String
            let events: EventLog
            init(_ name: String, _ events: EventLog) { self.name = name; self.events = events; events.add("create \(name)") }
            func healthCheck() async throws {}
            func listTools() async throws -> [JSONValue] { [] }
            func callTool(_ name: String, arguments: JSONValue) async throws -> JSONValue { .object([:]) }
            func shutdown() async {
                events.add("shutdown_start \(name)")
                try? await Task.sleep(nanoseconds: 250_000_000)
                events.add("shutdown_end \(name)")
            }
        }
        let t = try InstallTree()
        let events = EventLog()
        let n = NSLock(); nonisolated(unsafe) var count = 0
        let backend = PlaywrightBackend(managed: t.locator, makeTransport: { _, _, _ in
            let i = n.withLock { count += 1; return count }
            return SlowUninstallTransport("t\(i)", events)
        })
        let s1 = await backend.status()
        XCTAssertEqual(s1, .ready)

        // Simulate uninstall (remove install.json) and concurrent shutdown + reinstall.
        let manifestURL = t.root.appendingPathComponent("install.json")
        let manifestData = try Data(contentsOf: manifestURL)
        try FileManager.default.removeItem(at: manifestURL)

        let shutTask = Task { await backend.shutdown() }
        try await Task.sleep(nanoseconds: 50_000_000)
        // Reinstall while t1 is still shutting down.
        try manifestData.write(to: manifestURL)
        let statusTask = Task { await backend.status() }
        await shutTask.value
        let s2 = await statusTask.value
        XCTAssertEqual(s2, .ready)
        // t2 must be created only after t1 finished shutting down.
        let endIdx = try XCTUnwrap(events.all.firstIndex(of: "shutdown_end t1"))
        let create2Idx = try XCTUnwrap(events.all.firstIndex(of: "create t2"))
        XCTAssertLessThan(endIdx, create2Idx, "new transport must not be created while old transport is still shutting down")
        // Verify t2 is still the active transport (not wiped by shutTask).
        _ = await backend.status()
        XCTAssertEqual(events.all.filter { $0.hasPrefix("create ") }, ["create t1", "create t2"])
        await backend.shutdown()
    }

    func testHangNoteFailureWaitsForTerminateBeforeStartingReplacement() async throws {
        final class SlowTerminateChild: ManagedChild, @unchecked Sendable {
            let script = ScriptedChannel()
            var channel: any StdioChannel { script }
            private let lock = NSLock()
            private var _exit: ExitInfo?
            let events: EventLog
            let name: String
            var stderrClass: StderrClass?
            var hasExited: Bool { lock.withLock { _exit != nil } }
            var exitInfo: ExitInfo? { lock.withLock { _exit } }
            init(_ name: String, _ events: EventLog, hangOnCall: Bool) {
                self.name = name; self.events = events
                events.add("launch \(name)")
                script.onSend = { [script] v in
                    guard let id = v["id"]?.intValue else { return }
                    let m = v["method"]?.stringValue
                    if hangOnCall && (m == "tools/call" || m == "ping") {
                        return   // simulate hang
                    }
                    let result = m == "tools/call" ? "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}" : "{}"
                    script.feed("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}\n")
                }
            }
            func terminate() async {
                events.add("term_start \(name)")
                try? await Task.sleep(nanoseconds: 250_000_000)
                lock.withLock { _exit = .exited(0) }
                script.finish()
                events.add("term_end \(name)")
            }
        }
        final class SeqLauncher: ChildLauncher, @unchecked Sendable {
            let events: EventLog
            private let lock = NSLock(); private var n = 0
            init(_ events: EventLog) { self.events = events }
            func launch(_ spec: ManagedLaunchSpec) throws -> any ManagedChild {
                let i = lock.withLock { n += 1; return n }
                return SlowTerminateChild("c\(i)", events, hangOnCall: i == 1)
            }
        }

        let events = EventLog()
        let clock = TestClock()
        let t = ManagedPlaywrightTransport(
            spec: dummySpec,
            launcher: SeqLauncher(events),
            initializeTimeout: 1,
            healthTimeout: 0.05,
            callTimeout: 0.05,
            clock: { clock.date() },
            launchGate: { _ in nil }
        )
        try await t.healthCheck()

        // Trigger hang in callTool -> noteFailure clears child and awaits terminate() (250ms).
        let call1 = Task {
            _ = try? await t.callTool("browser_navigate", arguments: [:])
        }
        // Deterministically wait until c1.terminate() has actually started before advancing clock and sending call2.
        let deadline = Date().addingTimeInterval(5)
        while !events.all.contains("term_start c1") && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(events.all.contains("term_start c1"), "c1.terminate() did not start within 5s")
        // Advance clock past the 1s backoff while c1.terminate() is still running!
        clock.advance(2)
        let call2 = Task {
            try await t.healthCheck()
        }
        await call1.value
        try await call2.value

        let termStart1 = try XCTUnwrap(events.all.firstIndex(of: "term_start c1"))
        let termEnd1 = try XCTUnwrap(events.all.firstIndex(of: "term_end c1"))
        let launch2 = try XCTUnwrap(events.all.firstIndex(of: "launch c2"))
        XCTAssertLessThan(termStart1, termEnd1)
        XCTAssertLessThan(termEnd1, launch2, "replacement child must not launch while hung child is still terminating")
        await t.shutdown()
    }

    // R2-F1 / B6: two concurrent callTools waiting on terminating must not double-start when replacement initialize is delayed.
    func testConcurrentCallToolDuringTerminateDoesNotDoubleStart() async throws {
        final class DelayedChild: ManagedChild, @unchecked Sendable {
            let script = ScriptedChannel()
            var channel: any StdioChannel { script }
            private let lock = NSLock()
            private var _exit: ExitInfo?
            let events: EventLog
            let name: String
            var stderrClass: StderrClass?
            var hasExited: Bool { lock.withLock { _exit != nil } }
            var exitInfo: ExitInfo? { lock.withLock { _exit } }
            init(_ name: String, _ events: EventLog, hangOnCall: Bool, delayInitNs: UInt64) {
                self.name = name; self.events = events
                events.add("launch \(name)")
                script.onSend = { [script] v in
                    guard let id = v["id"]?.intValue else { return }
                    let m = v["method"]?.stringValue
                    if hangOnCall && (m == "tools/call" || m == "ping") {
                        return   // simulate hang
                    }
                    let result = m == "tools/call" ? "{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}" : "{}"
                    let reply = "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}\n"
                    if m == "initialize" && delayInitNs > 0 {
                        Task {
                            try? await Task.sleep(nanoseconds: delayInitNs)
                            script.feed(reply)
                        }
                    } else {
                        script.feed(reply)
                    }
                }
            }
            func terminate() async {
                events.add("term_start \(name)")
                try? await Task.sleep(nanoseconds: 150_000_000)
                lock.withLock { _exit = .exited(0) }
                script.finish()
                events.add("term_end \(name)")
            }
        }
        final class SeqLauncher: ChildLauncher, @unchecked Sendable {
            let events: EventLog
            private let lock = NSLock(); private var n = 0
            init(_ events: EventLog) { self.events = events }
            func launch(_ spec: ManagedLaunchSpec) throws -> any ManagedChild {
                let i = lock.withLock { n += 1; return n }
                return DelayedChild("c\(i)", events, hangOnCall: i == 1, delayInitNs: i >= 2 ? 100_000_000 : 0)
            }
        }

        let events = EventLog()
        let clock = TestClock()
        let t = ManagedPlaywrightTransport(
            spec: dummySpec,
            launcher: SeqLauncher(events),
            initializeTimeout: 2,
            healthTimeout: 0.05,
            callTimeout: 0.5,
            clock: { clock.date() },
            launchGate: { _ in nil }
        )
        try await t.healthCheck()

        let call1 = Task {
            _ = try? await t.callTool("browser_navigate", arguments: [:])
        }
        let deadline = Date().addingTimeInterval(5)
        while !events.all.contains("term_start c1") && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(events.all.contains("term_start c1"), "c1.terminate() did not start within 5s")
        clock.advance(2)

        // Dispatch two concurrent callTools while c1.terminate() is in flight.
        async let call2 = t.callTool("browser_navigate", arguments: [:])
        async let call3 = t.callTool("browser_navigate", arguments: [:])
        let (r2, r3) = try await (call2, call3)
        XCTAssertEqual(r2["content"]?.arrayValue?.first?["text"]?.stringValue, "ok")
        XCTAssertEqual(r3["content"]?.arrayValue?.first?["text"]?.stringValue, "ok")
        await call1.value

        let replacementLaunches = events.all.filter { $0.hasPrefix("launch ") && $0 != "launch c1" }
        XCTAssertEqual(replacementLaunches.count, 1, "concurrent callers after terminate drain must launch strictly one replacement: \(events.all)")
        await t.shutdown()
    }

    // F2 / B6: call() spawns a detached grandchild -> SIGKILL root within TTL (no manual refresh) -> shutdown sweeps grandchild.
    func testCallSpawnsDetachedGrandchildAndSigkillWithinTTLStillSweepsIt() async throws {
        final class RealShLauncher: ChildLauncher, @unchecked Sendable {
            private let lock = NSLock()
            private var _lastProcess: ManagedProcess?
            var lastProcess: ManagedProcess? { lock.withLock { _lastProcess } }
            func launch(_ spec: ManagedLaunchSpec) throws -> any ManagedChild {
                let script = #"""
                while IFS= read -r line; do
                  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
                  case "$line" in
                    *\"initialize\"*)
                      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"t","version":"1"}}}\n' "$id"
                      ;;
                    *\"ping\"*)
                      printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"
                      ;;
                    *\"tools/call\"*)
                      pidfile=$(mktemp)
                      rm -f "$pidfile"
                      /usr/bin/python3 -c 'import os, sys, subprocess; p = subprocess.Popen(["/bin/sleep", "300"], start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); open(sys.argv[1], "w").write(str(p.pid)); os.waitpid(p.pid, 0)' "$pidfile" &
                      while [ ! -s "$pidfile" ]; do /bin/sleep 0.01; done
                      gc=$(cat "$pidfile")
                      rm -f "$pidfile"
                      printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"%s"}]}}\n' "$id" "$gc"
                      ;;
                  esac
                done
                """#
                let proc = try ManagedProcess.spawn(
                    executable: "/bin/sh",
                    arguments: ["-c", script],
                    environment: ["PATH": "/usr/bin:/bin"],
                    workingDirectory: NSTemporaryDirectory()
                )
                lock.withLock { _lastProcess = proc }
                return proc
            }
        }
        let tree = try InstallTree()
        let clock = TestClock()
        let launcher = RealShLauncher()
        let backend = PlaywrightBackend(
            managed: tree.locator,
            makeTransport: { spec, gate, log in
                ManagedPlaywrightTransport(spec: spec, launcher: launcher, clock: { clock.date() }, log: log, launchGate: gate)
            },
            clock: { clock.date() }
        )
        let s = await backend.status()
        XCTAssertEqual(s, .ready)
        let res = try await backend.call("spawn_gc", arguments: [:])
        let gcText = try XCTUnwrap(res["content"]?.arrayValue?.first?["text"]?.stringValue)
        let gcPid = try XCTUnwrap(Int32(gcText.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertTrue(ProcessTree.isAlive(gcPid), "grandchild must be alive after call()")

        let root = try XCTUnwrap(launcher.lastProcess)
        kill(root.pid, SIGKILL)
        let exitDeadline = Date().addingTimeInterval(3)
        while !root.hasExited && Date() < exitDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(root.hasExited)
        XCTAssertTrue(ProcessTree.isAlive(gcPid), "detached grandchild survives root SIGKILL until swept")

        // Still within 30s healthTTL and without any manual refreshDescendants(): shutdown must sweep gcPid.
        await backend.shutdown()
        let sweepDeadline = Date().addingTimeInterval(5)
        while ProcessTree.isAlive(gcPid) && Date() < sweepDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let aliveAfter = ProcessTree.isAlive(gcPid)
        if aliveAfter { kill(gcPid, SIGKILL) }
        XCTAssertFalse(aliveAfter, "detached grandchild spawned during call() must be swept after root SIGKILL within TTL")
    }

    // F3: Concurrent shutdown() + managedTransportFor() during active shuttingDown must not wipe out newer transport.
    func testConcurrentShutdownDoesNotWipeOutNewerTransport() async throws {
        final class SlowT: PlaywrightTransport, @unchecked Sendable {
            let name: String
            let events: EventLog
            init(_ name: String, _ events: EventLog) { self.name = name; self.events = events; events.add("create \(name)") }
            func healthCheck() async throws {}
            func listTools() async throws -> [JSONValue] { [] }
            func callTool(_ name: String, arguments: JSONValue) async throws -> JSONValue { .object([:]) }
            func shutdown() async {
                events.add("shutdown_start \(name)")
                try? await Task.sleep(nanoseconds: 200_000_000)
                events.add("shutdown_end \(name)")
            }
        }
        let tree = try InstallTree()
        let events = EventLog()
        let lock = NSLock(); nonisolated(unsafe) var count = 0
        let backend = PlaywrightBackend(managed: tree.locator, makeTransport: { _, _, _ in
            let i = lock.withLock { count += 1; return count }
            return SlowT("t\(i)", events)
        })
        let s1 = await backend.status()
        XCTAssertEqual(s1, .ready)

        // Start shutdown of t1; while t1 is shutting down, call status() to create t2.
        let shut1 = Task { await backend.shutdown() }
        let waitDeadline = Date().addingTimeInterval(3)
        while !events.all.contains("shutdown_start t1") && Date() < waitDeadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(events.all.contains("shutdown_start t1"))

        let status2 = Task { await backend.status() }
        await shut1.value
        let s2 = await status2.value
        XCTAssertEqual(s2, .ready)
        let end1 = try XCTUnwrap(events.all.firstIndex(of: "shutdown_end t1"))
        let create2 = try XCTUnwrap(events.all.firstIndex(of: "create t2"))
        XCTAssertLessThan(end1, create2, "t2 must not be created before t1 shutdown finishes")

        // Verify t2 is still active (calling status() does not create t3), then shutdown() tears down t2 cleanly.
        let s3 = await backend.status()
        XCTAssertEqual(s3, .ready)
        XCTAssertEqual(events.all.filter { $0.hasPrefix("create ") }, ["create t1", "create t2"])
        await backend.shutdown()
        XCTAssertTrue(events.all.contains("shutdown_end t2"))
        let peekAfter = await backend.peekStatus()
        XCTAssertNil(peekAfter)
    }

    // F7(1) + F4: ManagedPlaywrightTransport + TestClock real restart/cache matrix across status/peekStatus/tools/call.
    func testManagedRestartAndCacheMatrixWithTestClock() async throws {
        final class ScriptedChild: ManagedChild, @unchecked Sendable {
            let script = ScriptedChannel()
            var channel: any StdioChannel { script }
            private let lock = NSLock()
            private var _exit: ExitInfo?
            var stderrClass: StderrClass?
            var hasExited: Bool { lock.withLock { _exit != nil } }
            var exitInfo: ExitInfo? { lock.withLock { _exit } }
            init() {
                script.onSend = { [script] v in
                    guard let id = v["id"]?.intValue else { return }
                    let m = v["method"]?.stringValue
                    if m == "tools/list" {
                        script.feed("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":[{\"name\":\"browser_navigate\"}]}}\n")
                    } else if m == "tools/call" {
                        script.feed("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}}\n")
                    } else {
                        script.feed("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{}}\n")
                    }
                }
            }
            func crash() {
                lock.withLock { _exit = .exited(1) }
                script.finish()
            }
            func terminate() async {
                lock.withLock { if _exit == nil { _exit = .exited(0) } }
                script.finish()
            }
        }
        final class SeqLauncher: ChildLauncher, @unchecked Sendable {
            private let lock = NSLock()
            private var children: [ScriptedChild] = []
            var count: Int { lock.withLock { children.count } }
            func child(at index: Int) -> ScriptedChild { lock.withLock { children[index] } }
            func launch(_ spec: ManagedLaunchSpec) throws -> any ManagedChild {
                let c = ScriptedChild()
                lock.withLock { children.append(c) }
                return c
            }
        }
        let tree = try InstallTree()
        let clock = TestClock()
        let launcher = SeqLauncher()
        let backend = PlaywrightBackend(
            managed: tree.locator,
            makeTransport: { spec, gate, log in
                ManagedPlaywrightTransport(
                    spec: spec,
                    launcher: launcher,
                    initializeTimeout: 1,
                    healthTimeout: 0.2,
                    callTimeout: 0.2,
                    clock: { clock.date() },
                    log: log,
                    launchGate: gate
                )
            },
            clock: { clock.date() }
        )

        // 1. Ready state: status, tools, call all work and populate caches.
        let s1 = await backend.status()
        XCTAssertEqual(s1, .ready)
        let tools1 = await backend.tools()
        XCTAssertEqual(tools1.count, 1)
        let call1 = try await backend.call("browser_navigate", arguments: [:])
        XCTAssertEqual(call1["content"]?.arrayValue?.first?["text"]?.stringValue, "ok")

        // 2. Child 1 dies -> call() detects dead child, records failure, enters 1s backoff (isRestarting).
        launcher.child(at: 0).crash()
        do {
            _ = try await backend.call("browser_navigate", arguments: [:])
            XCTFail("expected error after child crash")
        } catch let err as BrowserBackendError {
            XCTAssertNotEqual(err.errorClass, "playwright_unavailable")
        }
        let probedAfterError = await backend.isProbed
        XCTAssertFalse(probedAfterError, "health must be cleared after transport error")

        // 3. While in backoff: status, peekStatus, tools, and call() all report restarting and never resurrect stale .ready or tools.
        let sRestart = await backend.status()
        XCTAssertEqual(sRestart, .unavailable("playwright_restarting"))
        let pRestart = await backend.peekStatus()
        XCTAssertEqual(pRestart, .unavailable("playwright_restarting"))
        let tRestart = await backend.tools()
        XCTAssertTrue(tRestart.isEmpty, "tools() must not return stale toolCache while restarting")
        do {
            _ = try await backend.call("browser_navigate", arguments: [:])
            XCTFail("expected playwright_restarting from call()")
        } catch let err as BrowserBackendError {
            XCTAssertEqual(err.errorClass, "playwright_restarting")
            XCTAssertFalse(err.setupLost)
        }
        let probedWhileRestarting = await backend.isProbed
        XCTAssertFalse(probedWhileRestarting)

        // 4. Advance clock past 1s backoff -> recovers with child 2.
        clock.advance(2)
        let sRecover = await backend.status()
        XCTAssertEqual(sRecover, .ready)
        let toolsRecover = await backend.tools()
        XCTAssertEqual(toolsRecover.count, 1)
        let callRecover = try await backend.call("browser_navigate", arguments: [:])
        XCTAssertEqual(callRecover["content"]?.arrayValue?.first?["text"]?.stringValue, "ok")
        XCTAssertEqual(launcher.count, 2)
        await backend.shutdown()
    }

    // F7(2): shuttingDown path matrix — locate() failure and launch-gate failure both call shutdown().
    func testShuttingDownLocateFailureAndLaunchGateFailureMatrix() async throws {
        // Case A: locate() failure after transport was active calls shutdown() and clears health.
        let tree = try InstallTree()
        let events = EventLog()
        let backend = PlaywrightBackend(managed: tree.locator, makeTransport: { _, _, _ in
            RecordingTransport("t1", events)
        })
        let s1 = await backend.status()
        XCTAssertEqual(s1, .ready)
        let manifestURL = tree.root.appendingPathComponent("install.json")
        try FileManager.default.removeItem(at: manifestURL)
        let sLocateFail = await backend.status()
        XCTAssertEqual(sLocateFail, .needsSetup("playwright_not_installed"))
        XCTAssertTrue(events.all.contains("shutdown t1"), "locate() failure must shut down active transport")
        let probedAfterLocateFail = await backend.isProbed
        XCTAssertFalse(probedAfterLocateFail)

        // Case B: launch-gate failure (chromeCheckFailedAtLaunch) calls shutdown() and clears health.
        final class GateFailTransport: PlaywrightTransport, @unchecked Sendable {
            let events: EventLog
            private let lock = NSLock()
            private var checks = 0
            init(_ events: EventLog) { self.events = events }
            func healthCheck() async throws {
                let n = lock.withLock { checks += 1; return checks }
                if n > 1 { throw PlaywrightTransportError(errorClass: "chrome_missing") }
            }
            func listTools() async throws -> [JSONValue] { [] }
            func callTool(_ name: String, arguments: JSONValue) async throws -> JSONValue { .object([:]) }
            func shutdown() async { events.add("shutdown gate_t") }
        }
        let tree2 = try InstallTree()
        let events2 = EventLog()
        let clock = TestClock()
        let backend2 = PlaywrightBackend(
            managed: tree2.locator,
            makeTransport: { _, _, _ in GateFailTransport(events2) },
            clock: { clock.date() }
        )
        let s2 = await backend2.status()
        XCTAssertEqual(s2, .ready)
        clock.advance(PlaywrightBackend.healthTTL + 1)
        let sGateFail = await backend2.status()
        XCTAssertEqual(sGateFail, .needsSetup("chrome_missing"))
        XCTAssertTrue(events2.all.contains("shutdown gate_t"), "chromeCheckFailedAtLaunch must shut down active transport")
        let probedAfterGateFail = await backend2.isProbed
        XCTAssertFalse(probedAfterGateFail)
    }
}
