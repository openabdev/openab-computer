import Foundation

/// Logical tab & group coordinator with a single exclusive driver lease (#344).
///
/// Mutex/gate state (`gateLocked` / `gateWaiters`) lives directly inside `actor BrowserRouter`
/// so all gate transitions are actor-isolated with zero `@unchecked Sendable` shared state (F1).
/// `TabGroup` organizes tabs inside the single active driver; concurrency between clients is
/// governed by one global `DriverLease` (fail-fast `BROWSER_BUSY` for non-holders).
struct BrowserTabCoordinator: Sendable {
    static let defaultLeaseTTL: TimeInterval = 15 * 60

    struct TabRecord: Equatable, Sendable {
        let tabId: String
        var index: Int
        var group: String?
        var url: String?
        var title: String?
    }

    struct TabGroup: Equatable, Sendable {
        let group: String
        var currentTabId: String?
        var tabIds: [String]
    }

    struct DriverLease: Equatable, Sendable {
        let holderKey: String
        let backendId: BrowserBackendID
        let acquiredAt: Date
        var lastActivity: Date
    }

    struct BusyInfo: Equatable, Sendable {
        let holderKey: String
        let backendId: BrowserBackendID
        let expiresInSeconds: Int
    }

    struct ParsedTab: Equatable, Sendable {
        let index: Int
        let title: String?
        let url: String?
        let isCurrent: Bool
    }

    private var nextTabSeq: Int = 1
    private var nextGroupSeq: Int = 1
    private var tabsById: [String: TabRecord] = [:]
    private var groups: [String: TabGroup] = [:]
    private var currentGroup: String?
    private var driverLease: DriverLease?
    private var activeBackendIndex: Int?


    let leaseTTL: TimeInterval

    init(leaseTTL: TimeInterval = BrowserTabCoordinator.defaultLeaseTTL) {
        self.leaseTTL = leaseTTL
    }

    var hasActiveGroups: Bool { !groups.isEmpty }
    var activeGroupCount: Int { groups.count }
    var activeDriverHolder: String? { driverLease?.holderKey }

    func hasGroup(_ group: String) -> Bool {
        groups[group] != nil
    }

    func tabs(inGroup group: String) -> [String] {
        groups[group]?.tabIds ?? []
    }

    func currentTab(forGroup group: String) -> String? {
        groups[group]?.currentTabId
    }

    mutating func sweepExpired(now: Date) {
        if let lease = driverLease, now.timeIntervalSince(lease.lastActivity) >= leaseTTL {
            releaseAllGroupsAndDriver()
        }
    }

    /// Non-mutating pre-check used before acquiring `callGate` so a second caller fails fast
    /// without queuing behind an active long-running call or polluting router state.
    func checkDriverBusy(holderKey: String, now: Date) -> BusyInfo? {
        guard let lease = driverLease,
              now.timeIntervalSince(lease.lastActivity) < leaseTTL,
              lease.holderKey != holderKey else {
            return nil
        }
        let remaining = max(0, leaseTTL - now.timeIntervalSince(lease.lastActivity))
        return BusyInfo(holderKey: lease.holderKey, backendId: lease.backendId, expiresInSeconds: Int(ceil(remaining)))
    }

    /// Acquire or renew the global exclusive driver lease for `holderKey`.
    /// Returns `nil` if `holderKey` holds the lease, or `BusyInfo` if another caller holds it.
    mutating func acquireOrRenewDriverLease(holderKey: String, backendId: BrowserBackendID, now: Date) -> BusyInfo? {
        sweepExpired(now: now)
        if var lease = driverLease {
            if lease.holderKey == holderKey {
                lease.lastActivity = now
                driverLease = lease
                return nil
            }
            let remaining = max(0, leaseTTL - now.timeIntervalSince(lease.lastActivity))
            return BusyInfo(holderKey: lease.holderKey, backendId: lease.backendId, expiresInSeconds: Int(ceil(remaining)))
        }
        // New lease: defensively drop any residue left by a previous driver (F-A2).
        for g in Array(groups.keys) { releaseGroup(g) }
        currentGroup = nil
        activeBackendIndex = nil
        driverLease = DriverLease(holderKey: holderKey, backendId: backendId, acquiredAt: now, lastActivity: now)
        return nil
    }

