import Foundation

/// Why an external Playwright may be used. There is no way to build an external backend
/// without one; nothing discovers port 8794 by itself (R7.8).
public enum BrowserTrust: Sendable, Equatable {
    /// The operator passed `--upstream browser=URL`.
    case operatorFlag
    /// Reserved for the Phase 2 "Use it" prompt.
    case userConsent
}

/// Tier P. Managed mode runs the installed `@playwright/mcp` as a stdio child of the app; with
/// nothing installed it reports `needsSetup("playwright_not_installed")`. External mode serves an
/// operator-supplied loopback listener and needs a `trust`.
public actor PlaywrightBackend: BrowserBackend {
    public nonisolated let id: BrowserBackendID = .playwright
    public static let healthTTL: TimeInterval = 30
    public static let toolsTTL: TimeInterval = 30

    private struct External {
        let transport: any PlaywrightTransport
        let endpoint: BrowserUpstreamURL.Endpoint
        let probe: any PortOwnerProbe
        let trust: BrowserTrust
    }
    private struct Managed {
        let locator: ManagedPlaywrightLocator
        let makeTransport: @Sendable (ManagedLaunchSpec, ManagedLaunchGate?, @escaping @Sendable (String) -> Void) -> any PlaywrightTransport
    }
    private let external: External?
    private let managed: Managed?
    private let euid: UInt32
    private let clock: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var health: (at: Date, status: BrowserBackendStatus)?
    private var toolCache: (at: Date, list: [JSONValue])?
    private var managedTransport: (spec: ManagedLaunchSpec, transport: any PlaywrightTransport)?
    private var shuttingDown: Task<Void, Never>?
    private var transportEpoch: UInt64 = 0
    public private(set) var lastOwner: PortOwner?

    /// Managed mode: the child under `locator`'s root, started on demand.
    public init(managed locator: ManagedPlaywrightLocator,
                makeTransport: @escaping @Sendable (ManagedLaunchSpec, ManagedLaunchGate?, @escaping @Sendable (String) -> Void) -> any PlaywrightTransport
                    = { spec, gate, log in ManagedPlaywrightTransport(spec: spec, log: log, launchGate: gate) },
                clock: @escaping @Sendable () -> Date = { Date() }, log: @escaping @Sendable (String) -> Void = { _ in }) {
        external = nil; managed = Managed(locator: locator, makeTransport: makeTransport)
        euid = geteuid(); self.clock = clock; self.log = log
    }

    /// External mode; `trust` is required.
    public init(external transport: any PlaywrightTransport, endpoint: BrowserUpstreamURL.Endpoint, probe: any PortOwnerProbe,
                trust: BrowserTrust, euid: UInt32 = geteuid(), clock: @escaping @Sendable () -> Date = { Date() },
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        external = External(transport: transport, endpoint: endpoint, probe: probe, trust: trust)
        managed = nil
        self.euid = euid; self.clock = clock; self.log = log
    }

    public var mode: String? { external == nil ? "managed" : "external" }

    public var engineSummary: BrowserEngineSummary? { managed?.locator.systemChromeSummary() }

    /// Process name and uid of the external listener, names only (R7.5.5).
    public var ownerSummary: String? { lastOwner.map { "\($0.name) (uid \($0.uid))" } }

    /// Stops the managed child, if one was started. Call on app quit.
    ///
    /// Terminal contract: a transport created after this call's entry epoch (for example by a
    /// concurrent tool call arriving while an earlier shutdown is draining) is intentionally not
    /// killed by this call.
    public func shutdown() async {
        health = nil; toolCache = nil   // a restarted child is judged afresh, never by the old one's cached status
        let epochAtEntry = transportEpoch
        while let active = shuttingDown {
            await active.value
            if shuttingDown == active { shuttingDown = nil }
        }
        if transportEpoch == epochAtEntry, let t = managedTransport?.transport {
            managedTransport = nil
            let task = Task { await t.shutdown() }
            shuttingDown = task
            await task.value
            if shuttingDown == task { shuttingDown = nil }
        }
        managed?.locator.forgetChromeCheck()   // after the transport is down, so an in-flight launch cannot record a pass behind it
    }

    // MARK: external

    /// The owner check runs live on every use; neither success nor failure is cached (R7.5.5).
    private func ownerCheck(_ e: External) -> BrowserBackendStatus? {
        guard let o = e.probe.owner(of: e.endpoint) else { return .unavailable("listener_owner_unknown") }
        lastOwner = o
        guard o.uid == euid else { return .unavailable("listener_owner_mismatch") }
        return nil
    }

    // MARK: managed

    /// A Chrome check that failed at a child launch (the launch gate) is reported exactly like one that failed in
    /// `locate()`: logged (#183), the transport shut down, and the caller shows `needsSetup` / throws with `setupLost`.
    /// Returns true when `error` was such a failure.
    private func chromeCheckFailedAtLaunch(_ error: Error) async -> Bool {
        guard managed != nil, let e = error as? PlaywrightTransportError,
              InstalledChromeProblem.classes.contains(e.errorClass) else { return false }
        health = nil; toolCache = nil
        log("browser: chrome_check_failed class=\(e.errorClass)")
        await shutdown()
        return true
    }

    /// The retryable launch refusal (`chrome_changed_during_check`): logged, and never `setupLost`, because the next
    /// call runs the full check again. The cached tool list is kept: a listed tool runs nothing, and every launch still
    /// passes the launch gate. Returns true when `error` was such a refusal.
    private func chromeChangedAtLaunch(_ error: Error) -> Bool {
        guard managed != nil, let e = error as? PlaywrightTransportError,
              e.errorClass == ManagedPlaywrightLocator.chromeChangedDuringCheck else { return false }
        health = nil
        log("browser: chrome_check_retry class=\(e.errorClass)")
        return true
    }

    private func managedTransportFor() async -> Result<any PlaywrightTransport, PlaywrightTransportError> {
        guard let m = managed else { return .failure(.init(errorClass: "playwright_not_installed")) }
        while true {
            while let active = shuttingDown {
            await active.value
            if shuttingDown == active { shuttingDown = nil }
        }
            switch m.locator.locate() {
            case .failure(let e):
                health = nil; toolCache = nil
                if InstalledChromeProblem.classes.contains(e.errorClass) { log("browser: chrome_check_failed class=\(e.errorClass)") }
                await shutdown()
                return .failure(e)
            case .success(let spec):
                if let t = managedTransport, t.spec == spec { return .success(t.transport) }
                // A changed install: the old child must be gone before the new transport exists, so
                // two children never share one profile.
                if let old = managedTransport {
                    health = nil; toolCache = nil
                    managedTransport = nil
                    let task = Task { await old.transport.shutdown() }
                    shuttingDown = task
                    await task.value
                    if shuttingDown == task { shuttingDown = nil }
                    continue
                }
                let t = m.makeTransport(spec, m.locator.launchGate(for: spec), log)
                transportEpoch &+= 1
                managedTransport = (spec, t)
                return .success(t)
            }
        }
    }

    // MARK: BrowserBackend

    public func status() async -> BrowserBackendStatus {
        let transport: any PlaywrightTransport
        if let e = external {
            if let bad = ownerCheck(e) { health = nil; return bad }
            transport = e.transport
        } else {
            switch await managedTransportFor() {
            case .failure(let e): return .needsSetup(e.errorClass)
            case .success(let t): transport = t
            }
            if await transport.isLatched { health = nil; return .unavailable("playwright_unavailable") }
            if await transport.isRestarting { health = nil; return .unavailable("playwright_restarting") }
        }
        if let h = health, clock().timeIntervalSince(h.at) < Self.healthTTL { return h.status }
        let s: BrowserBackendStatus
        do { try await transport.healthCheck(); s = .ready }
        catch {
            if await chromeCheckFailedAtLaunch(error), let e = error as? PlaywrightTransportError { return .needsSetup(e.errorClass) }
            _ = chromeChangedAtLaunch(error)
            s = .unavailable((error as? PlaywrightTransportError)?.errorClass ?? "upstream_unreachable")
        }
        // A restart gate is short; do not hold it for the whole TTL.
        if external != nil || s.isReady { health = (clock(), s) } else { health = nil }
        return s
    }

    public func peekStatus() async -> BrowserBackendStatus? {
        if let e = external {
            if let bad = ownerCheck(e) { health = nil; return bad }
            return health?.status
        }
        guard let m = managed else { return .needsSetup("playwright_not_installed") }
        switch m.locator.locate(createDirectories: false) {
        case .failure(let e):
            return .needsSetup(e.errorClass)
        case .success(let spec):
            guard let cur = managedTransport, cur.spec == spec else { return nil }
            if await cur.transport.isLatched { return .unavailable("playwright_unavailable") }
            if await cur.transport.isRestarting { return .unavailable("playwright_restarting") }
            return health?.status
        }
    }

    public var isProbed: Bool { get async { health != nil } }

    public func tools() async -> [JSONValue] {
        let transport: any PlaywrightTransport
        if let e = external {
            guard ownerCheck(e) == nil else { return [] }   // every use, even with a cached list
            transport = e.transport
        } else {
            guard case .success(let t) = await managedTransportFor() else { return [] }
            transport = t
            let latched = await transport.isLatched
            let restarting = await transport.isRestarting
            if latched || restarting {
                health = nil
                return []
            }
        }
        if let c = toolCache, clock().timeIntervalSince(c.at) < Self.toolsTTL { return c.list }
        do {
            let list = try await transport.listTools()
            toolCache = (clock(), list)
            return list
        } catch {
            if managed != nil { health = nil }
            if await chromeCheckFailedAtLaunch(error) { return [] }
            _ = chromeChangedAtLaunch(error)
            if managed != nil {
                let cls = (error as? PlaywrightTransportError)?.errorClass
                let latched = await transport.isLatched
                let restarting = await transport.isRestarting
                if cls == "playwright_unavailable" || cls == "playwright_restarting" || latched || restarting {
                    return []
                }
            }
        }
        return toolCache?.list ?? []   // a transient failure keeps the last known list
    }

    public func call(_ name: String, arguments: JSONValue) async throws -> JSONValue {
        let transport: any PlaywrightTransport
        if let e = external {
            if let bad = ownerCheck(e) {
                health = nil
                if case .unavailable(let c) = bad { throw BrowserBackendError(c, setupLost: true) }
                throw BrowserBackendError("listener_owner_unknown", setupLost: true)
            }
            transport = e.transport
        } else {
            switch await managedTransportFor() {
            case .failure(let e): throw BrowserBackendError(e.errorClass, setupLost: true)
            case .success(let t): transport = t
            }
            if await transport.isLatched {
                health = nil
                throw BrowserBackendError("playwright_unavailable", setupLost: true)
            }
            if await transport.isRestarting {
                health = nil
                throw BrowserBackendError("playwright_restarting")
            }
        }
        do { return try await transport.callTool(name, arguments: arguments) }
        catch let err as PlaywrightTransportError {
            if managed != nil { health = nil }
            if await chromeCheckFailedAtLaunch(err) { throw BrowserBackendError(err.errorClass, setupLost: true) }
            if chromeChangedAtLaunch(err) { throw BrowserBackendError(err.errorClass) }
            if err.errorClass == "playwright_unavailable" { health = nil; throw BrowserBackendError(err.errorClass, setupLost: true) }
            throw BrowserBackendError(err.errorClass)
        } catch {
            if managed != nil { health = nil }
            throw BrowserBackendError("upstream_unreachable")
        }
    }
}
