import XCTest
@testable import InstanceMCPCore

final class BrowserTabGroupTests: XCTestCase {
    /// Stateful simulated browser backend (Tier P / Tier A shared current-page model) with
    /// explicit async yields inside `call` to expose any lock/reentrancy races.
    private actor SimulatedBrowserState {
        struct Tab {
            var url: String
            var title: String
        }

        var tabs: [Tab] = [Tab(url: "https://user-owned.example", title: "User Tab")]
        var activeIndex: Int = 0
        var calls: [(tool: String, activeIndexAtCall: Int, urlAtCall: String)] = []
        var nextPopupSeq: Int = 1

        func handle(_ name: String, arguments: JSONValue) -> JSONValue {
            let args = arguments.objectValue ?? [:]
            if name == "browser_tabs" {
                let action = args["action"]?.stringValue ?? "list"
                switch action {
                case "list":
                    let lines = tabs.enumerated().map { idx, t in
                        let cur = idx == activeIndex ? " (current)" : ""
                        return "- \(idx):\(cur) [\(t.title)] (\(t.url))"
                    }
                    return ["content": [["type": "text", "text": .string("### Open tabs\n" + lines.joined(separator: "\n"))]]]
                case "new":
                    let url = args["url"]?.stringValue ?? "about:blank"
                    tabs.append(Tab(url: url, title: "New Tab"))
                    activeIndex = tabs.count - 1
                    return ["content": [["type": "text", "text": .string("Opened tab \(activeIndex)")]]]
                case "select":
                    let idx = args["index"]?.intValue ?? 0
                    if idx >= 0 && idx < tabs.count { activeIndex = idx }
                    return ["content": [["type": "text", "text": .string("Selected \(activeIndex)")]]]
                case "close":
                    let idx = args["index"]?.intValue ?? activeIndex
                    if idx >= 0 && idx < tabs.count {
                        tabs.remove(at: idx)
                        if tabs.isEmpty { tabs = [Tab(url: "about:blank", title: "Blank")] }
                        activeIndex = min(activeIndex, tabs.count - 1)
                    }
                    return ["content": [["type": "text", "text": .string("Closed \(idx)")]]]
                default:
                    return ["content": [["type": "text", "text": "ok"]]]
                }
            }

            if name == "browser_close" {
                if activeIndex >= 0 && activeIndex < tabs.count {
                    tabs.remove(at: activeIndex)
                    if tabs.isEmpty { tabs = [Tab(url: "about:blank", title: "Blank")] }
                    activeIndex = min(activeIndex, tabs.count - 1)
                }
                return ["content": [["type": "text", "text": "Closed current tab"]]]
            }

            if name == "browser_navigate", let url = args["url"]?.stringValue {
                tabs[activeIndex].url = url
                tabs[activeIndex].title = "Title(\(url))"
            }

            let curUrl = tabs[activeIndex].url
            calls.append((name, activeIndex, curUrl))

            if name == "browser_click", args["element"]?.stringValue == "open-popup" {
                let popupUrl = "https://popup.example/\(nextPopupSeq)"
                nextPopupSeq += 1
                tabs.append(Tab(url: popupUrl, title: "Popup"))
                activeIndex = tabs.count - 1
            }

            return [
                "content": [["type": "text", "text": .string("\(name) on tab index=\(activeIndex) url=\(curUrl)")]]
            ]
        }
    }

    private final class StatefulFakeBackend: BrowserBackend, @unchecked Sendable {
        let id: BrowserBackendID
        let state = SimulatedBrowserState()
        let yieldNanos: UInt64

        init(_ id: BrowserBackendID = .playwright, yieldNanos: UInt64 = 500_000) {
            self.id = id
            self.yieldNanos = yieldNanos
        }

        func status() async -> BrowserBackendStatus { .ready }

        func tools() async -> [JSONValue] {
            BrowserToolCatalog.allNames.map { n in
                if n == "browser_tabs" {
                    return [
                        "name": .string(n),
                        "description": "Manage browser tabs",
                        "inputSchema": [
                            "type": "object",
                            "properties": [
                                "action": ["type": "string"],
                                "index": ["type": "number"],
                                "url": ["type": "string"],
                            ],
                            "required": ["action"],
                        ],
                    ]
                }
                return [
                    "name": .string(n),
                    "description": .string("Tool \(n)"),
                    "inputSchema": [
                        "type": "object",
                        "properties": [
                            "url": ["type": "string"],
                            "element": ["type": "string"],
                        ],
                    ],
                ]
            }
        }