    #if DEBUG
    /// Test seam: drop only the lease record, leaving groups behind (models a write-back after release).
    mutating func dropLeaseOnlyForTesting() { driverLease = nil }
    #endif

    mutating func releaseOwner(_ ownerKey: String) {
        if driverLease?.holderKey == ownerKey {
            releaseAllGroupsAndDriver()
        }
    }

    private mutating func releaseAllGroupsAndDriver() {
        driverLease = nil
        currentGroup = nil
        for g in Array(groups.keys) {
            releaseGroup(g)
        }
    }

    mutating func releaseGroup(_ group: String) {
        if let grp = groups.removeValue(forKey: group) {
            for tid in grp.tabIds {
                tabsById[tid]?.group = nil
            }
            if currentGroup == group {
                currentGroup = nil
            }
        }
    }

    mutating func nextTabId() -> String {
        defer { nextTabSeq += 1 }
        return "tab-\(nextTabSeq)"
    }

    mutating func nextGroupId() -> String {
        while true {
            let candidate = "grp-\(nextGroupSeq)"
            nextGroupSeq += 1
            if groups[candidate] == nil {
                return candidate
            }
        }
    }

    mutating func recordActiveIndex(_ idx: Int?) {
        activeBackendIndex = idx
    }

    func currentActiveIndex() -> Int? {
        activeBackendIndex
    }

    enum ReconcileOutcome: Equatable {
        case ok([TabRecord])
        case failed(String)
    }

    struct ClaimOutcome: Equatable {
        let spawned: [TabRecord]
        let error: String?
    }

    private static func isDistinctURL(_ url: String?) -> Bool {
        guard let url else { return false }
        return !url.isEmpty && url != "about:blank"
    }

    /// Shared matching core: preserves existing `TabRecord` identities within the single driver.
    private func matchTrackedTabs(
        parsed: [ParsedTab]
    ) -> (updated: [String: TabRecord], usedIds: Set<String>, matchedIndices: Set<Int>) {
        var updated: [String: TabRecord] = [:]
        var usedIds = Set<String>()
        var matchedIndices = Set<Int>()

        // Pass 1: exact (index, url) match for distinct URLs.
        for p in parsed {
            if Self.isDistinctURL(p.url), let url = p.url,
               let match = tabsById.values.first(where: {
                   !usedIds.contains($0.tabId) && $0.index == p.index && $0.url == url
               }) {
                var rec = match
                rec.index = p.index
                rec.url = url
                rec.title = p.title ?? rec.title
                updated[rec.tabId] = rec
                usedIds.insert(rec.tabId)
                matchedIndices.insert(p.index)
            }
        }
        // Pass 2: URL match (handles mid-insert / close index shifts).
        for p in parsed where !matchedIndices.contains(p.index) {
            if Self.isDistinctURL(p.url), let url = p.url,
               let match = tabsById.values.first(where: { !usedIds.contains($0.tabId) && $0.url == url }) {
                var rec = match
                rec.index = p.index
                rec.url = url
                rec.title = p.title ?? rec.title
                updated[rec.tabId] = rec
                usedIds.insert(rec.tabId)
                matchedIndices.insert(p.index)
            }
        }
        return (updated, usedIds, matchedIndices)
    }

    /// Reconcile a fresh `browser_tabs list` snapshot with tracked tabs without claiming unowned tabs.
    /// Rejects empty snapshots while active groups exist so transient `list` glitches never wipe state.
    @discardableResult
    mutating func reconcile(parsed: [ParsedTab]) -> ReconcileOutcome {
        if parsed.isEmpty && !groups.isEmpty {
            return .failed("Browser returned an empty tab list while active tab groups exist; preserving state.")
        }
        if let cur = parsed.first(where: { $0.isCurrent }) {
            activeBackendIndex = cur.index
        }
        var (updated, usedIds, matchedIndices) = matchTrackedTabs(parsed: parsed)

        // Pass 3: positional index fallback for blank/untitled tabs, or mint new ungrouped tabId.
        for p in parsed where !matchedIndices.contains(p.index) {
            if let match = tabsById.values.first(where: { !usedIds.contains($0.tabId) && $0.index == p.index }) {
                var rec = match
                rec.index = p.index
                rec.url = p.url ?? rec.url
                rec.title = p.title ?? rec.title
                updated[rec.tabId] = rec
                usedIds.insert(rec.tabId)
            } else {
                let tid = nextTabId()
                updated[tid] = TabRecord(tabId: tid, index: p.index, group: nil, url: p.url, title: p.title)
                usedIds.insert(tid)
            }
        }
        tabsById = updated
        reconcileGroupsAndActiveIndex(parsed: parsed)
        return .ok(tabsById.values.sorted { $0.index < $1.index })
    }

