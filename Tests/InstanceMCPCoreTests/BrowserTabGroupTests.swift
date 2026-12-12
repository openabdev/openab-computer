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

    func testExclusiveDriverLeaseRejectsSecondClientWithBusyAndHandsOffAfterDisconnectOrExpiry() async {
        let clock = TestClock()
        let backend = StatefulFakeBackend(yieldNanos: 0)
        let router = BrowserRouter(
            playwright: backend,
            store: MemoryPreferenceStore(),
            clock: { clock.date() },
            leaseTTL: 60
        )
        let connA = BrowserConnection(key: "alice")
        let connB = BrowserConnection(key: "bob")

        let toolsBefore = await router.tools(connB)
        XCTAssertEqual(toolsBefore.count, 32)

        let created = await router.call("browser_tabs", arguments: ["action": "new", "group": "work"], connA)
        let tabA = created["structuredContent"]?["tabId"]?.stringValue ?? ""
        XCTAssertFalse(tabA.isEmpty)
        let holder1 = await router.driverLeaseHolder
        XCTAssertEqual(holder1, "alice")
        let expectedRedactedAlice = BrowserRouter.redactedHolderLabel("alice")
        let toolsDuringLease = await router.tools(connB)
        XCTAssertEqual(toolsDuringLease.count, 32)

        // Second client (bob) gets fail-fast BROWSER_BUSY on any browser tool call while alice holds the exclusive driver lease.
        let busyCalls: [JSONValue] = [
            await router.call("browser_snapshot", arguments: [:], connB),
            await router.call("browser_navigate", arguments: ["tab": .string(tabA), "url": "https://evil.example"], connB),
            await router.call("browser_tabs", arguments: ["action": "list"], connB),
            await router.call("browser_tabs", arguments: ["action": "new", "group": "bwork"], connB),
            await router.call("browser_tabs", arguments: ["action": "close", "group": "work"], connB),
            await router.call("browser_close", arguments: ["tab": .string(tabA)], connB),
        ]
        for err in busyCalls {
            XCTAssertEqual(err["isError"], true, "\(err)")
            XCTAssertEqual(err["structuredContent"]?["code"]?.stringValue, "BROWSER_BUSY", "\(err)")
            XCTAssertEqual(err["structuredContent"]?["holder"]?.stringValue, expectedRedactedAlice, "\(err)")
            XCTAssertEqual(err["structuredContent"]?["backend"]?.stringValue, "playwright", "\(err)")
            let expSecs = err["structuredContent"]?["expiresInSeconds"]?.intValue ?? 0
            XCTAssertGreaterThan(expSecs, 0, "\(err)")
            XCTAssertFalse(text(err).contains("alice"), "raw holder key leaked: \(err)")
            XCTAssertTrue(text(err).contains(expectedRedactedAlice), "\(err)")
            XCTAssertTrue(text(err).contains("expires in"), "\(err)")
        }

        // Disconnect / releaseOwner immediately frees the exclusive driver lease so bob can take over.
        await router.releaseOwner("alice")
        let holderAfterRelease = await router.driverLeaseHolder
        XCTAssertNil(holderAfterRelease)
        let bobOk = await router.call("browser_navigate", arguments: ["tab": .string(tabA), "url": "https://b-ok.example"], connB)
        XCTAssertNotEqual(bobOk["isError"], true, "\(bobOk)")
        let holderBob = await router.driverLeaseHolder
        XCTAssertEqual(holderBob, "bob")

        // F6: A rejected BROWSER_BUSY call at +40s must NOT renew bob's 60s lease; +21s later (61s total) it expires.
        clock.advance(40)
        let busyAt40 = await router.call("browser_snapshot", arguments: ["tab": .string(tabA)], connA)
        XCTAssertEqual(busyAt40["structuredContent"]?["code"]?.stringValue, "BROWSER_BUSY")
        clock.advance(21)
        let aliceTakeover = await router.call("browser_snapshot", arguments: ["tab": .string(tabA)], connA)
        XCTAssertNotEqual(aliceTakeover["isError"], true, "\(aliceTakeover)")
        let holderAliceAgain = await router.driverLeaseHolder
        XCTAssertEqual(holderAliceAgain, "alice")
    }

    func testOpenerPopupInheritsGroupAndSingleDriverTwoGroupsDoNotCross() async {
        let backend = StatefulFakeBackend(yieldNanos: 0)
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        let connA = BrowserConnection(key: "alice")

        // Pre-existing tab (index 0) stays ungrouped.
        let listBefore = await router.call("browser_tabs", arguments: ["action": "list"], connA)
        let tabsBefore = listBefore["structuredContent"]?["tabs"]?.arrayValue ?? []
        XCTAssertEqual(tabsBefore.first?["group"], .null)

        // Alice creates two groups: g1 and g2.
        let g1New = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1", "url": "https://g1.example"], connA)
        let g1Tab = g1New["structuredContent"]?["tabId"]?.stringValue ?? ""
        _ = await router.call("browser_tabs", arguments: ["action": "new", "group": "g2", "url": "https://g2.example"], connA)

        // Clicking open-popup inside g1 spawns a new tab that automatically inherits g1.
        let clickPopup = await router.call("browser_click", arguments: ["group": "g1", "element": "open-popup"], connA)
        XCTAssertNotEqual(clickPopup["isError"], true)
        let popupId = clickPopup["structuredContent"]?["spawnedTabs"]?.arrayValue?.first?.stringValue ?? ""
        XCTAssertFalse(popupId.isEmpty, "expected spawned popup tabId: \(clickPopup)")

        // Same driver (Alice) interleaving group-only calls between g1 and g2 sees each group's own cursor.
        let snapG2 = await router.call("browser_snapshot", arguments: ["group": "g2"], connA)
        XCTAssertTrue(text(snapG2).contains("url=https://g2.example"), "\(snapG2)")
        let snapG1 = await router.call("browser_snapshot", arguments: ["group": "g1"], connA)
        XCTAssertTrue(text(snapG1).contains("url=https://popup.example/"), "\(snapG1)")

        // Atomic group close closes all tabs in g1 cleanly; pre-existing tab 0 remains ungrouped.
        let closedG1 = await router.call("browser_tabs", arguments: ["action": "close", "group": "g1"], connA)
        XCTAssertNotEqual(closedG1["isError"], true)
        XCTAssertEqual(closedG1["structuredContent"]?["closedCount"], .number(2))

        // g1 no longer exists; g1Tab is gone; only g2 remains.
        let activeGroupsAfterClose = await router.activeLeaseGroupCount
        XCTAssertEqual(activeGroupsAfterClose, 1)
        let g1Owner = await router.ownerForGroup("g1")
        XCTAssertNil(g1Owner)
        let g1Gone = await router.call("browser_snapshot", arguments: ["tab": .string(g1Tab)], connA)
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
            for _ in 0..<24 {
                group.addTask {
                    let res = await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "alice"))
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

        // F6: Alice creates manual group "grp-1"; Alice's auto-group skips "grp-1" and gets "grp-2".
        let aManual = await router.call("browser_tabs", arguments: ["action": "new", "group": "grp-1", "url": "https://a1.example"], alice)
        let aTab1 = aManual["structuredContent"]?["tabId"]?.stringValue ?? ""
        let aAuto = await router.call("browser_tabs", arguments: ["action": "new", "url": "https://a2-auto.example"], alice)
        XCTAssertNotEqual(aAuto["isError"], true, "\(aAuto)")
        XCTAssertEqual(aAuto["structuredContent"]?["group"]?.stringValue, "grp-2")
        let aAutoTab = aAuto["structuredContent"]?["tabId"]?.stringValue ?? ""

        // F4: browser_network_request { "index": 1 } is NOT treated as tab index 1.
        let netRes = await router.call("browser_network_request", arguments: ["index": .number(1)], alice)
        XCTAssertNotEqual(netRes["isError"], true, "F4 failed: \(netRes)")

        // F3: Alice opens a 2nd tab in grp-1, closes it -> activeBackendIndex becomes nil;
        // Bob's parameterless navigate must still be refused with BROWSER_BUSY while Alice holds the exclusive driver lease!
        let aSecond = await router.call("browser_tabs", arguments: ["action": "new", "group": "grp-1", "url": "https://a2.example"], alice)
        let aTab2 = aSecond["structuredContent"]?["tabId"]?.stringValue ?? ""
        _ = await router.call("browser_tabs", arguments: ["action": "close", "tab": .string(aTab2)], alice)
        _ = await router.call("browser_tabs", arguments: ["action": "select", "tab": .string(aTab1)], alice)
        _ = await router.call("browser_tabs", arguments: ["action": "close", "tab": .string(aAutoTab)], alice)
        let bobHijackNav = await router.call("browser_navigate", arguments: ["url": "https://hijack.example"], bob)
        XCTAssertEqual(bobHijackNav["isError"], true, "F3 failed: \(bobHijackNav)")
        XCTAssertEqual(bobHijackNav["structuredContent"]?["code"]?.stringValue, "BROWSER_BUSY")

        // F9: Sliding driver TTL renewal keeps Alice's lease alive at 40s + 40s, then expires after 61s idle so Bob can take over.
        clock.advance(40)
        let renewed = await router.call("browser_snapshot", arguments: ["group": "grp-1"], alice)
        XCTAssertNotEqual(renewed["isError"], true)
        clock.advance(40)
        let stillAlive = await router.call("browser_snapshot", arguments: ["group": "grp-1"], alice)
        XCTAssertNotEqual(stillAlive["isError"], true)
        clock.advance(61)
        let expiredTakeover = await router.call("browser_snapshot", arguments: ["tab": .string(aTab1)], bob)
        XCTAssertNotEqual(expiredTakeover["isError"], true)
        let newHolder = await router.driverLeaseHolder
        XCTAssertEqual(newHolder, "bob")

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
        _ = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1"], alice)
        // Switch active tab away from g1 (index 1 -> index 0) so g1's next call must invoke select.
        _ = await router.call("browser_tabs", arguments: ["action": "select", "index": 0], alice)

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
        coord.reconcile(parsed: [
            .init(index: 0, title: "U", url: "https://u.example", isCurrent: true),
        ])
        let before: [BrowserTabCoordinator.ParsedTab] = [
            .init(index: 0, title: "U", url: "https://u.example", isCurrent: false),
            .init(index: 1, title: "A1", url: "https://a1.example", isCurrent: true),
        ]
        // Claim A1 into group "g1".
        coord.claimNewTabs(
            parsedAfter: before,
            beforeTabs: [.init(index: 0, title: "U", url: "https://u.example", isCurrent: true)],
            group: "g1"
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
            group: "g1"
        ).spawned
        XCTAssertEqual(claimed.count, 1)
        XCTAssertEqual(claimed[0].index, 1)
        XCTAssertEqual(coord.lookupTab(claimed[0].tabId)?.group, "g1")
        XCTAssertEqual(coord.lookupTab(a1Id)?.group, "g1")
        XCTAssertEqual(coord.lookupTab(a1Id)?.index, 2)

        // External close of unowned tab 0 shifts popup -> 0, A1 -> 1; both keep g1 group membership.
        coord.reconcile(parsed: [
            .init(index: 0, title: "Popup", url: "https://popup-mid.example", isCurrent: true),
            .init(index: 1, title: "A1", url: "https://a1.example", isCurrent: false),
        ])
        XCTAssertEqual(coord.lookupTab(claimed[0].tabId)?.index, 0)
        XCTAssertEqual(coord.lookupTab(a1Id)?.index, 1)
        XCTAssertEqual(coord.lookupTab(a1Id)?.group, "g1")
    }

    func testN1_InPlaceNavigationAndBackgroundURLChangeDoNotMintOrCapture() async {
        final class NavClickBackend: BrowserBackend, @unchecked Sendable {
            let id: BrowserBackendID = .playwright
            var aliceURL = "https://page1.example"
            var secondURL = "https://sec1.example"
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
                        return ["content": [["type": "text", "text": .string("- 0: [U] (https://u.example)\n- 1: (current) [A] (\(aliceURL))\n- 2: [B] (\(secondURL))")]]]
                    }
                    if action == "new" {
                        nextNewIdx += 1
                        return ["content": [["type": "text", "text": "Opened"]]]
                    }
                    return ["content": [["type": "text", "text": "ok"]]]
                }
                if name == "browser_click" {
                    aliceURL = "https://page2.example"
                    secondURL = "https://sec2.example"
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

        let aNew = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1"], alice)
        let aliceTabId = aNew["structuredContent"]?["tabId"]?.stringValue ?? ""
        XCTAssertFalse(aliceTabId.isEmpty)
        let g2New = await router.call("browser_tabs", arguments: ["action": "new", "group": "g2"], alice)
        let g2TabId = g2New["structuredContent"]?["tabId"]?.stringValue ?? ""
        XCTAssertFalse(g2TabId.isEmpty)

        let clickRes = await router.call("browser_click", arguments: ["group": "g1", "ref": "e1"], alice)
        XCTAssertNil(clickRes["structuredContent"]?["spawnedTabs"])
        let aliceSnap = await router.call("browser_snapshot", arguments: ["tab": .string(aliceTabId)], alice)
        XCTAssertNotEqual(aliceSnap["isError"], true)
        let g2Snap = await router.call("browser_snapshot", arguments: ["tab": .string(g2TabId)], alice)
        XCTAssertNotEqual(g2Snap["isError"], true)
        let groupCount = await router.activeLeaseGroupCount
        XCTAssertEqual(groupCount, 2)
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
                        if tabsCount == 2 {
                            return ["content": [["type": "text", "text": "- 0: [U] (https://u.example)\n- 1: (current) [A] (https://a.example)"]]]
                        }
                        return ["content": [["type": "text", "text": "- 0: [U] (https://u.example)\n- 1: [A] (https://a.example)\n- 2: (current) [B] (https://b.example)"]]]
                    }
                    if action == "new" {
                        tabsCount += 1
                        return ["content": [["type": "text", "text": "Opened"]]]
                    }
                    if action == "close" {
                        tabsCount = max(1, tabsCount - 1)
                        downstreamCalled = true
                        return ["content": [["type": "text", "text": "Closed"]]]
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

        let navErr = await router.call("browser_navigate", arguments: ["url": "https://x.example"], alice)
        XCTAssertEqual(navErr["isError"], true)
        XCTAssertFalse(fb.downstreamCalled)
        let count2 = await router.activeLeaseGroupCount
        let owner2 = await router.ownerForGroup("g1")
        XCTAssertEqual(count2, 1)
        XCTAssertEqual(owner2, "alice")

        let closeErr = await router.call("browser_close", arguments: [:], alice)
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
            group: "g1"
        )
        guard case .failed = coord.reconcile(parsed: []) else {
            XCTFail("Expected empty list reconcile to fail while active groups exist")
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

        let aNew = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1"], alice)
        let aliceTab = aNew["structuredContent"]?["tabId"]?.stringValue ?? ""
        _ = await router.call("browser_tabs", arguments: ["action": "new", "group": "g2"], alice)
        _ = await router.call("browser_tabs", arguments: ["action": "select", "index": 0], alice)
        let legacyClose = await router.call("browser_close", arguments: [:], alice)
        XCTAssertNotEqual(legacyClose["isError"], true)

        let snap = await router.call("browser_snapshot", arguments: ["tab": .string(aliceTab)], alice)
        let text = snap["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        XCTAssertEqual(text, "url=https://alpha.example")
        let g2OwnerFinal = await router.ownerForGroup("g2")
        XCTAssertEqual(g2OwnerFinal, "alice")
    }

    func testN5_NavigateBackReconcilesAndN6_ParseTabsBracketsInTitle() async {
        // N6: nested brackets in title parse cleanly.
        let parsed = BrowserTabCoordinator.parseTabs(from: [
            "content": [["type": "text", "text": "- 0: (current) [My [Nested] Title] (https://nested.example)"]],
        ])
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0].title, "My [Nested] Title")
        XCTAssertEqual(parsed[0].url, "https://nested.example")

        // N5: end-to-end navigate -> url2 -> navigate_back -> external tab shift -> snapshot hits url1 with tabId & group intact.
        final class NavBackBackend: BrowserBackend, @unchecked Sendable {
            let id: BrowserBackendID = .playwright
            var tabs: [(title: String, url: String)] = [("U", "https://u.example")]
            var history: [String] = []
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
                        let url = args["url"]?.stringValue ?? "about:blank"
                        tabs.append(("G1", url))
                        activeIdx = tabs.count - 1
                        history = [url]
                        return ["content": [["type": "text", "text": "Opened"]]]
                    }
                    if action == "select", let idx = args["index"]?.intValue, tabs.indices.contains(idx) {
                        activeIdx = idx
                        return ["content": [["type": "text", "text": "Selected"]]]
                    }
                }
                if name == "browser_navigate", let url = args["url"]?.stringValue {
                    tabs[activeIdx].url = url
                    history.append(url)
                    return ["content": [["type": "text", "text": .string("Navigated \(url)")]]]
                }
                if name == "browser_navigate_back" {
                    if history.count >= 2 { history.removeLast() }
                    tabs[activeIdx].url = history.last ?? tabs[activeIdx].url
                    return ["content": [["type": "text", "text": .string("Back \(tabs[activeIdx].url)")]]]
                }
                if name == "browser_snapshot" {
                    return ["content": [["type": "text", "text": .string("url=\(tabs[activeIdx].url)")]]]
                }
                return ["content": [["type": "text", "text": "ok"]]]
            }
        }
        let nb = NavBackBackend()
        let router = BrowserRouter(playwright: nb, store: MemoryPreferenceStore())
        let alice = BrowserConnection(key: "alice")

        let created = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1", "url": "https://url1.example"], alice)
        let tabId = created["structuredContent"]?["tabId"]?.stringValue ?? ""
        XCTAssertFalse(tabId.isEmpty)
        _ = await router.call("browser_navigate", arguments: ["group": "g1", "url": "https://url2.example"], alice)
        let back = await router.call("browser_navigate_back", arguments: ["group": "g1"], alice)
        XCTAssertNotEqual(back["isError"], true)
        // External removal of tab 0 shifts g1 tab from index 1 -> 0.
        nb.tabs.remove(at: 0)
        nb.activeIdx = 0
        let listAfter = await router.call("browser_tabs", arguments: ["action": "list"], alice)
        XCTAssertEqual(listAfter["structuredContent"]?["tabs"]?.arrayValue?.first?["tabId"]?.stringValue, tabId)
        XCTAssertEqual(listAfter["structuredContent"]?["tabs"]?.arrayValue?.first?["group"]?.stringValue, "g1")
        let snap = await router.call("browser_snapshot", arguments: ["group": "g1"], alice)
        XCTAssertEqual(text(snap), "url=https://url1.example")
    }

    func testSecurityDeleteForgeryAndPreGateFailFastAndSelfClosingPopupAndConcurrentRace() async {
        // (1a)(1b) DELETE /mcp with unowned Mcp-Session-Id must not release attach/http lease, and BUSY hides raw UUID/key.
        do {
            let backend = StatefulFakeBackend(yieldNanos: 0)
            let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
            let srv = MCPServer(name: "test", version: "1", tools: [], browser: router)
            let ep = MCPHTTPEndpoint(server: srv, auth: AuthPolicy(allowedLogins: ["a@b"]))

            let attachConn = BrowserConnection(key: "attach:sess-1")
            _ = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1"], attachConn)

            // Forged DELETE using "attach:sess-1" (not in HTTP sessions) must NOT release attach lease.
            let forgedDel = HTTPRequest(method: "DELETE", path: "/mcp", headers: ["mcp-session-id": "attach:sess-1", "tailscale-user-login": "a@b"], body: Data())
            let delResp = await ep.handle(forgedDel, remoteIsLoopback: true)
            XCTAssertEqual(delResp.status, 204)
            let holderStillAttach = await router.driverLeaseHolder
            XCTAssertEqual(holderStillAttach, "attach:sess-1")

            // Real HTTP session holding lease: BUSY must not leak raw Mcp-Session-Id UUID.
            await router.releaseOwner("attach:sess-1")
            let secretUUID = "11111111-2222-3333-4444-555555555555"
            let busyFromUUID = await router.call("browser_tabs", arguments: ["action": "new", "group": "g2"], BrowserConnection(key: secretUUID))
            XCTAssertNotEqual(busyFromUUID["isError"], true)
            let denied = await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "attacker"))
            XCTAssertEqual(denied["isError"], true)
            XCTAssertEqual(denied["structuredContent"]?["code"]?.stringValue, "BROWSER_BUSY")
            let holderLabel = denied["structuredContent"]?["holder"]?.stringValue ?? ""
            XCTAssertFalse(holderLabel.isEmpty)
            XCTAssertFalse(holderLabel.contains(secretUUID))
            XCTAssertFalse(text(denied).contains(secretUUID))
        }

        // (2) Pre-gate fail-fast: B gets BROWSER_BUSY BEFORE A's 500ms in-flight backend call finishes.
        do {
            actor SlowSignal {
                var aCompleted = false
                var bReturnedBeforeA = false
                func markACompleted() { aCompleted = true }
                func markBReturned() { if !aCompleted { bReturnedBeforeA = true } }
            }
            final class SlowBackend: BrowserBackend, @unchecked Sendable {
                let id: BrowserBackendID = .playwright
                let enteredA = AsyncStream<Void>.makeStream()
                func status() async -> BrowserBackendStatus { .ready }
                func tools() async -> [JSONValue] {
                    [["name": "browser_snapshot", "inputSchema": ["type": "object", "properties": [:]]]]
                }
                func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
                    enteredA.continuation.yield()
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    return ["content": [["type": "text", "text": "ok"]]]
                }
            }
            let sb = SlowBackend()
            let router = BrowserRouter(playwright: sb, store: MemoryPreferenceStore())
            let sig = SlowSignal()
            let aTask = Task {
                let res = await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "alice"))
                await sig.markACompleted()
                return res
            }
            var it = sb.enteredA.stream.makeAsyncIterator()
            _ = await it.next()
            let bRes = await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "bob"))
            await sig.markBReturned()
            XCTAssertEqual(bRes["isError"], true)
            XCTAssertEqual(bRes["structuredContent"]?["code"]?.stringValue, "BROWSER_BUSY")
            // F1: releaseOwner must clear driverLeaseHolder immediately without waiting for alice's 500ms call.
            await router.releaseOwner("alice")
            let holderClearedWhileInFlight = await router.driverLeaseHolder
            XCTAssertNil(holderClearedWhileInFlight)
            _ = await aTask.value
            let fast = await sig.bReturnedBeforeA
            XCTAssertTrue(fast, "bob should receive BROWSER_BUSY before alice's 500ms call finishes")
        }

        // (F3) Delayed tools() after releaseOwner and cancelled in-flight call must NOT resurrect lease or call backend.
        do {
            actor CallTracker {
                var backendCalled = false
                func markCalled() { backendCalled = true }
            }
            final class DelayedToolsBackend: BrowserBackend, @unchecked Sendable {
                let id: BrowserBackendID = .playwright
                let tracker = CallTracker()
                let enteredTools = AsyncStream<Void>.makeStream()
                let releaseTools = AsyncStream<Void>.makeStream()
                func status() async -> BrowserBackendStatus { .ready }
                func tools() async -> [JSONValue] {
                    enteredTools.continuation.yield()
                    var it = releaseTools.stream.makeAsyncIterator()
                    _ = await it.next()
                    return [["name": "browser_snapshot", "inputSchema": ["type": "object", "properties": [:]]]]
                }
                func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
                    await tracker.markCalled()
                    return ["content": [["type": "text", "text": "ok"]]]
                }
            }

            // (F3a) Delayed tools() across releaseOwner: holder stays nil, backend.call is never invoked.
            do {
                let db = DelayedToolsBackend()
                let router = BrowserRouter(playwright: db, store: MemoryPreferenceStore())
                let alice = BrowserConnection(key: "alice")
                let task = Task { await router.call("browser_snapshot", arguments: [:], alice) }
                var it = db.enteredTools.stream.makeAsyncIterator()
                _ = await it.next()
                await router.releaseOwner("alice")
                db.releaseTools.continuation.yield()
                let res = await task.value
                XCTAssertEqual(res["isError"], true)
                let holder = await router.driverLeaseHolder
                let called = await db.tracker.backendCalled
                XCTAssertNil(holder)
                XCTAssertFalse(called)
            }

            // (F3b) Cancelled in-flight call: holder stays nil, backend.call is never invoked.
            do {
                let db = DelayedToolsBackend()
                let router = BrowserRouter(playwright: db, store: MemoryPreferenceStore())
                let alice = BrowserConnection(key: "alice")
                let task = Task { await router.call("browser_snapshot", arguments: [:], alice) }
                var it = db.enteredTools.stream.makeAsyncIterator()
                _ = await it.next()
                task.cancel()
                db.releaseTools.continuation.yield()
                let res = await task.value
                XCTAssertEqual(res["isError"], true)
                let holder = await router.driverLeaseHolder
                let called = await db.tracker.backendCalled
                XCTAssertNil(holder)
                XCTAssertFalse(called)
            }
        }

        // (3) Self-closing popup (window.close during tabSpawningTool) prunes dead tabId and empty group.
        do {
            final class SelfCloseBackend: BrowserBackend, @unchecked Sendable {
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
                            tabs.append(("T\(tabs.count)", args["url"]?.stringValue ?? "https://t1.example"))
                            activeIdx = tabs.count - 1
                            return ["content": [["type": "text", "text": "Opened"]]]
                        }
                        if action == "select", let idx = args["index"]?.intValue, tabs.indices.contains(idx) {
                            activeIdx = idx
                            return ["content": [["type": "text", "text": "Selected"]]]
                        }
                    }
                    if name == "browser_click" {
                        let el = args["element"]?.stringValue ?? ""
                        if el == "open-popup" {
                            tabs.append(("Popup", "https://popup.example"))
                            activeIdx = tabs.count - 1
                        } else if el == "close-self" {
                            tabs.remove(at: activeIdx)
                            activeIdx = max(0, min(activeIdx, tabs.count - 1))
                        }
                        return ["content": [["type": "text", "text": "clicked"]]]
                    }
                    if name == "browser_snapshot" {
                        return ["content": [["type": "text", "text": .string("url=\(tabs[activeIdx].url)")]]]
                    }
                    return ["content": [["type": "text", "text": "ok"]]]
                }
            }
            let scb = SelfCloseBackend()
            let router = BrowserRouter(playwright: scb, store: MemoryPreferenceStore())
            let alice = BrowserConnection(key: "alice")
            _ = await router.call("browser_tabs", arguments: ["action": "new", "group": "g1", "url": "https://t1.example"], alice)
            _ = await router.call("browser_click", arguments: ["group": "g1", "element": "open-popup"], alice)
            _ = await router.call("browser_click", arguments: ["group": "g1", "element": "close-self"], alice)
            let snapT1 = await router.call("browser_snapshot", arguments: ["group": "g1"], alice)
            XCTAssertNotEqual(snapT1["isError"], true, "\(snapT1)")
            XCTAssertEqual(text(snapT1), "url=https://t1.example")
            _ = await router.call("browser_click", arguments: ["group": "g1", "element": "close-self"], alice)
            let countAfterAllClosed = await router.activeLeaseGroupCount
            XCTAssertEqual(countAfterAllClosed, 0)
        }

        // (6) Concurrent first-call lease race: 2 callers race on unleased router -> 1 wins, 1 gets BROWSER_BUSY.
        do {
            let backend = StatefulFakeBackend(yieldNanos: 20_000_000)
            let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
            let results: [(String, JSONValue)] = await withTaskGroup(of: (String, JSONValue).self) { group in
                group.addTask { ("alice", await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "alice"))) }
                group.addTask { ("bob", await router.call("browser_snapshot", arguments: [:], BrowserConnection(key: "bob"))) }
                var out: [(String, JSONValue)] = []
                for await r in group { out.append(r) }
                return out
            }
            let okCount = results.filter { $0.1["isError"] != true }.count
            let busyCount = results.filter { $0.1["structuredContent"]?["code"]?.stringValue == "BROWSER_BUSY" }.count
            XCTAssertEqual(okCount, 1, "\(results)")
            XCTAssertEqual(busyCount, 1, "\(results)")
        }
    }
}
