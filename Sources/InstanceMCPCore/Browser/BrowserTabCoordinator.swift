import Foundation

/// Logical tab & group lease coordinator for `BrowserRouter` (#344).
///
/// Mutex/gate state (`gateLocked` / `gateWaiters`) lives directly inside `actor BrowserRouter`
/// so all gate transitions are actor-isolated with zero `@unchecked Sendable` shared state (F1).
struct BrowserTabCoordinator: Sendable {
    static let defaultLeaseTTL: TimeInterval = 15 * 60

    struct TabRecord: Equatable, Sendable {
        let tabId: String
        var index: Int
        var group: String?
        var url: String?
        var title: String?
    }

    struct GroupLease: Equatable, Sendable {
        let group: String
        let ownerKey: String
        var currentTabId: String?
        var lastActivity: Date
        var tabIds: [String]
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
    private var leases: [String: GroupLease] = [:]
    private var callerCurrentGroup: [String: String] = [:]
    private var activeBackendIndex: Int?

    let leaseTTL: TimeInterval

    init(leaseTTL: TimeInterval = BrowserTabCoordinator.defaultLeaseTTL) {
        self.leaseTTL = leaseTTL
    }

    var hasActiveLeases: Bool { !leases.isEmpty }
    var activeGroupCount: Int { leases.count }

    func owner(forTabId tabId: String) -> String? {
        guard let g = tabsById[tabId]?.group else { return nil }
        return leases[g]?.ownerKey
    }

    func owner(forGroup group: String) -> String? {
        leases[group]?.ownerKey
    }

    func tabs(inGroup group: String) -> [String] {
        leases[group]?.tabIds ?? []
    }

    func currentTab(forGroup group: String) -> String? {
        leases[group]?.currentTabId
    }

    mutating func sweepExpired(now: Date) {
        let expired = leases.values
            .filter { now.timeIntervalSince($0.lastActivity) >= leaseTTL }
            .map(\.group)
        for g in expired {
            releaseGroup(g)
        }
    }

    mutating func releaseOwner(_ ownerKey: String) {
        let owned = leases.values.filter { $0.ownerKey == ownerKey }.map(\.group)
        for g in owned {
            releaseGroup(g)
        }
        callerCurrentGroup.removeValue(forKey: ownerKey)
    }