    private mutating func reconcileGroupsAndActiveIndex(parsed: [ParsedTab]) {
        if let cur = parsed.first(where: { $0.isCurrent }) {
            activeBackendIndex = cur.index
        } else {
            activeBackendIndex = nil
        }
        for g in Array(groups.keys) {
            guard var grp = groups[g] else { continue }
            grp.tabIds = grp.tabIds.filter { tabsById[$0] != nil }
            if let cur = grp.currentTabId, tabsById[cur] == nil {
                grp.currentTabId = grp.tabIds.first
            }
            if grp.tabIds.isEmpty {
                groups.removeValue(forKey: g)
                if currentGroup == g { currentGroup = nil }
            } else {
                groups[g] = grp
            }
        }
    }

    /// Claim newly spawned tab(s) into `group` within the active driver.
    /// Only net-new tabs (`parsedAfter.count > beforeTabs.count`) are minted; in-place URL changes
    /// update the existing `TabRecord` without re-minting its `tabId`.
    @discardableResult
    mutating func claimNewTabs(
        parsedAfter: [ParsedTab],
        beforeTabs: [ParsedTab],
        group: String,
        makeCurrent: Bool = true
    ) -> ClaimOutcome {
        if parsedAfter.isEmpty && !groups.isEmpty {
            return ClaimOutcome(spawned: [], error: "Browser returned an empty tab list while active tab groups exist; preserving state.")
        }
        let hasNetNewTabs = parsedAfter.count > beforeTabs.count
        var (updated, usedIds, matchedIndices) = matchTrackedTabs(parsed: parsedAfter)
        var newRecords: [TabRecord] = []

        for p in parsedAfter where !matchedIndices.contains(p.index) {
            if let match = tabsById.values.first(where: { !usedIds.contains($0.tabId) && $0.index == p.index }) {
                var rec = match
                rec.index = p.index
                rec.url = p.url ?? rec.url
                rec.title = p.title ?? rec.title
                updated[rec.tabId] = rec
                usedIds.insert(rec.tabId)
                matchedIndices.insert(p.index)
            }
        }
        if hasNetNewTabs {
            for p in parsedAfter where !matchedIndices.contains(p.index) {
                let tid = nextTabId()
                let rec = TabRecord(tabId: tid, index: p.index, group: group, url: p.url, title: p.title)
                updated[tid] = rec
                usedIds.insert(tid)
                newRecords.append(rec)
            }
        }
        tabsById = updated

        if !newRecords.isEmpty {
            var grp = groups[group] ?? TabGroup(group: group, currentTabId: newRecords.last?.tabId, tabIds: [])
            for r in newRecords where !grp.tabIds.contains(r.tabId) {
                grp.tabIds.append(r.tabId)
            }
            if makeCurrent, let last = newRecords.last {
                grp.currentTabId = last.tabId
                currentGroup = group
                activeBackendIndex = last.index
            }
            groups[group] = grp
        }
        reconcileGroupsAndActiveIndex(parsed: parsedAfter)
        return ClaimOutcome(spawned: newRecords, error: nil)
    }

    mutating func removeTab(_ tabId: String) {
        guard let rec = tabsById.removeValue(forKey: tabId) else { return }
        let removedIdx = rec.index
        for id in Array(tabsById.keys) {
            if let idx = tabsById[id]?.index, idx > removedIdx {
                tabsById[id]?.index = idx - 1
            }
        }
        if let g = rec.group, var grp = groups[g] {
            grp.tabIds.removeAll { $0 == tabId }
            if grp.currentTabId == tabId {
                grp.currentTabId = grp.tabIds.first
            }
            if grp.tabIds.isEmpty {
                groups.removeValue(forKey: g)
                if currentGroup == g { currentGroup = nil }
            } else {
                groups[g] = grp
            }
        }
        activeBackendIndex = nil
    }

