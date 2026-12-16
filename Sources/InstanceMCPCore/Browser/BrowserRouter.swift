import CryptoKit
import Foundation

/// Per-request connection context: a key that identifies the connection (MCP session id, or a
/// fixed key on the attach paths) and the optional `OAB-Browser-Backend` header override.
public struct BrowserConnection: Sendable, Equatable {
    public var key: String
    public var override: BrowserPreference?
    /// Admission stamp taken by the transport (`AdmissionFence.stamp()`) at the moment the request
    /// was admitted (HTTP: before the session lookup; attach: on frame receipt). Production
    /// transports must always supply it (`withBrowserConnection` has no default). nil is a
    /// test-only seam: debug builds stamp at `call` entry, release builds refuse the call.
    public var admission: UInt64?
    public init(key: String, override: BrowserPreference? = nil, admission: UInt64? = nil) {
        self.key = key; self.override = override; self.admission = admission
    }
}

/// Fences calls admitted before their owner was released (disconnect, DELETE /mcp). A release
/// records a monotonically increasing sequence number per owner; a call is stale when its owner
/// was released after the call was admitted. Entries are pruned by age and capped; pruning raises
/// a floor so that anything admitted before an evicted release is conservatively treated as stale.
public final class AdmissionFence: @unchecked Sendable {
    static let maxEntries = 1024
    private let lock = NSLock()
    private var seq: UInt64 = 0
    private var floor: UInt64 = 0
    private var released: [String: (seq: UInt64, at: Date)] = [:]

    public init() {}

    public func stamp() -> UInt64 { lock.withLock { seq } }

    func release(_ key: String, at now: Date, ttl: TimeInterval, cap: Int = AdmissionFence.maxEntries) {
        lock.withLock {
            seq &+= 1
            released[key] = (seq, now)
            pruneLocked(now: now, ttl: ttl, cap: cap)
        }
    }

    func isStale(_ key: String, stamp: UInt64) -> Bool {
        lock.withLock {
            if let r = released[key] { return r.seq > stamp }
            return floor > stamp
        }
    }

    func prune(now: Date, ttl: TimeInterval, cap: Int = AdmissionFence.maxEntries) {
        lock.withLock { pruneLocked(now: now, ttl: ttl, cap: cap) }
    }

    var count: Int { lock.withLock { released.count } }

    private func pruneLocked(now: Date, ttl: TimeInterval, cap: Int) {
        for (k, v) in released where now.timeIntervalSince(v.at) >= ttl {
            floor = max(floor, v.seq); released[k] = nil
        }
        if released.count > cap {
            for (k, v) in released.sorted(by: { $0.value.seq < $1.value.seq }).prefix(released.count - cap) {
                floor = max(floor, v.seq); released[k] = nil
            }
        }
    }
}