    mutating func releaseGroup(_ group: String) {
        if let lease = leases.removeValue(forKey: group) {
            for tid in lease.tabIds {
                tabsById[tid]?.group = nil
            }
            for (k, v) in callerCurrentGroup where v == group {
                callerCurrentGroup.removeValue(forKey: k)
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
            if leases[candidate] == nil {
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

    /// Reconcile a fresh `browser_tabs list` snapshot with tracked tabs without claiming unowned tabs.
    /// Matches by URL+index first, then unique URL (handling mid-insert/close index shifts, F2),
    /// then positional index fallback for blank/untitled tabs.
    @discardableResult
    mutating func reconcile(parsed: [ParsedTab]) -> [TabRecord] {
        if let cur = parsed.first(where: { $0.isCurrent }) {
            activeBackendIndex = cur.index
        }
        var updated: [String: TabRecord] = [:]
        var usedIds = Set<String>()
        var matchedParsedIndices = Set<Int>()

        // Pass 1: exact (index, url) match
        for p in parsed {
            if let url = p.url, !url.isEmpty, url != "about:blank",
               let match = tabsById.values.first(where: {
                   !usedIds.contains($0.tabId) && $0.index == p.index && $0.url == url
               }) {
                var rec = match
                rec.index = p.index
                rec.url = url
                rec.title = p.title ?? rec.title
                updated[rec.tabId] = rec
                usedIds.insert(rec.tabId)
                matchedParsedIndices.insert(p.index)
            }
        }
        // Pass 2: URL match (handles close/reorder/mid-insert index shifts)
        for p in parsed where !matchedParsedIndices.contains(p.index) {
            if let url = p.url, !url.isEmpty, url != "about:blank",
               let match = tabsById.values.first(where: {
                   !usedIds.contains($0.tabId) && $0.url == url
               }) {
                var rec = match
                rec.index = p.index
                rec.url = url
                rec.title = p.title ?? rec.title
                updated[rec.tabId] = rec
                usedIds.insert(rec.tabId)
                matchedParsedIndices.insert(p.index)
            }
        }
        // Pass 3: index fallback for tabs without distinct URLs, or mint new unowned tabId
        for p in parsed where !matchedParsedIndices.contains(p.index) {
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
        // Prune closed tabs from group leases.
        for g in Array(leases.keys) {
            guard var lease = leases[g] else { continue }
            lease.tabIds = lease.tabIds.filter { tabsById[$0] != nil }
            if let cur = lease.currentTabId, tabsById[cur] == nil {
                lease.currentTabId = lease.tabIds.first
            }
            if lease.tabIds.isEmpty {
                leases.removeValue(forKey: g)
            } else {
                leases[g] = lease
            }
        }
        return tabsById.values.sorted { $0.index < $1.index }
    }

    /// Claim newly spawned tab(s) into `group` owned by `ownerKey`, preserving existing tabs across
    /// mid-list inserts or index shifts (F2).
    @discardableResult
    mutating func claimNewTabs(
        parsedAfter: [ParsedTab],
        beforeTabs: [ParsedTab],
        group: String,
        ownerKey: String,
        now: Date,
        makeCurrent: Bool = true
    ) -> [TabRecord] {
        var newRecords: [TabRecord] = []
        var usedIds = Set<String>()
        var matchedAfterIndices = Set<Int>()
        var updated: [String: TabRecord] = [:]

        // Pass 1: preserve existing tracked tabs by (index, url) then by url (for mid-insert shifts).
        for p in parsedAfter {
            if let url = p.url, !url.isEmpty, url != "about:blank",
               let match = tabsById.values.first(where: {
                   !usedIds.contains($0.tabId) && $0.index == p.index && $0.url == url
               }) {
                var rec = match
                rec.index = p.index
                rec.url = url
                rec.title = p.title ?? rec.title
                updated[rec.tabId] = rec
                usedIds.insert(rec.tabId)
                matchedAfterIndices.insert(p.index)
            }
        }
        for p in parsedAfter where !matchedAfterIndices.contains(p.index) {
            if let url = p.url, !url.isEmpty, url != "about:blank",
               let match = tabsById.values.first(where: {
                   !usedIds.contains($0.tabId) && $0.url == url
               }) {
                var rec = match
                rec.index = p.index
                rec.url = url
                rec.title = p.title ?? rec.title
                updated[rec.tabId] = rec
                usedIds.insert(rec.tabId)
                matchedAfterIndices.insert(p.index)
            }
        }
        // Pass 2: for remaining entries, any index beyond beforeTabs count or unmatched by beforeTabs is new.
        let beforeIndices = Set(beforeTabs.map(\.index))
        for p in parsedAfter where !matchedAfterIndices.contains(p.index) {
            if beforeIndices.contains(p.index),
               let match = tabsById.values.first(where: { !usedIds.contains($0.tabId) && $0.index == p.index }),
               let beforeMatch = beforeTabs.first(where: { $0.index == p.index }),
               beforeMatch.url == p.url {
                var rec = match
                rec.index = p.index
                rec.url = p.url ?? rec.url
                rec.title = p.title ?? rec.title
                updated[rec.tabId] = rec
                usedIds.insert(rec.tabId)
            } else {
                let tid = nextTabId()
                let rec = TabRecord(tabId: tid, index: p.index, group: group, url: p.url, title: p.title)
                updated[tid] = rec
                usedIds.insert(tid)
                newRecords.append(rec)
            }
        }
        tabsById = updated

        if !newRecords.isEmpty {
            var lease = leases[group] ?? GroupLease(
                group: group,
                ownerKey: ownerKey,
                currentTabId: newRecords.last?.tabId,
                lastActivity: now,
                tabIds: []
            )
            for r in newRecords where !lease.tabIds.contains(r.tabId) {
                lease.tabIds.append(r.tabId)
            }
            if makeCurrent, let last = newRecords.last {
                lease.currentTabId = last.tabId
                callerCurrentGroup[ownerKey] = group
                activeBackendIndex = last.index
            }
            lease.lastActivity = now
            leases[group] = lease
        }
        return newRecords
    }

    mutating func removeTab(_ tabId: String) {
        guard let rec = tabsById.removeValue(forKey: tabId) else { return }
        let removedIdx = rec.index
        for id in Array(tabsById.keys) {
            if let idx = tabsById[id]?.index, idx > removedIdx {
                tabsById[id]?.index = idx - 1
            }
        }
        if let g = rec.group, var lease = leases[g] {
            lease.tabIds.removeAll { $0 == tabId }
            if lease.currentTabId == tabId {
                lease.currentTabId = lease.tabIds.first
            }
            if lease.tabIds.isEmpty {
                leases.removeValue(forKey: g)
                for (k, v) in callerCurrentGroup where v == g {
                    callerCurrentGroup.removeValue(forKey: k)
                }
            } else {
                leases[g] = lease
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
        indexArg: Int?,
        callerKey: String,
        now: Date
    ) -> Resolution {
        if let tabArg {
            guard let rec = lookupTab(tabArg) else {
                return .error("Unknown tab '\(tabArg)'. Call browser_tabs(action: \"list\") to inspect open tabs.")
            }
            if let groupArg, rec.group != groupArg {
                return .error("Tab '\(tabArg)' does not belong to group '\(groupArg)'.")
            }
            if let g = rec.group, let lease = leases[g], lease.ownerKey != callerKey {
                return .error("Tab '\(rec.tabId)' in group '\(g)' is leased by another caller.")
            }
            if let g = rec.group {
                leases[g]?.currentTabId = rec.tabId
                leases[g]?.lastActivity = now
                callerCurrentGroup[callerKey] = g
            }
            return .tab(rec)
        }

        if let indexArg {
            if let rec = tabsById.values.first(where: { $0.index == indexArg }) {
                if let groupArg, rec.group != groupArg {
                    return .error("Tab index \(indexArg) does not belong to group '\(groupArg)'.")
                }
                if let g = rec.group, let lease = leases[g], lease.ownerKey != callerKey {
                    return .error("Tab '\(rec.tabId)' in group '\(g)' is leased by another caller.")
                }
                if let g = rec.group {
                    leases[g]?.currentTabId = rec.tabId
                    leases[g]?.lastActivity = now
                    callerCurrentGroup[callerKey] = g
                }
                return .tab(rec)
            }
            return .legacyNoTarget
        }

        if let groupArg {
            guard var lease = leases[groupArg] else {
                return .error("Unknown or expired tab group '\(groupArg)'.")
            }
            guard lease.ownerKey == callerKey else {
                return .error("Tab group '\(groupArg)' is leased by another caller.")
            }
            guard let curId = lease.currentTabId, let rec = tabsById[curId] else {
                return .error("Tab group '\(groupArg)' has no active tab.")
            }
            lease.lastActivity = now
            leases[groupArg] = lease
            callerCurrentGroup[callerKey] = groupArg
            return .tab(rec)
        }

        // Neither tab nor group specified: use caller's recorded current group tab if present.
        if let g = callerCurrentGroup[callerKey],
           var lease = leases[g],
           lease.ownerKey == callerKey,
           let curId = lease.currentTabId,
           let rec = tabsById[curId] {
            lease.lastActivity = now
            leases[g] = lease
            return .tab(rec)
        }

        // Legacy unowned path: check if the currently active backend tab is leased by someone else.
        if let activeIdx = activeBackendIndex,
           let rec = tabsById.values.first(where: { $0.index == activeIdx }),
           let g = rec.group,
           let lease = leases[g],
           lease.ownerKey != callerKey {
            return .error("Active tab '\(rec.tabId)' in group '\(g)' is leased by another caller. Pass your own tab or group.")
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
            if body.hasPrefix("["), let closeBracket = body.firstIndex(of: "]") {
                title = String(body[body.index(after: body.startIndex)..<closeBracket])
                body = String(body[body.index(after: closeBracket)...]).trimmingCharacters(in: .whitespaces)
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
