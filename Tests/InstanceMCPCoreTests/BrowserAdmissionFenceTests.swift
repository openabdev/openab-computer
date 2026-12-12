import XCTest
@testable import InstanceMCPCore

/// Admission fencing (PR #345 Round 5: F-A1, F-A2, F-B, F-C).
final class BrowserAdmissionFenceTests: XCTestCase {
    private func text(_ v: JSONValue) -> String {
        v["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined(separator: "\n") ?? ""
    }

    /// Backend with scripted tab state, call counters and an optional suspension point on `browser_click`.
    final class FenceBackend: BrowserBackend, @unchecked Sendable {
        let id: BrowserBackendID = .playwright
        private let lock = NSLock()
        private var _statusCalls = 0
        private var _toolsCalls = 0
        private var _calls: [String] = []
        var tabs: [(title: String, url: String)] = [("U", "https://u.example")]
        var activeIdx = 0
        let clickEntered = AsyncStream<Void>.makeStream()
        let clickRelease = AsyncStream<Void>.makeStream()
        var suspendClick = false

        var statusCalls: Int { lock.withLock { _statusCalls } }
        var toolsCalls: Int { lock.withLock { _toolsCalls } }
        var calls: [String] { lock.withLock { _calls } }
        func resetCounters() { lock.withLock { _statusCalls = 0; _toolsCalls = 0; _calls = [] } }

        func status() async -> BrowserBackendStatus { lock.withLock { _statusCalls += 1 }; return .ready }
        func tools() async -> [JSONValue] {
            lock.withLock { _toolsCalls += 1 }
            return BrowserToolCatalog.allNames.map { ["name": .string($0), "inputSchema": ["type": "object", "properties": [:]]] }
        }
        func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
            lock.withLock { _calls.append(name) }
            let args = arguments.objectValue ?? [:]
            if name == "browser_tabs" {
                let action = args["action"]?.stringValue ?? "list"
                if action == "list" {
                    let lines = tabs.enumerated().map { idx, t in
                        "- \(idx): \(idx == activeIdx ? "(current) " : "")[\(t.title)] (\(t.url))"
                    }.joined(separator: "\n")
                    return ["content": [["type": "text", "text": .string(lines)]]]
                }
                if action == "new" {
                    tabs.append(("T\(tabs.count)", args["url"]?.stringValue ?? "https://t\(tabs.count).example"))
                    activeIdx = tabs.count - 1
                    return ["content": [["type": "text", "text": "Opened"]]]
                }
                if action == "select", let idx = args["index"]?.intValue, tabs.indices.contains(idx) {
                    activeIdx = idx
                    return ["content": [["type": "text", "text": "Selected"]]]
                }
            }
            if name == "browser_click" {
                if suspendClick {
                    clickEntered.continuation.yield()
                    var it = clickRelease.stream.makeAsyncIterator()
                    _ = await it.next()
                }
                if args["element"]?.stringValue == "open-popup" {
                    tabs.append(("Popup", "https://popup.example"))
                    activeIdx = tabs.count - 1
                }
                return ["content": [["type": "text", "text": "clicked"]]]
            }
            if name == "browser_snapshot" {
                return ["content": [["type": "text", "text": .string("url=\(tabs[activeIdx].url)")]]]
            }
            return ["content": [["type": "text", "text": "ok"]]]
        }
    }

