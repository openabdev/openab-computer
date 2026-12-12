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
        let g1Gone = await router.call("browser_snapshot", arguments: ["tab": .string(g1Tab)], connB)
        XCTAssertEqual(g1Gone["isError"], true)
    }
}