/// Serves the `browser_*` tools from one active backend per connection (requirements R2).
/// Phase 1 fills only the Playwright slot; the Apple Events slot is left open.
public actor BrowserRouter {
    public static let guardWindow: TimeInterval = 30 * 60
    static let maxTracked = 1024
    public static let notSetUp = "Browser tools are not set up. Open OpenAB Computer, then Browser tools."

    private let appleEvents: (any BrowserBackend)?
    private let playwright: (any BrowserBackend)?
    private let store: any BrowserPreferenceStore
    private let clock: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var last: [String: (id: BrowserBackendID, at: Date)] = [:]
    private var gateLocked = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    private var tabCoordinator: BrowserTabCoordinator
    public nonisolated let fence = AdmissionFence()
    /// The call currently inside the gate (calls are serialised), used to fence write-backs.
    private var activeCall: (key: String, stamp: UInt64)?

    public init(appleEvents: (any BrowserBackend)? = nil, playwright: (any BrowserBackend)? = nil,
                store: any BrowserPreferenceStore, clock: @escaping @Sendable () -> Date = { Date() },
                leaseTTL: TimeInterval = 15 * 60,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.appleEvents = appleEvents; self.playwright = playwright
        self.store = store; self.clock = clock
        self.tabCoordinator = BrowserTabCoordinator(leaseTTL: leaseTTL)
        self.log = log
    }

    private func withCallGate<T: Sendable>(_ body: () async throws -> T) async rethrows -> T {
        if gateLocked {
            await withCheckedContinuation { cont in
                gateWaiters.append(cont)
            }
        } else {
            gateLocked = true
        }
        defer {
            if gateWaiters.isEmpty {
                gateLocked = false
            } else {
                let next = gateWaiters.removeFirst()
                next.resume()
            }
        }
        return try await body()
    }

    var activeLeaseGroupCount: Int { tabCoordinator.activeGroupCount }
    var driverLeaseHolder: String? { tabCoordinator.activeDriverHolder }
    func ownerForGroup(_ group: String) -> String? {
        tabCoordinator.hasGroup(group) ? tabCoordinator.activeDriverHolder : nil
    }

    public func releaseOwner(_ ownerKey: String) async {
        // Run directly on the actor without waiting on `callGate` so a hung backend call
        // never blocks disconnect/release (F1).
        fence.release(ownerKey, at: clock(), ttl: Self.guardWindow)
        tabCoordinator.releaseOwner(ownerKey)
    }

    enum Selection {
        case active(any BrowserBackend)
        /// Auto mode, inside the guard window: the last backend is gone and the other one is
        /// ready but is not used by itself.
        case guarded(other: BrowserBackendID)
        case none
    }

    private func backend(_ id: BrowserBackendID) -> (any BrowserBackend)? {
        id == .appleEvents ? appleEvents : playwright
    }

    /// Statuses are asked lazily, in the order the rules need them, because asking a managed
    /// backend may start its child (R2, R2.1).
    func select(_ conn: BrowserConnection) async -> Selection {
        let pref = conn.override ?? store.load()
        func ready(_ id: BrowserBackendID) async -> Bool { await backend(id)?.status().isReady ?? false }
        switch pref {
        case .appleEvents: return await ready(.appleEvents) ? .active(appleEvents!) : .none
        case .playwright: return await ready(.playwright) ? .active(playwright!) : .none
        case .auto:
            if let l = last[conn.key], clock().timeIntervalSince(l.at) < Self.guardWindow {
                if await ready(l.id), let b = backend(l.id) { return .active(b) }
                let other: BrowserBackendID = l.id == .appleEvents ? .playwright : .appleEvents
                return await ready(other) ? .guarded(other: other) : .none
            }
            if await ready(.playwright) { return .active(playwright!) }
            if await ready(.appleEvents) { return .active(appleEvents!) }
            return .none
        }
    }

    private func prune() {
        let now = clock()
        fence.prune(now: now, ttl: Self.guardWindow)
        last = last.filter { now.timeIntervalSince($0.value.at) < Self.guardWindow }
        if last.count > Self.maxTracked {
            for (k, _) in last.sorted(by: { $0.value.at < $1.value.at }).prefix(last.count - Self.maxTracked) { last[k] = nil }
        }
    }

    var trackedConnections: Int { last.count }

    /// The catalog names the active backend serves now. Empty with no ready backend.
    public func tools(_ conn: BrowserConnection) async -> [JSONValue] {
        guard case .active(let b) = await select(conn) else { return [] }
        return await b.tools().compactMap {
            guard let n = $0["name"]?.stringValue, BrowserToolCatalog.allNameSet.contains(n) else { return nil }
            if let why = UpstreamTool.refusal($0) {
                log("browser backend \(b.id.rawValue): tool \(n) is not served: \(why)")
                return nil
            }
            return Self.withTabGroupSchema(UpstreamTool.forwardedDescriptor($0))
        }
    }

    /// Injects optional `tab` and `group` parameters into every `browser_*` descriptor (#344).
    /// Neither parameter is added to `required`, preserving backward compatibility.
    static func withTabGroupSchema(_ descriptor: JSONValue) -> JSONValue {
        guard var o = descriptor.objectValue else { return descriptor }
        var schema = o["inputSchema"]?.objectValue ?? ["type": "object"]
        var props = schema["properties"]?.objectValue ?? [:]
        if props["tab"] == nil {
            props["tab"] = [
                "type": "string",
                "description": "Optional target tab ID (from browser_tabs list/new) or 0-based index for this call only.",
            ]
        }
        if props["group"] == nil {
            props["group"] = [
                "type": "string",
                "description": "Optional logical tab group name/ID for per-group cursor and tab organization.",
            ]
        }
        schema["properties"] = .object(props)
        o["inputSchema"] = .object(schema)
        return .object(o)
    }

    public func call(_ name: String, arguments: JSONValue, _ conn: BrowserConnection) async -> JSONValue {
        var conn = conn
        let stamp: UInt64
        if let a = conn.admission {
            stamp = a
        } else {
            #if DEBUG
            stamp = fence.stamp()   // test-only seam; not fencing for the pre-entry window
            #else
            return Self.errorResult("Internal error: browser call without a transport admission stamp.", backend: nil)
            #endif
        }
        conn.admission = stamp
        if Task.isCancelled {
            return Self.errorResult("Request cancelled.", backend: nil)
        }
        if fence.isStale(conn.key, stamp: stamp) {
            return Self.disconnected(nil)
        }
        // Fail fast before select()/tools() RPCs, queuing on `callGate`, or mutating `last` (F-B).
        if let busy = tabCoordinator.checkDriverBusy(holderKey: conn.key, now: clock()) {
            return Self.busyResult(holder: busy.holderKey, expiresInSeconds: busy.expiresInSeconds, backend: busy.backendId)
        }
        let backend: any BrowserBackend
        prune()
        switch await select(conn) {
        case .none:
            var text = Self.notSetUp
            if let p = playwright, case .needsSetup("playwright_not_installed")? = await p.peekStatus() {
                text += " Playwright is not installed."
            }
            return Self.errorResult(text, backend: nil)
        case .guarded(let other):
            return Self.errorResult("The browser backend used earlier in this conversation is no longer "
                + "ready. The \(other.rawValue) backend is ready but is not used automatically in the "
                + "middle of a task. Select it in OpenAB Computer, Browser tools, or send the "
                + "OAB-Browser-Backend header.", backend: nil)
        case .active(let b): backend = b
        }
        let served = await backend.tools().filter { UpstreamTool.refusal($0) == nil }.compactMap { $0["name"]?.stringValue }
        if Task.isCancelled {
            return Self.errorResult("Request cancelled.", backend: backend.id)
        }
        if fence.isStale(conn.key, stamp: stamp) {
            return Self.disconnected(backend.id)
        }
        guard served.contains(name) else {
            return Self.errorResult("\(name) is not available with the \(backend.id.rawValue) backend. "
                + "Install Playwright or select it in OpenAB Computer, Browser tools.", backend: backend.id)
        }
        if let why = UpstreamTool.nullOverrideRefusal(name, arguments) {
            return Self.errorResult(why, backend: backend.id)
        }
        // Re-check after the awaits above: a lease may have been taken meanwhile.
        if let busy = tabCoordinator.checkDriverBusy(holderKey: conn.key, now: clock()) {
            return Self.busyResult(holder: busy.holderKey, expiresInSeconds: busy.expiresInSeconds, backend: busy.backendId)
        }
        last[conn.key] = (backend.id, clock())
        return await withCallGate {
            await executeLocked(name, arguments: arguments, conn: conn, backend: backend)
        }
    }

    /// True when the call now inside the gate was admitted before its owner was released, or was
    /// cancelled. Checked after every backend await and before every write-back.
    private func fenceBroken() -> Bool {
        guard let a = activeCall else { return false }
        return Task.isCancelled || fence.isStale(a.key, stamp: a.stamp)
    }

    /// `Session disconnected.` with a stable `structuredContent.code` (same shape family as BUSY).
    /// Built with the code already inside so it survives `tag(_:backend: nil)`.
    private static func disconnected(_ backend: BrowserBackendID?) -> JSONValue {
        tag(
            [
                "content": [["type": "text", "text": "Session disconnected."]],
                "structuredContent": ["code": "SESSION_DISCONNECTED"],
                "isError": true,
            ],
            backend: backend
        )
    }

    private func executeLocked(
        _ name: String,
        arguments: JSONValue,
        conn: BrowserConnection,
        backend: any BrowserBackend
    ) async -> JSONValue {
        // Convention: every `await` added below this point must be followed by a `fenceBroken()`
        // check before any state write-back or further backend call.
        activeCall = (conn.key, conn.admission ?? 0)
        defer { activeCall = nil }
        if fenceBroken() {
            return Self.disconnected(backend.id)
        }
        if let busy = tabCoordinator.acquireOrRenewDriverLease(holderKey: conn.key, backendId: backend.id, now: clock()) {
            return Self.busyResult(holder: busy.holderKey, expiresInSeconds: busy.expiresInSeconds, backend: busy.backendId)
        }

        var rawArgs = arguments.objectValue ?? [:]
        let tabArg = rawArgs["tab"]?.stringValue ?? rawArgs["tab"]?.intValue.map(String.init)
        let groupArg = rawArgs["group"]?.stringValue.flatMap {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        rawArgs.removeValue(forKey: "tab")
        rawArgs.removeValue(forKey: "group")
        let forwardedArgs = JSONValue.object(rawArgs)

        do {
            if name == "browser_tabs" {
                return try await handleBrowserTabs(
                    rawArgs: rawArgs,
                    forwardedArgs: forwardedArgs,
                    tabArg: tabArg,
                    groupArg: groupArg,
                    conn: conn,
                    backend: backend
                )
            }
            if name == "browser_close" {
                return try await handleBrowserClose(
                    forwardedArgs: forwardedArgs,
                    tabArg: tabArg,
                    groupArg: groupArg,
                    conn: conn,
                    backend: backend
                )
            }

            if tabCoordinator.currentActiveIndex() == nil, tabCoordinator.hasActiveGroups {
                if case .failure(let err) = try await listAndReconcile(backend: backend) {
                    return err
                }
            }

            // Only browser_tabs uses `index` as a tab selector; other tools (e.g. browser_network_request)
            // have their own `index` semantics (F4).
            let resolution = tabCoordinator.resolveTarget(
                tabArg: tabArg,
                groupArg: groupArg,
                indexArg: nil
            )
            let actingTab: BrowserTabCoordinator.TabRecord?
            switch resolution {
            case .error(let msg):
                return Self.errorResult(msg, backend: backend.id)
            case .legacyNoTarget:
                actingTab = nil
            case .tab(let rec):
                actingTab = rec
                if tabCoordinator.currentActiveIndex() != rec.index {
                    let selRes = try await backend.call(
                        "browser_tabs",
                        arguments: ["action": "select", "index": .number(Double(rec.index))]
                    )
                    if fenceBroken() { return Self.disconnected(backend.id) }
                    if selRes["isError"]?.boolValue == true {
                        return Self.tag(selRes, backend: backend.id)
                    }
                    tabCoordinator.recordActiveIndex(rec.index)
                }
            }

            let canSpawnTab = Self.tabSpawningTools.contains(name)
            var beforeTabs: [BrowserTabCoordinator.ParsedTab]?
            if canSpawnTab, let actingTab, actingTab.group != nil {
                switch try await fetchTabsChecked(backend: backend) {
                case .failure(let err):
                    return err
                case .success(let fetched):
                    if case .failed(let msg) = tabCoordinator.reconcile(parsed: fetched.parsed) {
                        return Self.errorResult(msg, backend: backend.id)
                    }
                    beforeTabs = fetched.parsed
                }
            }

            let r = try await backend.call(name, arguments: forwardedArgs)
            if fenceBroken() { return Self.disconnected(backend.id) }

            if (name == "browser_navigate" || name == "browser_navigate_back"),
               r["isError"]?.boolValue != true, (actingTab != nil || tabCoordinator.hasActiveGroups) {
                if case .failure(let err) = try await listAndReconcile(backend: backend) {
                    return err
                }
            }

            if let beforeTabs, let actingGroup = actingTab?.group, r["isError"]?.boolValue != true {
                switch try await fetchTabsChecked(backend: backend) {
                case .failure(let err):
                    return err
                case .success(let fetchedAfter):
                    let outcome = tabCoordinator.claimNewTabs(
                        parsedAfter: fetchedAfter.parsed,
                        beforeTabs: beforeTabs,
                        group: actingGroup
                    )
                    if let errMsg = outcome.error {
                        return Self.errorResult(errMsg, backend: backend.id)
                    }
                    if !outcome.spawned.isEmpty {
                        return Self.annotateSpawned(r, spawned: outcome.spawned, group: actingGroup, backend: backend.id)
                    }
                }
            }
            return Self.tag(r, backend: backend.id)
        } catch let e as BrowserBackendError {
            if e.setupLost { log("browser backend \(backend.id.rawValue): setup lost (\(e.errorClass))") }
            return Self.errorResult("Browser call failed: \(e.errorClass)", backend: backend.id)
        } catch {
            return Self.errorResult("Browser call failed: backend_error", backend: backend.id)
        }
    }

    private enum CheckedOutcome<T> {
        case success(T)
        case failure(JSONValue)
    }

    private func fetchTabsChecked(
        backend: any BrowserBackend,
        arguments: JSONValue = ["action": "list"]
    ) async throws -> CheckedOutcome<(raw: JSONValue, parsed: [BrowserTabCoordinator.ParsedTab])> {
        let listRes = try await backend.call("browser_tabs", arguments: arguments)
        if fenceBroken() {
            return .failure(Self.disconnected(backend.id))
        }
        if listRes["isError"]?.boolValue == true {
            return .failure(Self.tag(listRes, backend: backend.id))
        }
        return .success((listRes, BrowserTabCoordinator.parseTabs(from: listRes)))
    }

    private func listAndReconcile(
        backend: any BrowserBackend,
        forwardedArgs: JSONValue = ["action": "list"]
    ) async throws -> CheckedOutcome<(raw: JSONValue, records: [BrowserTabCoordinator.TabRecord])> {
        switch try await fetchTabsChecked(backend: backend, arguments: forwardedArgs) {
        case .failure(let err):
            return .failure(err)
        case .success(let fetched):
            switch tabCoordinator.reconcile(parsed: fetched.parsed) {
            case .ok(let records):
                return .success((fetched.raw, records))
            case .failed(let msg):
                return .failure(Self.errorResult(msg, backend: backend.id))
            }
        }
    }

    private static let tabSpawningTools: Set<String> = [
        "browser_click", "browser_press_key", "browser_evaluate",
        "browser_run_code_unsafe", "browser_mouse_click_xy",
    ]

    private func handleBrowserTabs(
        rawArgs: [String: JSONValue],
        forwardedArgs: JSONValue,
        tabArg: String?,
        groupArg: String?,
        conn: BrowserConnection,
        backend: any BrowserBackend
    ) async throws -> JSONValue {
        let action = rawArgs["action"]?.stringValue ?? "list"
        switch action {
        case "list":
            switch try await listAndReconcile(backend: backend, forwardedArgs: forwardedArgs) {
            case .failure(let err):
                return err
            case .success(let res):
                return Self.annotateTabList(res.raw, records: res.records, backend: backend.id)
            }

        case "new":
            let targetGroup = groupArg ?? tabCoordinator.nextGroupId()
            let beforeParsed: [BrowserTabCoordinator.ParsedTab]
            switch try await fetchTabsChecked(backend: backend) {
            case .failure(let err):
                return err
            case .success(let fetched):
                if case .failed(let msg) = tabCoordinator.reconcile(parsed: fetched.parsed) {
                    return Self.errorResult(msg, backend: backend.id)
                }
                beforeParsed = fetched.parsed
            }

            let r = try await backend.call("browser_tabs", arguments: forwardedArgs)
            if fenceBroken() { return Self.disconnected(backend.id) }
            if r["isError"]?.boolValue == true {
                return Self.tag(r, backend: backend.id)
            }
            switch try await fetchTabsChecked(backend: backend) {
            case .failure(let err):
                return err
            case .success(let fetchedAfter):
                let outcome = tabCoordinator.claimNewTabs(
                    parsedAfter: fetchedAfter.parsed,
                    beforeTabs: beforeParsed,
                    group: targetGroup
                )
                if let errMsg = outcome.error {
                    return Self.errorResult(errMsg, backend: backend.id)
                }
                return Self.annotateNewTab(r, created: outcome.spawned.last, group: targetGroup, backend: backend.id)
            }

        case "select":
            let indexArg = rawArgs["index"]?.intValue
            switch tabCoordinator.resolveTarget(
                tabArg: tabArg,
                groupArg: groupArg,
                indexArg: indexArg
            ) {
            case .error(let msg):
                return Self.errorResult(msg, backend: backend.id)
            case .legacyNoTarget:
                let r = try await backend.call("browser_tabs", arguments: forwardedArgs)
                if fenceBroken() { return Self.disconnected(backend.id) }
                if r["isError"]?.boolValue != true, let idx = indexArg {
                    tabCoordinator.recordActiveIndex(idx)
                }
                return Self.tag(r, backend: backend.id)
            case .tab(let rec):
                var selectArgs = rawArgs
                selectArgs["action"] = "select"
                selectArgs["index"] = .number(Double(rec.index))
                let r = try await backend.call("browser_tabs", arguments: .object(selectArgs))
                if fenceBroken() { return Self.disconnected(backend.id) }
                if r["isError"]?.boolValue != true {
                    tabCoordinator.recordActiveIndex(rec.index)
                }
                return Self.tag(r, backend: backend.id)
            }

        case "close":
            let indexArg = rawArgs["index"]?.intValue
            if let groupArg, tabArg == nil, indexArg == nil {
                guard tabCoordinator.hasGroup(groupArg) else {
                    return Self.errorResult("Unknown tab group '\(groupArg)'.", backend: backend.id)
                }
                let records: [BrowserTabCoordinator.TabRecord]
                switch try await listAndReconcile(backend: backend) {
                case .failure(let err):
                    return err
                case .success(let res):
                    records = res.records
                }
                let groupTabs = records
                    .filter { $0.group == groupArg }
                    .sorted { $0.index > $1.index }
                var closedCount = 0
                for member in groupTabs {
                    let closeRes = try await backend.call(
                        "browser_tabs",
                        arguments: ["action": "close", "index": .number(Double(member.index))]
                    )
                    if fenceBroken() { return Self.disconnected(backend.id) }
                    if closeRes["isError"]?.boolValue == true {
                        return Self.tag(closeRes, backend: backend.id)
                    }
                    tabCoordinator.removeTab(member.tabId)
                    closedCount += 1
                }
                tabCoordinator.releaseGroup(groupArg)
                tabCoordinator.recordActiveIndex(nil)
                let summary: JSONValue = [
                    "content": [["type": "text", "text": .string("Closed group '\(groupArg)' (\(closedCount) tab(s)).")]],
                    "structuredContent": ["closedGroup": .string(groupArg), "closedCount": .number(Double(closedCount))],
                ]
                return Self.tag(summary, backend: backend.id)
            }
            return try await handleSingleClose(
                toolName: "browser_tabs",
                rawArgs: rawArgs,
                forwardedArgs: forwardedArgs,
                tabArg: tabArg,
                groupArg: groupArg,
                indexArg: indexArg,
                conn: conn,
                backend: backend
            )

        default:
            let r = try await backend.call("browser_tabs", arguments: forwardedArgs)
            return Self.tag(r, backend: backend.id)
        }
    }

    private func handleBrowserClose(
        forwardedArgs: JSONValue,
        tabArg: String?,
        groupArg: String?,
        conn: BrowserConnection,
        backend: any BrowserBackend
    ) async throws -> JSONValue {
        try await handleSingleClose(
            toolName: "browser_close",
            rawArgs: [:],
            forwardedArgs: forwardedArgs,
            tabArg: tabArg,
            groupArg: groupArg,
            indexArg: nil,
            conn: conn,
            backend: backend
        )
    }

    private func handleSingleClose(
        toolName: String,
        rawArgs: [String: JSONValue],
        forwardedArgs: JSONValue,
        tabArg: String?,
        groupArg: String?,
        indexArg: Int?,
        conn: BrowserConnection,
        backend: any BrowserBackend
    ) async throws -> JSONValue {
        if tabCoordinator.currentActiveIndex() == nil, tabCoordinator.hasActiveGroups {
            if case .failure(let err) = try await listAndReconcile(backend: backend) {
                return err
            }
        }
        switch tabCoordinator.resolveTarget(
            tabArg: tabArg,
            groupArg: groupArg,
            indexArg: indexArg
        ) {
        case .error(let msg):
            return Self.errorResult(msg, backend: backend.id)
        case .legacyNoTarget:
            let r = try await backend.call(toolName, arguments: forwardedArgs)
            if fenceBroken() { return Self.disconnected(backend.id) }
            if r["isError"]?.boolValue != true {
                tabCoordinator.recordActiveIndex(nil)
                if tabCoordinator.hasActiveGroups {
                    if case .failure(let err) = try await listAndReconcile(backend: backend) {
                        return err
                    }
                }
            }
            return Self.tag(r, backend: backend.id)
        case .tab(let rec):
            let r: JSONValue
            if toolName == "browser_tabs" {
                var closeArgs = rawArgs
                closeArgs["action"] = "close"
                closeArgs["index"] = .number(Double(rec.index))
                r = try await backend.call("browser_tabs", arguments: .object(closeArgs))
            } else {
                if tabCoordinator.currentActiveIndex() != rec.index {
                    let selRes = try await backend.call(
                        "browser_tabs",
                        arguments: ["action": "select", "index": .number(Double(rec.index))]
                    )
                    if fenceBroken() { return Self.disconnected(backend.id) }
                    if selRes["isError"]?.boolValue == true {
                        return Self.tag(selRes, backend: backend.id)
                    }
                    tabCoordinator.recordActiveIndex(rec.index)
                }
                r = try await backend.call("browser_close", arguments: forwardedArgs)
            }
            if fenceBroken() { return Self.disconnected(backend.id) }
            if r["isError"]?.boolValue != true {
                tabCoordinator.removeTab(rec.tabId)
            }
            return Self.tag(r, backend: backend.id)
        }
    }

    static func annotateTabList(
        _ result: JSONValue,
        records: [BrowserTabCoordinator.TabRecord],
        backend: BrowserBackendID
    ) -> JSONValue {
        var o = result.objectValue ?? [:]
        let summaryLines = records.map { r -> String in
            let g = r.group ?? "ungrouped"
            let urlPart = r.url.map { " (\($0))" } ?? ""
            return "- \(r.index) [tab=\(r.tabId), group=\(g)]\(urlPart)"
        }
        var content = o["content"]?.arrayValue ?? []
        if !summaryLines.isEmpty {
            content.append(["type": "text", "text": .string("\nTab Groups:\n" + summaryLines.joined(separator: "\n"))])
            o["content"] = .array(content)
        }
        var sc = o["structuredContent"]?.objectValue ?? [:]
        sc["tabs"] = .array(records.map { r in
            var item: [String: JSONValue] = [
                "tabId": .string(r.tabId),
                "index": .number(Double(r.index)),
                "group": r.group.map { .string($0) } ?? .null,
            ]
            if let u = r.url { item["url"] = .string(u) }
            if let t = r.title { item["title"] = .string(t) }
            return .object(item)
        })
        o["structuredContent"] = .object(sc)
        return tag(.object(o), backend: backend)
    }

    static func annotateNewTab(
        _ result: JSONValue,
        created: BrowserTabCoordinator.TabRecord?,
        group: String,
        backend: BrowserBackendID
    ) -> JSONValue {
        var o = result.objectValue ?? [:]
        var sc = o["structuredContent"]?.objectValue ?? [:]
        sc["group"] = .string(group)
        if let created {
            sc["tabId"] = .string(created.tabId)
            sc["index"] = .number(Double(created.index))
            var content = o["content"]?.arrayValue ?? []
            content.append([
                "type": "text",
                "text": .string("Assigned tabId=\(created.tabId) group=\(group) (index=\(created.index))"),
            ])
            o["content"] = .array(content)
        }
        o["structuredContent"] = .object(sc)
        return tag(.object(o), backend: backend)
    }

    static func annotateSpawned(
        _ result: JSONValue,
        spawned: [BrowserTabCoordinator.TabRecord],
        group: String,
        backend: BrowserBackendID
    ) -> JSONValue {
        var o = result.objectValue ?? [:]
        var sc = o["structuredContent"]?.objectValue ?? [:]
        sc["group"] = .string(group)
        sc["spawnedTabs"] = .array(spawned.map { .string($0.tabId) })
        o["structuredContent"] = .object(sc)
        return tag(.object(o), backend: backend)
    }

    // MARK: result shaping

    static func errorResult(_ text: String, backend: BrowserBackendID?) -> JSONValue {
        tag(["content": [["type": "text", "text": .string(text)]], "isError": true], backend: backend)
    }

    /// Redacts raw caller keys (`Mcp-Session-Id`, `attach:<session>`) into a non-replayable
    /// label so `BROWSER_BUSY` never leaks a session token that could be used to hijack `DELETE /mcp`.
    static func redactedHolderLabel(_ holderKey: String) -> String {
        let digest = SHA256.hash(data: Data(holderKey.utf8))
        let short = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        if holderKey.hasPrefix("attach:") {
            return "attach-\(short)"
        }
        return "client-\(short)"
    }

    static func busyResult(holder: String, expiresInSeconds: Int, backend: BrowserBackendID?) -> JSONValue {
        let safeHolder = redactedHolderLabel(holder)
        return tag(
            [
                "content": [["type": "text", "text": .string("Browser is busy: exclusively leased by '\(safeHolder)' (expires in \(expiresInSeconds)s). Retry after disconnect or lease expiry.")]],
                "structuredContent": [
                    "code": "BROWSER_BUSY",
                    "holder": .string(safeHolder),
                    "expiresInSeconds": .number(Double(expiresInSeconds)),
                ],
                "isError": true,
            ],
            backend: backend
        )
    }

    /// Adds `structuredContent.backend`, merging into an existing object and keeping every
    /// content block.
    static func tag(_ result: JSONValue, backend: BrowserBackendID?) -> JSONValue {
        guard let backend, var o = result.objectValue else { return result }
        var sc = result["structuredContent"]?.objectValue ?? [:]
        sc["backend"] = .string(backend.rawValue)
        o["structuredContent"] = .object(sc)
        return .object(o)
    }
}

// MARK: reporting (R1.6, R5.9)

/// A non-sensitive snapshot of the browser tiers: states and fixed classes, never a URL, tab
/// title or page text.
public struct BrowserReport: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let id: BrowserBackendID
        public let state: String          // ready | needs_setup | unavailable
        public let errorClass: String?
        public let mode: String?          // managed | external
        public let ownerSummary: String?
        /// `chrome: system 157.0.1` when the managed backend drives the user's installed Chrome, else nil.
        public var engine: String? = nil
        /// Whether this entry reflects an actual health check/probe rather than a cold state.
        public var probed: Bool = true
    }
    public let preference: BrowserPreference
    public let active: BrowserBackendID?
    public let backends: [Entry]

    /// One line for `sys_info` text.
    public var line: String {
        let parts = backends.map { e -> String in
            let name = e.id == .playwright ? "playwright" : "apple events"
            let m = e.mode.map { " (\($0)\(e.engine.map { ", \($0)" } ?? ""))" } ?? ""
            switch e.state {
            case "ready": return "\(name)\(m) ready"
            case "needs_setup" where e.errorClass == "playwright_not_installed": return "\(name) not installed"
            default: return "\(name)\(m) \(e.state.replacingOccurrences(of: "_", with: " "))\(e.errorClass.map { " (\($0))" } ?? "")"
            }
        }
        return "browser tools: " + (parts.isEmpty ? "none" : parts.joined(separator: ", "))
    }

    public var json: JSONValue {
        [
            "preference": .string(preference.rawValue),
            "active": active.map { .string($0.rawValue) } ?? .null,
            "backends": .array(backends.map { e in
                var o: [String: JSONValue] = ["id": .string(e.id.rawValue), "state": .string(e.state)]
                if let c = e.errorClass { o["class"] = .string(c) }
                if let m = e.mode { o["mode"] = .string(m) }
                if let w = e.ownerSummary { o["owner"] = .string(w) }
                if let g = e.engine { o["engine"] = .string(g) }
                return .object(o)
            }),
        ]
    }
}