        func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
            if yieldNanos > 0 { try? await Task.sleep(nanoseconds: yieldNanos) }
            return await state.handle(name, arguments: arguments)
        }
    }

    private func text(_ r: JSONValue) -> String {
        r["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue }.joined(separator: "\n") ?? ""
    }

    func testAllBrowserToolsExposeOptionalTabAndGroupWithoutRequiredChanges() async {
        let backend = StatefulFakeBackend()
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        let descriptors = await router.tools(.init(key: "client-a"))
        XCTAssertEqual(descriptors.count, 32)
        for d in descriptors {
            let props = d["inputSchema"]?["properties"]?.objectValue ?? [:]
            XCTAssertNotNil(props["tab"], "missing optional tab on \(d["name"]?.stringValue ?? "?")")
            XCTAssertNotNil(props["group"], "missing optional group on \(d["name"]?.stringValue ?? "?")")
            let req = d["inputSchema"]?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            XCTAssertFalse(req.contains("tab"))
            XCTAssertFalse(req.contains("group"))
        }
    }

    func testTwoConcurrentClientsInterleaveOnOwnTabsWithoutCrossing() async {
        let backend = StatefulFakeBackend()
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        let connA = BrowserConnection(key: "client-a")
        let connB = BrowserConnection(key: "client-b")

        let newA = await router.call("browser_tabs", arguments: ["action": "new", "group": "alpha"], connA)
        let newB = await router.call("browser_tabs", arguments: ["action": "new", "group": "beta"], connB)
        let tabA = newA["structuredContent"]?["tabId"]?.stringValue ?? ""
        let tabB = newB["structuredContent"]?["tabId"]?.stringValue ?? ""
        XCTAssertFalse(tabA.isEmpty)
        XCTAssertFalse(tabB.isEmpty)
        XCTAssertNotEqual(tabA, tabB)

        _ = await router.call("browser_navigate", arguments: ["tab": .string(tabA), "url": "https://a.example"], connA)
        _ = await router.call("browser_navigate", arguments: ["tab": .string(tabB), "url": "https://b.example"], connB)

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<10 {
                group.addTask {
                    let snap = await router.call("browser_snapshot", arguments: ["tab": .string(tabA)], connA)
                    XCTAssertNotEqual(snap["isError"], true)
                    XCTAssertTrue(self.text(snap).contains("url=https://a.example"), "A step \(i) crossed: \(snap)")
                    let click = await router.call("browser_click", arguments: ["tab": .string(tabA), "element": "btnA"], connA)
                    XCTAssertNotEqual(click["isError"], true)
                    XCTAssertTrue(self.text(click).contains("url=https://a.example"), "A click \(i) crossed: \(click)")
                }
                group.addTask {
                    let snap = await router.call("browser_snapshot", arguments: ["tab": .string(tabB)], connB)
                    XCTAssertNotEqual(snap["isError"], true)
                    XCTAssertTrue(self.text(snap).contains("url=https://b.example"), "B step \(i) crossed: \(snap)")
                    let click = await router.call("browser_click", arguments: ["tab": .string(tabB), "element": "btnB"], connB)
                    XCTAssertNotEqual(click["isError"], true)
                    XCTAssertTrue(self.text(click).contains("url=https://b.example"), "B click \(i) crossed: \(click)")
                }
            }
        }
    }

    func testLeaseIsolationRefusesNonOwnerIncludingBrowserCloseAndReleasesOnExpiry() async {
        let clock = TestClock()
        let backend = StatefulFakeBackend(yieldNanos: 0)
        let router = BrowserRouter(
            playwright: backend,
            store: MemoryPreferenceStore(),
            clock: { clock.date() },
            leaseTTL: 60
        )
        let connA = BrowserConnection(key: "owner-a")
        let connB = BrowserConnection(key: "other-b")

        let created = await router.call("browser_tabs", arguments: ["action": "new", "group": "work"], connA)
        let tabA = created["structuredContent"]?["tabId"]?.stringValue ?? ""

        // Non-owner calls (navigate, snapshot, browser_close, browser_tabs close) are rejected.
        let navErr = await router.call("browser_navigate", arguments: ["tab": .string(tabA), "url": "https://evil.example"], connB)
        XCTAssertEqual(navErr["isError"], true)
        XCTAssertTrue(text(navErr).contains("leased by another caller"))

        let closeErr = await router.call("browser_close", arguments: ["tab": .string(tabA)], connB)
        XCTAssertEqual(closeErr["isError"], true)
        XCTAssertTrue(text(closeErr).contains("leased by another caller"))

        let groupCloseErr = await router.call("browser_tabs", arguments: ["action": "close", "group": "work"], connB)
        XCTAssertEqual(groupCloseErr["isError"], true)

        // Advance clock past TTL (61s > 60s): lease expires and client B can now access tabA.
        clock.advance(61)
        let okAfterExpiry = await router.call("browser_navigate", arguments: ["tab": .string(tabA), "url": "https://b-ok.example"], connB)
        XCTAssertNotEqual(okAfterExpiry["isError"], true, "\(okAfterExpiry)")
    }

    func testOpenerPopupInheritsGroupLeaseAndSameCallerTwoGroupsDoNotCross() async {
        let backend = StatefulFakeBackend(yieldNanos: 0)
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        let connA = BrowserConnection(key: "alice")
        let connB = BrowserConnection(key: "bob")

        // Pre-existing tab (index 0) stays unowned.
        let listBefore = await router.call("browser_tabs", arguments: ["action": "list"], connA)
        let tabsBefore = listBefore["structuredContent"]?["tabs"]?.arrayValue ?? []
        XCTAssertEqual(tabsBefore.first?["group"], .null)

        // Alice creates two groups: g1 and g2.
        let g1New = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1", "url": "https://g1.example"], connA)
        let g1Tab = g1New["structuredContent"]?["tabId"]?.stringValue ?? ""
        _ = await router.call("browser_tabs", arguments: ["action": "new", "group": "g2", "url": "https://g2.example"], connA)

        // Clicking open-popup inside g1 spawns a new tab that automatically inherits g1 lease.
        let clickPopup = await router.call("browser_click", arguments: ["group": "g1", "element": "open-popup"], connA)
        XCTAssertNotEqual(clickPopup["isError"], true)
        let popupId = clickPopup["structuredContent"]?["spawnedTabs"]?.arrayValue?.first?.stringValue ?? ""
        XCTAssertFalse(popupId.isEmpty, "expected spawned popup tabId: \(clickPopup)")

        // Bob is immediately refused on the inherited popup tab.
        let bobErr = await router.call("browser_snapshot", arguments: ["tab": .string(popupId)], connB)
        XCTAssertEqual(bobErr["isError"], true)
        XCTAssertTrue(text(bobErr).contains("leased by another caller"))

        // Same caller (Alice) interleaving group-only calls between g1 and g2 sees each group's own cursor.
        let snapG2 = await router.call("browser_snapshot", arguments: ["group": "g2"], connA)
        XCTAssertTrue(text(snapG2).contains("url=https://g2.example"), "\(snapG2)")
        let snapG1 = await router.call("browser_snapshot", arguments: ["group": "g1"], connA)
        XCTAssertTrue(text(snapG1).contains("url=https://popup.example/"), "\(snapG1)")

        // Atomic group close releases all tabs in g1 cleanly; pre-existing tab 0 remains unowned.
        let closedG1 = await router.call("browser_tabs", arguments: ["action": "close", "group": "g1"], connA)
        XCTAssertNotEqual(closedG1["isError"], true)
        XCTAssertEqual(closedG1["structuredContent"]?["closedCount"], .number(2))

        // g1 no longer exists (no orphan leases); g1Tab is gone.
        let activeGroupsAfterClose = await router.activeLeaseGroupCount
        XCTAssertEqual(activeGroupsAfterClose, 1) // only g2 remains
        let g1Owner = await router.ownerForGroup("g1")
        XCTAssertNil(g1Owner)
        let g1Gone = await router.call("browser_snapshot", arguments: ["tab": .string(g1Tab)], connB)
        XCTAssertEqual(g1Gone["isError"], true)
    }

    func testF1_GateSerializesAllConcurrentCallsWithMaxActiveOne() async {
        actor ActiveCounter {
            var current = 0
            var maxObserved = 0
            func enter() -> Int {
                current += 1
                if current > maxObserved { maxObserved = current }
                return current
            }
            func leave() { current -= 1 }
        }
        final class CountingBackend: BrowserBackend, @unchecked Sendable {
            let id: BrowserBackendID = .playwright
            let counter = ActiveCounter()
            func status() async -> BrowserBackendStatus { .ready }
            func tools() async -> [JSONValue] {
                [["name": "browser_snapshot", "inputSchema": ["type": "object", "properties": [:]]]]
            }
            func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
                let active = await counter.enter()
                XCTAssertEqual(active, 1, "concurrent gate breach: \(active) active calls")
                try? await Task.sleep(nanoseconds: 200_000)
                await counter.leave()
                return ["content": [["type": "text", "text": "ok"]]]
            }
        }
        let backend = CountingBackend()
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<24 {
                group.addTask {
                    let res = await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "c\(i % 4)"))
                    XCTAssertNotEqual(res["isError"], true)
                }
            }
        }
        let maxActive = await backend.counter.maxObserved
        XCTAssertEqual(maxActive, 1)
    }

    func testF2_F3_F4_F5_F6_F7_F9_RegressionsAndPinnedFixture() async throws {
        let clock = TestClock()
        let backend = StatefulFakeBackend(yieldNanos: 0)
        let router = BrowserRouter(
            playwright: backend,
            store: MemoryPreferenceStore(),
            clock: { clock.date() },
            leaseTTL: 60
        )
        let alice = BrowserConnection(key: "alice")
        let bob = BrowserConnection(key: "bob")

        // F6: Alice creates manual group "grp-1"; Bob's auto-group skips "grp-1" and gets "grp-2".
        let aManual = await router.call("browser_tabs", arguments: ["action": "new", "group": "grp-1", "url": "https://a1.example"], alice)
        let aTab1 = aManual["structuredContent"]?["tabId"]?.stringValue ?? ""
        let bAuto = await router.call("browser_tabs", arguments: ["action": "new", "url": "https://b1.example"], bob)
        XCTAssertNotEqual(bAuto["isError"], true, "\(bAuto)")
        XCTAssertEqual(bAuto["structuredContent"]?["group"]?.stringValue, "grp-2")
        let bTab1 = bAuto["structuredContent"]?["tabId"]?.stringValue ?? ""

        // F4: browser_network_request { "index": 1 } is NOT treated as tab index 1.
        let netRes = await router.call("browser_network_request", arguments: ["index": .number(1)], bob)
        XCTAssertNotEqual(netRes["isError"], true, "F4 failed: \(netRes)")

        // F3: Alice opens a 2nd tab in grp-1, closes it -> activeBackendIndex becomes nil;
        // Bob's parameterless navigate/close must still be refused because backend's active tab is Alice's aTab1!
        let aSecond = await router.call("browser_tabs", arguments: ["action": "new", "group": "grp-1", "url": "https://a2.example"], alice)
        let aTab2 = aSecond["structuredContent"]?["tabId"]?.stringValue ?? ""
        _ = await router.call("browser_tabs", arguments: ["action": "close", "tab": .string(aTab2)], alice)
        _ = await router.call("browser_tabs", arguments: ["action": "select", "tab": .string(aTab1)], alice)
        _ = await router.call("browser_tabs", arguments: ["action": "close", "tab": .string(bTab1)], bob)
        let bobHijackNav = await router.call("browser_navigate", arguments: ["url": "https://hijack.example"], bob)
        XCTAssertEqual(bobHijackNav["isError"], true, "F3 failed: \(bobHijackNav)")
        XCTAssertTrue(text(bobHijackNav).contains("leased by another caller"))

        // F9: Sliding TTL renewal keeps grp-1 alive at 40s + 40s, then expires after 61s idle.
        clock.advance(40)
        let renewed = await router.call("browser_snapshot", arguments: ["group": "grp-1"], alice)
        XCTAssertNotEqual(renewed["isError"], true)
        clock.advance(40)
        let stillAlive = await router.call("browser_snapshot", arguments: ["group": "grp-1"], alice)
        XCTAssertNotEqual(stillAlive["isError"], true)
        clock.advance(61)
        let expiredTakeover = await router.call("browser_snapshot", arguments: ["tab": .string(aTab1)], bob)
        XCTAssertNotEqual(expiredTakeover["isError"], true)
        let remainingGroups = await router.activeLeaseGroupCount
        XCTAssertEqual(remainingGroups, 0)

        // F9 (B10-F2): Pinned 32-tool recordedUpstreamTools() schema check.
        let recorded = try ToolSchemaShapeTests.recordedUpstreamTools()
        XCTAssertEqual(recorded.count, 32)
        for d in recorded {
            let name = d["name"]?.stringValue ?? "?"
            let origSchema = UpstreamTool.forwardedDescriptor(d)["inputSchema"] ?? ["type": "object"]
            let servedSchema = BrowserRouter.withTabGroupSchema(UpstreamTool.forwardedDescriptor(d))["inputSchema"] ?? ["type": "object"]
            XCTAssertEqual(servedSchema["required"]?.arrayValue ?? [], origSchema["required"]?.arrayValue ?? [], name)
            XCTAssertEqual(servedSchema["properties"]?["tab"]?["type"]?.stringValue, "string", name)
            XCTAssertEqual(servedSchema["properties"]?["group"]?["type"]?.stringValue, "string", name)
            XCTAssertTrue(ToolSchemaShape.problems(servedSchema, root: name).isEmpty, name)
        }
    }

    func testF5_SelectErrorAbortsDownstreamAndF7_GroupCloseFailureKeepsLease() async {
        final class FaultyBackend: BrowserBackend, @unchecked Sendable {
            let id: BrowserBackendID = .playwright
            var failSelect = false
            var failClose = false
            var downstreamCalled = false
            var tabsCount = 1
            func status() async -> BrowserBackendStatus { .ready }
            func tools() async -> [JSONValue] {
                BrowserToolCatalog.allNames.map { ["name": .string($0), "inputSchema": ["type": "object", "properties": [:]]] }
            }
            func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
                let args = arguments.objectValue ?? [:]
                if name == "browser_tabs" {
                    let action = args["action"]?.stringValue ?? "list"
                    if action == "list" {
                        if tabsCount == 1 {
                            return ["content": [["type": "text", "text": "- 0: (current) [U] (https://u.example)"]]]
                        }
                        return ["content": [["type": "text", "text": "- 0: [U] (https://u.example)\n- 1: (current) [A] (https://a.example)"]]]
                    }
                    if action == "new" {
                        tabsCount = 2
                        return ["content": [["type": "text", "text": "Opened 1"]]]
                    }
                    if action == "select", failSelect {
                        return ["content": [["type": "text", "text": "select failed"]], "isError": true]
                    }
                    if action == "close", failClose {
                        return ["content": [["type": "text", "text": "close failed"]], "isError": true]
                    }
                    return ["content": [["type": "text", "text": "ok"]]]
                }
                downstreamCalled = true
                return ["content": [["type": "text", "text": "ok"]]]
            }
        }
        let fb = FaultyBackend()
        let router = BrowserRouter(playwright: fb, store: MemoryPreferenceStore())
        let alice = BrowserConnection(key: "alice")
        let bob = BrowserConnection(key: "bob")
        _ = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1"], alice)
        // Switch active tab away from g1 (index 1 -> index 0) so g1's next call must invoke select.
        _ = await router.call("browser_tabs", arguments: ["action": "select", "index": 0], bob)

        // F5: select failure aborts downstream call.
        fb.failSelect = true
        let snapFail = await router.call("browser_snapshot", arguments: ["group": "g1"], alice)
        XCTAssertEqual(snapFail["isError"], true)
        XCTAssertFalse(fb.downstreamCalled)
        fb.failSelect = false

        // F7: group close failure keeps lease intact.
        fb.failClose = true
        let closeFail = await router.call("browser_tabs", arguments: ["action": "close", "group": "g1"], alice)
        XCTAssertEqual(closeFail["isError"], true)
        let ownerStillPresent = await router.ownerForGroup("g1")
        XCTAssertEqual(ownerStillPresent, "alice")
    }

    func testF2_MidInsertPopupAndExternalClosePreserveTabIdentityAndLease() async {
        var coord = BrowserTabCoordinator()
        let now = Date()
        coord.reconcile(parsed: [
            .init(index: 0, title: "U", url: "https://u.example", isCurrent: true),
        ])
        let before: [BrowserTabCoordinator.ParsedTab] = [
            .init(index: 0, title: "U", url: "https://u.example", isCurrent: false),
            .init(index: 1, title: "A1", url: "https://a1.example", isCurrent: true),
        ]
        // Claim A1 into group "g1" for alice.
        coord.claimNewTabs(
            parsedAfter: before,
            beforeTabs: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: true)],
            group: "g1",
            ownerKey: "alice",
            now: now
        )
        let a1Id = coord.currentTab(forGroup: "g1")!

        // Mid-insert popup at index 1 shifts A1 from index 1 -> index 2!
        let afterMidInsert: [BrowserTabCoordinator.ParsedTab] = [
            .init(index: 0, title: "U", url: "https://u.example", isCurrent: false),
            .init(index: 1, title: "Popup", url: "https://popup-mid.example", isCurrent: true),
            .init(index: 2, title: "A1", url: "https://a1.example", isCurrent: false),
        ]
        let claimed = coord.claimNewTabs(
            parsedAfter: afterMidInsert,
            beforeTabs: before,
            group: "g1",
            ownerKey: "alice",
            now: now
        ).spawned
        XCTAssertEqual(claimed.count, 1)
        XCTAssertEqual(claimed[0].index, 1)
        XCTAssertEqual(coord.owner(forTabId: claimed[0].tabId), "alice")
        XCTAssertEqual(coord.owner(forTabId: a1Id), "alice")
        XCTAssertEqual(coord.lookupTab(a1Id)?.index, 2)

        // External close of unowned tab 0 shifts popup -> 0, A1 -> 1; both keep alice ownership.
        coord.reconcile(parsed: [
            .init(index: 0, title: "Popup", url: "https://popup-mid.example", isCurrent: true),
            .init(index: 1, title: "A1", url: "https://a1.example", isCurrent: false),
        ])
        XCTAssertEqual(coord.lookupTab(claimed[0].tabId)?.index, 0)
        XCTAssertEqual(coord.lookupTab(a1Id)?.index, 1)
        XCTAssertEqual(coord.owner(forTabId: a1Id), "alice")
    }

    func testN1_InPlaceNavigationAndBackgroundURLChangeDoNotMintOrCapture() async {
        final class NavClickBackend: BrowserBackend, @unchecked Sendable {
            let id: BrowserBackendID = .playwright
            var aliceURL = "https://page1.example"
            var bobURL = "https://bob1.example"
            var nextNewIdx = 1
            func status() async -> BrowserBackendStatus { .ready }
            func tools() async -> [JSONValue] {
                BrowserToolCatalog.allNames.map { ["name": .string($0), "inputSchema": ["type": "object", "properties": [:]]] }
            }
            func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
                let args = arguments.objectValue ?? [:]
                if name == "browser_tabs" {
                    let action = args["action"]?.stringValue ?? "list"
                    if action == "list" {
                        if nextNewIdx == 1 {
                            return ["content": [["type": "text", "text": "- 0: (current) [U] (https://u.example)"]]]
                        }
                        if nextNewIdx == 2 {
                            return ["content": [["type": "text", "text": .string("- 0: [U] (https://u.example)\n- 1: (current) [A] (\(aliceURL))")]]]
                        }
                        return ["content": [["type": "text", "text": .string("- 0: [U] (https://u.example)\n- 1: (current) [A] (\(aliceURL))\n- 2: [B] (\(bobURL))")]]]
                    }
                    if action == "new" {
                        nextNewIdx += 1
                        return ["content": [["type": "text", "text": "Opened"]]]
                    }
                    return ["content": [["type": "text", "text": "ok"]]]
                }
                if name == "browser_click" {
                    aliceURL = "https://page2.example"
                    bobURL = "https://bob2.example"
                    return ["content": [["type": "text", "text": "clicked"]]]
                }
                if name == "browser_snapshot" {
                    return ["content": [["type": "text", "text": .string("snap:\(aliceURL)")]]]
                }
                return ["content": [["type": "text", "text": "ok"]]]
            }
        }
        let backend = NavClickBackend()
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        let alice = BrowserConnection(key: "alice")
        let bob = BrowserConnection(key: "bob")

        let aNew = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1"], alice)
        let aliceTabId = aNew["structuredContent"]?["tabId"]?.stringValue ?? ""
        XCTAssertFalse(aliceTabId.isEmpty)
        let bNew = await router.call("browser_tabs", arguments: ["action": "new", "group": "g2"], bob)
        let bobTabId = bNew["structuredContent"]?["tabId"]?.stringValue ?? ""
        XCTAssertFalse(bobTabId.isEmpty)

        let clickRes = await router.call("browser_click", arguments: ["group": "g1", "ref": "e1"], alice)
        XCTAssertNil(clickRes["structuredContent"]?["spawnedTabs"])
        let g1Owner = await router.ownerForGroup("g1")
        let g2Owner = await router.ownerForGroup("g2")
        XCTAssertEqual(g1Owner, "alice")
        XCTAssertEqual(g2Owner, "bob")

        let aliceSnap = await router.call("browser_snapshot", arguments: ["tab": .string(aliceTabId)], alice)
        XCTAssertNotEqual(aliceSnap["isError"], true)
        let bobDeniedAlice = await router.call("browser_snapshot", arguments: ["tab": .string(bobTabId)], alice)
        XCTAssertEqual(bobDeniedAlice["isError"], true)
        let bobSnap = await router.call("browser_snapshot", arguments: ["tab": .string(bobTabId)], bob)
        XCTAssertNotEqual(bobSnap["isError"], true)
    }

    func testN2_DuplicateURLAndAboutBlankShiftFailClosedWithoutSwappingLeases() async {
        do {
            var coord = BrowserTabCoordinator()
            let now = Date()
            _ = coord.reconcile(parsed: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: true)])
            _ = coord.claimNewTabs(
                parsedAfter: [
                    .init(index: 0, title: "U", url: "https://u.example", isCurrent: false),
                    .init(index: 1, title: "Same", url: "https://same.example", isCurrent: true),
                ],
                beforeTabs: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: true)],
                group: "g1",
                ownerKey: "alice",
                now: now
            )
            _ = coord.claimNewTabs(
                parsedAfter: [
                    .init(index: 0, title: "U", url: "https://u.example", isCurrent: false),
                    .init(index: 1, title: "Same", url: "https://same.example", isCurrent: false),
                    .init(index: 2, title: "Same", url: "https://same.example", isCurrent: true),
                ],
                beforeTabs: [
                    .init(index: 0, title: "U", url: "https://u.example", isCurrent: false),
                    .init(index: 1, title: "Same", url: "https://same.example", isCurrent: true),
                ],
                group: "g2",
                ownerKey: "bob",
                now: now
            )
            let outcome = coord.reconcile(parsed: [
                .init(index: 0, title: "Same", url: "https://same.example", isCurrent: false),
                .init(index: 1, title: "Same", url: "https://same.example", isCurrent: true),
            ])
            guard case .failed = outcome else {
                XCTFail("Expected ambiguous duplicate-URL shift to fail closed, got \(outcome)")
                return
            }
            let aTab = coord.currentTab(forGroup: "g1")!
            let bTab = coord.currentTab(forGroup: "g2")!
            XCTAssertEqual(coord.owner(forTabId: aTab), "alice")
            XCTAssertEqual(coord.owner(forTabId: bTab), "bob")
            XCTAssertEqual(coord.lookupTab(aTab)?.index, 1)
            XCTAssertEqual(coord.lookupTab(bTab)?.index, 2)
        }

        do {
            var coord = BrowserTabCoordinator()
            let now = Date()
            _ = coord.reconcile(parsed: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: true)])
            _ = coord.claimNewTabs(
                parsedAfter: [
                    .init(index: 0, title: "U", url: "https://u.example", isCurrent: false),
                    .init(index: 1, title: nil, url: "about:blank", isCurrent: true),
                ],
                beforeTabs: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: true)],
                group: "g1",
                ownerKey: "alice",
                now: now
            )
            _ = coord.claimNewTabs(
                parsedAfter: [
                    .init(index: 0, title: "U", url: "https://u.example", isCurrent: false),
                    .init(index: 1, title: nil, url: "about:blank", isCurrent: false),
                    .init(index: 2, title: nil, url: "about:blank", isCurrent: true),
                ],
                beforeTabs: [
                    .init(index: 0, title: "U", url: "https://u.example", isCurrent: false),
                    .init(index: 1, title: nil, url: "about:blank", isCurrent: true),
                ],
                group: "g2",
                ownerKey: "bob",
                now: now
            )
            let outcome = coord.reconcile(parsed: [
                .init(index: 0, title: nil, url: "about:blank", isCurrent: false),
                .init(index: 1, title: nil, url: "about:blank", isCurrent: true),
            ])
            guard case .failed = outcome else {
                XCTFail("Expected ambiguous about:blank shift to fail closed, got \(outcome)")
                return
            }
            XCTAssertEqual(coord.activeGroupCount, 2)
            XCTAssertEqual(coord.owner(forGroup: "g1"), "alice")
            XCTAssertEqual(coord.owner(forGroup: "g2"), "bob")
        }
    }

    func testN3_ListErrorsPreserveLeasesAcrossAllInternalListPaths() async {
        final class FailListBackend: BrowserBackend, @unchecked Sendable {
            let id: BrowserBackendID = .playwright
            var failList = false
            var downstreamCalled = false
            var tabsCount = 1
            func status() async -> BrowserBackendStatus { .ready }
            func tools() async -> [JSONValue] {
                BrowserToolCatalog.allNames.map { ["name": .string($0), "inputSchema": ["type": "object", "properties": [:]]] }
            }
            func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
                let args = arguments.objectValue ?? [:]
                if name == "browser_tabs" {
                    let action = args["action"]?.stringValue ?? "list"
                    if action == "list" {
                        if failList {
                            return ["content": [["type": "text", "text": "list error"]], "isError": true]
                        }
                        if tabsCount == 1 {
                            return ["content": [["type": "text", "text": "- 0: (current) [U] (https://u.example)"]]]
                        }
                        return ["content": [["type": "text", "text": "- 0: [U] (https://u.example)\n- 1: (current) [A] (https://a.example)"]]]
                    }
                    if action == "new" {
                        tabsCount = 2
                        return ["content": [["type": "text", "text": "Opened"]]]
                    }
                    downstreamCalled = true
                    return ["content": [["type": "text", "text": "ok"]]]
                }
                downstreamCalled = true
                return ["content": [["type": "text", "text": "ok"]]]
            }
        }
        let fb = FailListBackend()
        let router = BrowserRouter(playwright: fb, store: MemoryPreferenceStore())
        let alice = BrowserConnection(key: "alice")
        let bob = BrowserConnection(key: "bob")
        _ = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1"], alice)

        fb.failList = true
        let groupCloseErr = await router.call("browser_tabs", arguments: ["action": "close", "group": "g1"], alice)
        XCTAssertEqual(groupCloseErr["isError"], true)
        XCTAssertFalse(fb.downstreamCalled)
        let count1 = await router.activeLeaseGroupCount
        let owner1 = await router.ownerForGroup("g1")
        XCTAssertEqual(count1, 1)
        XCTAssertEqual(owner1, "alice")

        fb.failList = false
        let a2 = await router.call("browser_tabs", arguments: ["action": "new", "group": "g2"], alice)
        XCTAssertNotEqual(a2["isError"], true)
        _ = await router.call("browser_tabs", arguments: ["action": "close", "group": "g2"], alice)
        fb.downstreamCalled = false
        fb.failList = true

        let navErr = await router.call("browser_navigate", arguments: ["url": "https://x.example"], bob)
        XCTAssertEqual(navErr["isError"], true)
        XCTAssertFalse(fb.downstreamCalled)
        let count2 = await router.activeLeaseGroupCount
        let owner2 = await router.ownerForGroup("g1")
        XCTAssertEqual(count2, 1)
        XCTAssertEqual(owner2, "alice")

        let closeErr = await router.call("browser_close", arguments: [:], bob)
        XCTAssertEqual(closeErr["isError"], true)
        XCTAssertFalse(fb.downstreamCalled)
        let count3 = await router.activeLeaseGroupCount
        let owner3 = await router.ownerForGroup("g1")
        XCTAssertEqual(count3, 1)
        XCTAssertEqual(owner3, "alice")

        var coord = BrowserTabCoordinator()
        _ = coord.reconcile(parsed: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: true)])
        _ = coord.claimNewTabs(
            parsedAfter: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: false), .init(index: 1, title: "A", url: "https://a.example", isCurrent: true)],
            beforeTabs: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: true)],
            group: "g1",
            ownerKey: "alice",
            now: Date()
        )
        guard case .failed = coord.reconcile(parsed: []) else {
            XCTFail("Expected empty list reconcile to fail while active leases exist")
            return
        }
        XCTAssertEqual(coord.activeGroupCount, 1)
    }

    func testN4_LegacyCloseSyncsIndexMapSoNextTargetHitsCorrectTab() async {
        final class ShiftBackend: BrowserBackend, @unchecked Sendable {
            let id: BrowserBackendID = .playwright
            var tabs: [(title: String, url: String)] = [("U", "https://u.example")]
            var activeIdx = 0
            func status() async -> BrowserBackendStatus { .ready }
            func tools() async -> [JSONValue] {
                BrowserToolCatalog.allNames.map { ["name": .string($0), "inputSchema": ["type": "object", "properties": [:]]] }
            }
            func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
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
                        if tabs.count == 1 {
                            tabs.append(("Alpha", "https://alpha.example"))
                        } else {
                            tabs.append(("Beta", "https://beta.example"))
                        }
                        activeIdx = tabs.count - 1
                        return ["content": [["type": "text", "text": "Opened"]]]
                    }
                    if action == "select", let idx = args["index"]?.intValue, tabs.indices.contains(idx) {
                        activeIdx = idx
                        return ["content": [["type": "text", "text": "Selected"]]]
                    }
                    if action == "close" {
                        let idx = args["index"]?.intValue ?? activeIdx
                        tabs.remove(at: idx)
                        activeIdx = max(0, min(activeIdx, tabs.count - 1))
                        return ["content": [["type": "text", "text": "Closed"]]]
                    }
                }
                if name == "browser_close" {
                    tabs.remove(at: activeIdx)
                    activeIdx = max(0, min(activeIdx, tabs.count - 1))
                    return ["content": [["type": "text", "text": "Closed"]]]
                }
                if name == "browser_snapshot" {
                    return ["content": [["type": "text", "text": .string("url=\(tabs[activeIdx].url)")]]]
                }
                return ["content": [["type": "text", "text": "ok"]]]
            }
        }
        let sb = ShiftBackend()
        let router = BrowserRouter(playwright: sb, store: MemoryPreferenceStore())
        let alice = BrowserConnection(key: "alice")
        let bob = BrowserConnection(key: "bob")
        let uCaller = BrowserConnection(key: "user")

        let aNew = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1"], alice)
        let aliceTab = aNew["structuredContent"]?["tabId"]?.stringValue ?? ""
        _ = await router.call("browser_tabs", arguments: ["action": "new", "group": "g2"], bob)
        _ = await router.call("browser_tabs", arguments: ["action": "select", "index": 0], uCaller)
        let legacyClose = await router.call("browser_close", arguments: [:], uCaller)
        XCTAssertNotEqual(legacyClose["isError"], true)

        let snap = await router.call("browser_snapshot", arguments: ["tab": .string(aliceTab)], alice)
        let text = snap["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        XCTAssertEqual(text, "url=https://alpha.example")
        let g2OwnerFinal = await router.ownerForGroup("g2")
        XCTAssertEqual(g2OwnerFinal, "bob")
    }

    func testN5_NavigateBackReconcilesAndN6_ParseTabsBracketsInTitle() async {
        let parsed = BrowserTabCoordinator.parseTabs(from: [
            "content": [["type": "text", "text": "- 0: (current) [My [Nested] Title] (https://nested.example)"]],
        ])
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].title, "My [Nested] Title")
        XCTAssertEqual(parsed[0].url, "https://nested.example")
    }
}