    // F-A1: a request admitted before DELETE/release must not re-acquire the lease afterwards.
    func testStaleAdmissionAfterReleaseIsRejectedWithoutBackendCallOrLease() async {
        let backend = FenceBackend()
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        let stamp = router.fence.stamp()           // transport admission (before DELETE)
        await router.releaseOwner("sid-1")         // DELETE /mcp lands afterwards
        let res = await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "sid-1", admission: stamp))
        XCTAssertEqual(res["isError"], true)
        XCTAssertTrue(text(res).contains("Session disconnected."), "\(res)")
        let holder = await router.driverLeaseHolder
        XCTAssertNil(holder)
        XCTAssertFalse(backend.calls.contains("browser_snapshot"))

        // A fresh admission after the release is fine.
        let ok = await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "sid-1", admission: router.fence.stamp()))
        XCTAssertNotEqual(ok["isError"], true, "\(ok)")
    }

    // F-A2 / B11-2: release lands while a click is suspended in the backend; the popup it creates
    // must not resurrect groups, and the next driver starts clean.
    func testReleaseDuringInFlightClickDoesNotResurrectGroupsOrPolluteNextDriver() async {
        let backend = FenceBackend()
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        let alice = BrowserConnection(key: "alice")
        _ = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1"], alice)
        backend.suspendClick = true
        let task = Task { await router.call("browser_click", arguments: ["group": "g1", "element": "open-popup"], alice) }
        var it = backend.clickEntered.stream.makeAsyncIterator()
        _ = await it.next()
        await router.releaseOwner("alice")
        backend.clickRelease.continuation.yield()
        let res = await task.value
        XCTAssertEqual(res["isError"], true, "\(res)")
        XCTAssertTrue(text(res).contains("Session disconnected."), "\(res)")
        let groups = await router.activeLeaseGroupCount
        let holder = await router.driverLeaseHolder
        XCTAssertEqual(groups, 0)
        XCTAssertNil(holder)

        // Bob takes over: his parameterless call does not inherit alice's g1.
        backend.suspendClick = false
        let bob = BrowserConnection(key: "bob")
        let snap = await router.call("browser_snapshot", arguments: [:], bob)
        XCTAssertNotEqual(snap["isError"], true, "\(snap)")
        let g1 = await router.ownerForGroup("g1")
        XCTAssertNil(g1)
    }

    // F-A2: a new lease defensively drops residual groups.
    func testNewLeaseClearsResidualGroups() {
        var coord = BrowserTabCoordinator(leaseTTL: 60)
        let now = Date()
        XCTAssertNil(coord.acquireOrRenewDriverLease(holderKey: "alice", backendId: .playwright, now: now))
        coord.reconcile(parsed: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: true)])
        coord.claimNewTabs(
            parsedAfter: [
                .init(index: 0, title: "U", url: "https://u.example", isCurrent: false),
                .init(index: 1, title: "A", url: "https://a.example", isCurrent: true),
            ],
            beforeTabs: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: true)],
            group: "g1"
        )
        XCTAssertEqual(coord.activeGroupCount, 1)
        // Simulate residue: lease dropped without group cleanup (e.g. write-back after release).
        coord.dropLeaseOnlyForTesting()
        XCTAssertNil(coord.acquireOrRenewDriverLease(holderKey: "bob", backendId: .playwright, now: now))
        XCTAssertEqual(coord.activeGroupCount, 0)
        XCTAssertNil(coord.currentActiveIndex())
    }

    // F-B: a rejected caller triggers no status()/tools() backend RPCs; backend comes from the lease.
    func testBusyPrecheckRunsBeforeStatusAndToolsRPCs() async {
        let backend = FenceBackend()
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        _ = await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "alice"))
        backend.resetCounters()
        let res = await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "bob"))
        XCTAssertEqual(res["structuredContent"]?["code"]?.stringValue, "BROWSER_BUSY", "\(res)")
        XCTAssertEqual(res["structuredContent"]?["backend"]?.stringValue, "playwright")
        XCTAssertEqual(backend.statusCalls, 0)
        XCTAssertEqual(backend.toolsCalls, 0)
        XCTAssertTrue(backend.calls.isEmpty)
    }

    // F-C: bounded, prunable retention that never un-fences a stale admission.
    func testAdmissionFenceIsBoundedAndPrunedWithoutUnfencingStaleStamps() {
        let fence = AdmissionFence()
        let t0 = Date()
        let early = fence.stamp()
        for i in 0..<1500 { fence.release("sid-\(i)", at: t0, ttl: 1800, cap: 1024) }
        XCTAssertLessThanOrEqual(fence.count, 1024)
        // Oldest entries were evicted; a call admitted before them is still fenced (floor).
        XCTAssertTrue(fence.isStale("sid-0", stamp: early))
        // The newest release is still tracked exactly.
        let mid = fence.stamp()
        XCTAssertFalse(fence.isStale("sid-1499", stamp: mid))
        XCTAssertTrue(fence.isStale("sid-1499", stamp: early))
        // A live session admitted after all releases is unaffected.
        let fresh = fence.stamp()
        XCTAssertFalse(fence.isStale("live-session", stamp: fresh))

        // TTL pruning empties the map; later admissions are unaffected.
        fence.prune(now: t0.addingTimeInterval(1801), ttl: 1800, cap: 1024)
        XCTAssertEqual(fence.count, 0)
        XCTAssertFalse(fence.isStale("live-session", stamp: fence.stamp()))
        XCTAssertFalse(fence.isStale("sid-1499", stamp: fence.stamp()))
    }
}