extension BrowserRouter {
    /// Built from `peekStatus`, so reading it never starts a child or probes a listener. The
    /// active backend is the one `auto` would pick from what is known.
    public func report(_ conn: BrowserConnection? = nil) async -> BrowserReport {
        let pref = conn?.override ?? store.load()
        var entries: [BrowserReport.Entry] = []
        var firstReady: BrowserBackendID?
        for b in [playwright, appleEvents].compactMap({ $0 }) {
            let st = await b.peekStatus() ?? .unavailable("not_checked")
            let (state, cls): (String, String?)
            switch st {
            case .ready: (state, cls) = ("ready", nil); if firstReady == nil { firstReady = b.id }
            case .needsSetup(let c): (state, cls) = ("needs_setup", c)
            case .unavailable(let c): (state, cls) = ("unavailable", c)
            }
            var engine = await b.engineSummary
            if let cls, InstalledChromeProblem.classes.contains(cls), engine?.version != nil {
                engine = engine.map { BrowserEngineSummary(name: $0.name, version: nil) }
            }
            entries.append(.init(id: b.id, state: state, errorClass: cls, mode: await b.mode, ownerSummary: await b.ownerSummary,
                                    engine: engine?.text, probed: await b.isProbed))
        }
        var active: BrowserBackendID?
        switch pref {
        case .auto: active = firstReady
        case .appleEvents, .playwright:
            let want: BrowserBackendID = pref == .appleEvents ? .appleEvents : .playwright
            active = entries.first { $0.id == want && $0.state == "ready" }?.id
        }
        return BrowserReport(preference: pref, active: active, backends: entries)
    }
}