    enum Resolution: Equatable {
        case tab(TabRecord)
        case legacyNoTarget
        case error(String)
    }

    mutating func resolveTarget(
        tabArg: String?,
        groupArg: String?,
        indexArg: Int?
    ) -> Resolution {
        if let tabArg {
            guard let rec = lookupTab(tabArg) else {
                return .error("Unknown tab '\(tabArg)'. Call browser_tabs(action: \"list\") to inspect open tabs.")
            }
            if let groupArg, rec.group != groupArg {
                return .error("Tab '\(tabArg)' does not belong to group '\(groupArg)'.")
            }
            if let g = rec.group {
                groups[g]?.currentTabId = rec.tabId
            }
            currentGroup = rec.group
            return .tab(rec)
        }

        if let indexArg {
            if let rec = tabsById.values.first(where: { $0.index == indexArg }) {
                if let groupArg, rec.group != groupArg {
                    return .error("Tab index \(indexArg) does not belong to group '\(groupArg)'.")
                }
                if let g = rec.group {
                    groups[g]?.currentTabId = rec.tabId
                }
                currentGroup = rec.group
                return .tab(rec)
            }
            currentGroup = nil
            return .legacyNoTarget
        }

        if let groupArg {
            guard let grp = groups[groupArg] else {
                return .error("Unknown tab group '\(groupArg)'.")
            }
            guard let curId = grp.currentTabId, let rec = tabsById[curId] else {
                return .error("Tab group '\(groupArg)' has no active tab.")
            }
            currentGroup = groupArg
            return .tab(rec)
        }

        if let g = currentGroup,
           let grp = groups[g],
           let curId = grp.currentTabId,
           let rec = tabsById[curId] {
            return .tab(rec)
        }

        return .legacyNoTarget
    }

    func lookupTab(_ token: String) -> TabRecord? {
        if let exact = tabsById[token] { return exact }
        if let idx = Int(token) {
            return tabsById.values.first { $0.index == idx }
        }
        return nil
    }

    /// Parse either structured `structuredContent.tabs` or Playwright MCP markdown text lines
    /// (`- 0: (current) [Title] (url)`).
    static func parseTabs(from result: JSONValue) -> [ParsedTab] {
        if let arr = result["structuredContent"]?["tabs"]?.arrayValue {
            var out: [ParsedTab] = []
            for item in arr {
                guard let idx = item["index"]?.intValue else { continue }
                out.append(ParsedTab(
                    index: idx,
                    title: item["title"]?.stringValue,
                    url: item["url"]?.stringValue,
                    isCurrent: item["current"]?.boolValue ?? false
                ))
            }
            if !out.isEmpty { return out }
        }

        let text = result["content"]?.arrayValue?
            .compactMap { $0["text"]?.stringValue }
            .joined(separator: "\n") ?? ""
        var out: [ParsedTab] = []
        for rawLine in text.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("- ") else { continue }
            let rest = line.dropFirst(2)
            guard let colon = rest.firstIndex(of: ":"),
                  let idx = Int(rest[..<colon].trimmingCharacters(in: .whitespaces)) else { continue }
            var body = String(rest[rest.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            var isCurrent = false
            if body.hasPrefix("(current)") {
                isCurrent = true
                body = String(body.dropFirst("(current)".count)).trimmingCharacters(in: .whitespaces)
            }
            var title: String?
            var url: String?
            if body.hasPrefix("[") {
                let closeBracket = body.range(of: "] (", options: .backwards)?.lowerBound
                    ?? body.lastIndex(of: "]")
                if let closeBracket {
                    title = String(body[body.index(after: body.startIndex)..<closeBracket])
                    body = String(body[body.index(after: closeBracket)...]).trimmingCharacters(in: .whitespaces)
                }
            }
            if body.hasPrefix("("), body.hasSuffix(")"), body.count >= 2 {
                url = String(body.dropFirst().dropLast())
            } else if !body.isEmpty {
                url = body
            }
            out.append(ParsedTab(index: idx, title: title, url: url, isCurrent: isCurrent))
        }
        return out
    }
}
