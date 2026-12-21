import Foundation
import Darwin

/// Everything needed to start the managed Playwright MCP (R7.4). There is no `--port`, `--host`
/// or `--allowed-hosts`: stdio is the transport and nothing listens.
public struct ManagedLaunchSpec: Equatable, Sendable {
    public let executable: String
    public let arguments: [String]
    public let environment: [String: String]
    public let workingDirectory: String
    /// The user's Chrome this spec launches (`Google Chrome.app`), or nil for the downloaded Chromium. The launch
    /// gate checks exactly this bundle, never the one `install.json` names at launch time.
    public let chromeAppPath: String?
    /// The locator generation captured when `locate()` obtained this spec (#208); nil for directly constructed specs.
    public let locatorGeneration: UInt64?

    public init(executable: String, arguments: [String], environment: [String: String], workingDirectory: String,
                chromeAppPath: String? = nil, locatorGeneration: UInt64? = nil) {
        self.executable = executable; self.arguments = arguments; self.environment = environment
        self.workingDirectory = workingDirectory; self.chromeAppPath = chromeAppPath
        self.locatorGeneration = locatorGeneration
    }
}

/// The moments of one child launch, as the transport reports them to its gate.
public enum ManagedLaunchPhase: Sendable {
    /// Right before `launcher.launch`; a non-nil result stops the launch.
    case before
    /// Right after `launcher.launch` succeeded and `launching` was recorded; releases pre-spawn accounting (#208).
    case spawned
    /// The child was launched and its initialize succeeded.
    case succeeded
    /// The spawn or the initialize failed.
    case failed
}
/// Called by the transport around every child launch (#169).
public typealias ManagedLaunchGate = @Sendable (ManagedLaunchPhase) -> PlaywrightTransportError?

/// Finds an installed Playwright under `root`. The install itself (download and verify) is not
/// part of this code; `install.json` is read, never written:
/// `{ "version": "<dir>", "chromiumExecutable": "<path relative to <root>/<version>>" }`.
/// Inside `<root>/<version>/`: `node/bin/node` and `pkg/node_modules/@playwright/mcp/cli.js`.
///
/// A class, so the one place that remembers a Chrome check is explicit and every holder shares it. The state
/// (`last`, `pending`, `staged`) is guarded by `lock`.
public final class ManagedPlaywrightLocator: @unchecked Sendable {
    public let root: URL
    /// Checks the user's Chrome when `install.json` records that the user chose it. Never used otherwise.
    public let chrome: any InstalledChromeChecking
    /// How long a full check made by `locate()` may be taken over by the launch that immediately follows it.
    public static let pendingTTL: TimeInterval = 10
    /// The retryable class of a launch refused because the bundle kept changing during the launch-time check.
    public static let chromeChangedDuringCheck = "chrome_changed_during_check"
    private let clock: @Sendable () -> Date
    private let lock = NSLock()
    /// The pass of the last child launch that succeeded; `locate()` reuses it while the identity is unchanged.
    private var last: (appPath: String, identity: ChromeIdentity, executable: String)?
    /// The result of a full check made by `locate()`: not reusable by `locate()`, only by the launch gate, once,
    /// while fresh and while the identity is unchanged, so the first launch costs one full check.
    private var pending: (appPath: String, identity: ChromeIdentity, executable: String, at: Date)?
    /// A launch-time pass waiting for the child's initialize to succeed. One slot for all transports: a stale
    /// `.succeeded` may promote another transport's pass, which is harmless because `last` only serves `locate()`.
    private var staged: (appPath: String, identity: ChromeIdentity, executable: String)?
    /// Once `invalidateAndDrain()` performs its locked state transition, `locate()` cannot mint a
    /// new spec until `endRemoval()`; every spec stamped before that transition is refused if it
    /// has not spawned; a launch already inside `launcher.launch` is drained and then terminated
    /// through `stopManaged()` before directory deletion (#208).
    private var generation: UInt64 = 0
    /// True while `PlaywrightInstaller.remove()` is in progress; causes `locate()` to fail closed
    /// even when `ownsRoot == false` leaves `install.json` on disk (#208).
    private var removing = false
    /// Number of launches currently inside the `.before` -> `launcher.launch` critical section (#208).
    private var inFlightLaunches = 0
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    /// Test-only hooks for deterministic interleaving regression tests (#208, #460).
    var onDrainWait: (@Sendable () -> Void)?
    var onNilChromeBeforeRevalidate: (@Sendable () -> Void)?
    var onBeforeRegistryPlacement: (@Sendable () -> Void)?
    var onRegistryLockBusy: (@Sendable () -> Void)?

    /// One token per `launchGate(for:)` call; assumes a 1:1 pairing with a single `ManagedPlaywrightTransport`
    /// whose `ensureRunning()` serializes `start()`. Sharing one gate across concurrent transports would under-count `inFlightLaunches`.
    private final class LaunchGateToken: @unchecked Sendable {
        var inFlight = false // guarded by ManagedPlaywrightLocator.lock
    }

    public init(root: URL, chrome: any InstalledChromeChecking = InstalledChromeChecker(),
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root; self.chrome = chrome; self.clock = clock
    }

    public static var defaultRoot: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support/oab-computer/playwright", isDirectory: true)
    }

    private struct Manifest: Decodable {
        let version: String
        let chromiumExecutable: String
        let manifestId: String?
        let systemChrome: SystemChromeRecord?
    }

    /// Mirrors `PlaywrightInstaller.recordIsOurs(_:)` by checking `manifestId == version`,
    /// `safeVersion`, and `hasOwnershipMarker(root:name:)` on the unresolved `<root>/<version>` entry.
    private static func isInstallerOwnedInstall(_ m: Manifest, root: URL) -> Bool {
        guard let id = m.manifestId, id == m.version, PlaywrightInstaller.safeVersion(m.version) else { return false }
        return PlaywrightInstaller.hasOwnershipMarker(root: root, name: m.version)
    }

    /// Creates `<root>/registry` with mode `0700`. When `installerOwned` is true and no entry exists,
    /// acquires `.install.lock` (non-blocking) to serialize with `sweepStaging()` and `remove()`,
    /// stages a pre-stamped temp directory and publishes it via `renamex_np(..., RENAME_EXCL)` so a
    /// racing foreign directory is never stamped, a live temp dir is never swept, and no crash can
    /// leave an unmarked registry behind.
    private func ensureRegistryDirectory(at registryURL: URL, installerOwned: Bool, fileManager fm: FileManager) -> Bool {
        guard installerOwned else {
            do {
                try fm.createDirectory(atPath: registryURL.path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                return true
            } catch { return false }
        }
        var st = stat()
        if lstat(registryURL.path, &st) == 0 { return true }
        var acquiredFD: Int32?
        for attempt in 0..<100 {
            if let fd = (try? PlaywrightInstaller.tryLock(root: root)) ?? nil {
                acquiredFD = fd
                break
            }
            if lstat(registryURL.path, &st) == 0 { return true }
            onRegistryLockBusy?()
            if attempt < 99 { usleep(5_000) }
        }
        guard let lockFD = acquiredFD else {
            // Lock stayed held past the bounded retry window: never create an unlocked staging dir
            // and never deadlock. Succeed if the lock holder already created `registry/`.
            return lstat(registryURL.path, &st) == 0
        }
        defer { PlaywrightInstaller.releaseLock(lockFD, root: root) }
        if lstat(registryURL.path, &st) == 0 { return true }
        let tmp = root.appendingPathComponent("\(PlaywrightInstaller.registryInitPrefix)\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let markerURL = tmp.appendingPathComponent(PlaywrightInstaller.dataMarker)
            try PlaywrightInstaller.dataMarkerContent.write(to: markerURL)
        } catch {
            try? fm.removeItem(at: tmp)
            return false
        }
        onBeforeRegistryPlacement?()
        if renamex_np(tmp.path, registryURL.path, UInt32(RENAME_EXCL)) == 0 {
            return true
        }
        let err = errno
        try? fm.removeItem(at: tmp)
        return err == EEXIST
    }

    /// `chrome: system` with the live bundle version when `install.json` records the user's Chrome; nil otherwise.
    /// Reads the record and the bundle's Info.plist only; the signature is checked by `locate()`.
    public func systemChromeSummary() -> BrowserEngineSummary? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("install.json")),
              let m = try? JSONDecoder().decode(Manifest.self, from: data), let choice = m.systemChrome else { return nil }
        return .systemChrome(version: chrome.displayVersion(appPath: choice.appPath))
    }

    /// The one spelling of a Chrome path used for the identity read, the remembered passes and `check()`: a trailing
    /// slash, `.` or `..` in `install.json` never makes two keys for one bundle.
    static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
    }

    /// Drops every remembered check, so the next `locate()` runs the full check.
    public func forgetChromeCheck() { lock.withLock { last = nil; pending = nil; staged = nil } }

    /// Invalidates every previously issued `launchGate(for:)` and pre-removal `locate()` spec,
    /// and clears remembered Chrome checks (#208).
    public func invalidate() {
        lock.withLock {
            generation &+= 1
            last = nil
            pending = nil
            staged = nil
        }
    }

    /// Marks removal in progress, invalidates every previously issued `launchGate(for:)` and `locate()`
    /// spec, then waits until any in-flight `.before` -> `launcher.launch` critical sections have finished (#208).
    /// Called by `PlaywrightInstaller.remove()` after unlinking an owned `install.json` and before `stopManaged()`.
    public func invalidateAndDrain() async {
        let drained: Bool = lock.withLock {
            removing = true
            generation &+= 1
            last = nil
            pending = nil
            staged = nil
            return inFlightLaunches == 0
        }
        if drained { return }
        onDrainWait?()
        await withCheckedContinuation { cont in
            let resumeNow: Bool = lock.withLock {
                if inFlightLaunches == 0 { return true }
                drainWaiters.append(cont)
                return false
            }
            if resumeNow { cont.resume() }
        }
    }

    /// Clears the removal-in-progress flag once `PlaywrightInstaller.remove()` completes (#208).
    public func endRemoval() {
        lock.withLock { removing = false }
    }

    private func releaseGateToken(_ token: LaunchGateToken?) {
        guard let token else { return }
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard token.inFlight else { return [] }
            token.inFlight = false
            inFlightLaunches = max(0, inFlightLaunches - 1)
            if inFlightLaunches == 0 {
                let w = drainWaiters
                drainWaiters.removeAll()
                return w
            }
            return []
        }
        for w in waiters { w.resume() }
    }

    /// The gate a transport runs around every child launch (first start, a changed install, a restart after a crash).
    /// `.before` is the full signature check of `chromeAppPath`, the Chrome the spec launches (nil: the downloaded
    /// Chromium, nothing to check). `install.json` is not read again, so a record changed after `locate()` can
    /// neither skip the check nor point it at another bundle. The check is made right
    /// before `launcher.launch`; a full check made by the `locate()` just before it is taken over once instead of
    /// being repeated. The identity is read before and after the check; if it differs the check runs once more, and
    /// if it still differs the launch is refused with the retryable class `chrome_changed_during_check`. A passing
    /// check is only staged: it becomes the pass `locate()` reuses when the child's initialize succeeds (`.succeeded`),
    /// and is dropped with the old pass when the spawn or initialize fails (`.failed`).
    /// Internal helper for unit tests that exercise Chrome identity/signature checks directly without `launchGate(for:)`.
    /// Production callers must use `launchGate(for:)` so `expectedGeneration` is always enforced.
    func checkAtLaunch(_ phase: ManagedLaunchPhase = .before, chromeAppPath: String?) -> PlaywrightTransportError? {
        checkAtLaunch(phase, chromeAppPath: chromeAppPath, expectedGeneration: nil, token: nil)
    }

    private func checkAtLaunch(_ phase: ManagedLaunchPhase, chromeAppPath: String?,
                               expectedGeneration: UInt64?, token: LaunchGateToken?) -> PlaywrightTransportError? {
        switch phase {
        case .spawned:
            releaseGateToken(token)
            return nil
        case .succeeded:
            lock.withLock { if let st = staged { last = st }; staged = nil }
            releaseGateToken(token)
            return nil
        case .failed:
            forgetChromeCheck()
            releaseGateToken(token)
            return nil
        case .before:
            let mismatch: Bool = lock.withLock {
                if let expectedGeneration, generation != expectedGeneration { return true }
                if let token, !token.inFlight {
                    token.inFlight = true
                    inFlightLaunches += 1
                }
                return false
            }
            if mismatch { return .init(errorClass: "playwright_not_installed") }
        }
        guard let raw = chromeAppPath else {
            onNilChromeBeforeRevalidate?()
            let invalidated: Bool = lock.withLock {
                last = nil; pending = nil; staged = nil
                if let expectedGeneration, generation != expectedGeneration { return true }
                return false
            }
            if invalidated {
                releaseGateToken(token)
                return .init(errorClass: "playwright_not_installed")
            }
            return nil
        }
        let appPath = Self.standardized(raw)
        lock.withLock { staged = nil }
        for attempt in 0..<2 {
            let before = ChromeIdentity.read(appPath: appPath)   // nil: the full check below names the real class
            let executable: String
            if attempt == 0, let before, let p = takePending(appPath: appPath, identity: before) {
                executable = p
            } else {
                switch chrome.check(appPath: appPath) {
                case .success(let c): executable = c.executablePath
                case .failure(let problem):
                    forgetChromeCheck()
                    releaseGateToken(token)
                    return .init(errorClass: problem.errorClass)
                }
            }
            if let before, ChromeIdentity.read(appPath: appPath) == before {
                let invalidated: Bool = lock.withLock {
                    if let expectedGeneration, generation != expectedGeneration {
                        staged = nil
                        return true
                    }
                    last = nil; pending = nil; staged = (appPath, before, executable)
                    return false
                }
                if invalidated {
                    releaseGateToken(token)
                    return .init(errorClass: "playwright_not_installed")
                }
                return nil
            }
        }
        forgetChromeCheck()
        releaseGateToken(token)
        return .init(errorClass: Self.chromeChangedDuringCheck)
    }

    private func takePending(appPath: String, identity: ChromeIdentity) -> String? {
        lock.withLock {
            defer { pending = nil }
            guard let p = pending, p.appPath == appPath, p.identity == identity else { return nil }
            let age = clock().timeIntervalSince(p.at)   // a clock that went back does not stretch the TTL
            guard age >= 0, age < Self.pendingTTL else { return nil }
            return p.executable
        }
    }

    private func passed(appPath: String, identity: ChromeIdentity) -> String? {
        lock.withLock { last.flatMap { $0.appPath == appPath && $0.identity == identity ? $0.executable : nil } }
    }

    /// The launch gate for a transport built from `spec`: it checks the Chrome that spec launches
    /// and refuses to launch if `spec` has no `locatorGeneration` or if `invalidate()` ran after
    /// `locate()` obtained `spec` (#208).
    /// Invariant: each returned gate is paired 1:1 with a single `ManagedPlaywrightTransport`.
    public func launchGate(for spec: ManagedLaunchSpec) -> ManagedLaunchGate {
        guard let expectedGeneration = spec.locatorGeneration else {
            return { phase in phase == .before ? PlaywrightTransportError(errorClass: "playwright_not_installed") : nil }
        }
        let appPath = spec.chromeAppPath
        let token = LaunchGateToken()
        return { self.checkAtLaunch($0, chromeAppPath: appPath, expectedGeneration: expectedGeneration, token: token) }
    }

    /// Reads the install and returns the launch vector. It starts no child. For the user's Chrome it runs the full
    /// check unless the identity equals the one recorded by the last successful launch. It never records a pass that
    /// it reuses itself: a check made by a call that starts nothing (status, the startup probe) is not tied to a
    /// launch. It leaves the result as a short-lived pending check that only the launch right after it may take over.
    /// One exception: while the pass of a successful launch of the same bundle stands, a full check that passes on a
    /// changed identity (Chrome updated itself while the child runs) replaces that pass, so the running child does
    /// not pay the full check on every call. The launch gate never reads `last`; it checks in full, or reuses the fresh pending check of the `locate()` just before it.
    public func locate(createDirectories: Bool = true) -> Result<ManagedLaunchSpec, PlaywrightTransportError> {
        let r = locateInstall(createDirectories: createDirectories)
        if case .failure = r { forgetChromeCheck() }
        return r
    }

    private func locateInstall(createDirectories: Bool) -> Result<ManagedLaunchSpec, PlaywrightTransportError> {
        let (capturedGeneration, isRemoving) = lock.withLock { (generation, removing) }
        if isRemoving {
            return .failure(.init(errorClass: "playwright_not_installed"))
        }
        let fm = FileManager.default
        let manifestURL = root.appendingPathComponent("install.json")
        guard fm.fileExists(atPath: manifestURL.path) else {
            return .failure(.init(errorClass: "playwright_not_installed"))
        }
        let invalid = Result<ManagedLaunchSpec, PlaywrightTransportError>.failure(.init(errorClass: "playwright_install_invalid"))
        guard let data = try? Data(contentsOf: manifestURL),
              let m = try? JSONDecoder().decode(Manifest.self, from: data),
              !m.version.isEmpty, !m.version.contains("/"), m.version != ".", m.version != ".." else { return invalid }
        let base = root.appendingPathComponent(m.version, isDirectory: true).resolvingSymlinksInPath()
        func inside(_ rel: String, executable: Bool) -> String? {
            let u = base.appendingPathComponent(rel).resolvingSymlinksInPath()
            guard u.path.hasPrefix(base.path + "/") else { return nil }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir), !isDir.boolValue else { return nil }
            if executable && !fm.isExecutableFile(atPath: u.path) { return nil }
            return u.path
        }
        guard let node = inside("node/bin/node", executable: true),
              let cli = inside("pkg/node_modules/@playwright/mcp/cli.js", executable: false) else { return invalid }
        let chromium: String
        var chromePath: String?
        if let choice = m.systemChrome {
            let appPath = Self.standardized(choice.appPath)
            chromePath = appPath
            // The user's own Chrome, chosen with consent. A pass from a successful child launch stands while the
            // identity is unchanged; otherwise the full check runs here, answers this call, and is left as a
            // pending check for the launch that may follow. A failure is never remembered as a pass.
            let identity = ChromeIdentity.read(appPath: appPath)
            if let identity, let ok = passed(appPath: appPath, identity: identity) {
                chromium = ok
            } else {
                switch chrome.check(appPath: appPath) {
                case .success(let c):
                    chromium = c.executablePath
                    if let identity, ChromeIdentity.read(appPath: appPath) == identity {
                        let now = clock()
                        lock.withLock {
                            pending = (appPath, identity, c.executablePath, now)
                            if let l = last, l.appPath == appPath { last = (appPath, identity, c.executablePath) }
                        }
                    }
                case .failure(let problem): return .failure(.init(errorClass: problem.errorClass))
                }
            }
        } else {
            // Another engine: nothing of the user's Chrome is remembered (an engine switch clears the pass).
            forgetChromeCheck()
            guard let c = inside(m.chromiumExecutable, executable: true) else { return invalid }
            chromium = c
        }
        let profile = root.appendingPathComponent("profile").path
        let output = root.appendingPathComponent("output").path
        let registryURL = root.appendingPathComponent("registry", isDirectory: true)
        if createDirectories {
            for d in [profile, output] {
                do { try fm.createDirectory(atPath: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
                catch { return .failure(.init(errorClass: "playwright_install_invalid")) }
            }
            // Existing pre-registry installs (<= 0.15.5) have no `registry/` directory. Atomically
            // publish a pre-stamped directory only when `install.json` + `.oab-owned` prove this root
            // belongs to the installer so updates and `remove()` treat it as ours (#460).
            guard ensureRegistryDirectory(at: registryURL,
                                          installerOwned: Self.isInstallerOwnedInstall(m, root: root),
                                          fileManager: fm) else {
                return .failure(.init(errorClass: "playwright_install_invalid"))
            }
        }
        return .success(Self.launchSpec(node: node, cli: cli, chromium: chromium, profile: profile, output: output,
                                        workingDirectory: root.path, chromeAppPath: chromePath,
                                        locatorGeneration: capturedGeneration))
    }

    /// The one place the launch vector is built (R7.4): no `--port`, `--host` or `--allowed-hosts`,
    /// an allow-list environment, stdio only. The installer's health check uses it too, with
    /// `headless` so no window opens.
    public static func launchSpec(node: String, cli: String, chromium: String, profile: String, output: String,
                                  workingDirectory: String, headless: Bool = false,
                                  chromeAppPath: String? = nil,
                                  locatorGeneration: UInt64? = nil) -> ManagedLaunchSpec {
        let nodeDir = (node as NSString).deletingLastPathComponent
        let registry = (workingDirectory as NSString).appendingPathComponent("registry")
        let env: [String: String] = [
            "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(),
            "LANG": ProcessInfo.processInfo.environment["LANG"] ?? "en_US.UTF-8",
            "PATH": "\(nodeDir):/usr/bin:/bin",
            // Keep Playwright's server registry inside our managed directory so a symlinked or
            // TCC-blocked ~/Library/Caches/ms-playwright cannot hang startServer() under launchd.
            "PWTEST_SERVER_REGISTRY": registry,
        ]
        var args = [cli, "--user-data-dir", profile, "--output-dir", output, "--idle-timeout", "1800000",
                    "--browser", "chromium", "--executable-path", chromium, "--shared-browser-context",
                    "--caps", "vision,pdf"]
        if headless { args.append("--headless") }
        return ManagedLaunchSpec(executable: node, arguments: args, environment: env, workingDirectory: workingDirectory,
                                 chromeAppPath: chromeAppPath, locatorGeneration: locatorGeneration)
    }
}

/// A running child, as the transport sees it.
public protocol ManagedChild: AnyObject, Sendable {
    var channel: any StdioChannel { get }
    var hasExited: Bool { get }
    var exitInfo: ExitInfo? { get }
    var stderrClass: StderrClass? { get }
    func terminate() async
    func refreshDescendants()
}

extension ManagedChild {
    public func refreshDescendants() {}
}

extension ManagedProcess: ManagedChild {
    public var channel: any StdioChannel { self }
    public var stderrClass: StderrClass? { stderrRing.classify() }
}

public protocol ChildLauncher: Sendable {
    func launch(_ spec: ManagedLaunchSpec) throws -> any ManagedChild
}

public struct ProcessChildLauncher: ChildLauncher {
    public init() {}
    public func launch(_ spec: ManagedLaunchSpec) throws -> any ManagedChild {
        try ManagedProcess.spawn(executable: spec.executable, arguments: spec.arguments,
                                 environment: spec.environment, workingDirectory: spec.workingDirectory)
    }
}

/// Keeps the newest managed transport so a Retry action can reach it. The backend builds its transports
/// through `make`, which is passed as its `makeTransport`.
public final class ManagedTransportRetryHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ManagedPlaywrightTransport?
    private let launcher: any ChildLauncher
    private let clock: @Sendable () -> Date
    public init(launcher: any ChildLauncher = ProcessChildLauncher(), clock: @escaping @Sendable () -> Date = { Date() }) {
        self.launcher = launcher; self.clock = clock
    }

    public func make(_ spec: ManagedLaunchSpec, _ gate: ManagedLaunchGate?,
                     _ log: @escaping @Sendable (String) -> Void) -> any PlaywrightTransport {
        let t = ManagedPlaywrightTransport(spec: spec, launcher: launcher, clock: clock, log: log, launchGate: gate)
        lock.withLock { current = t }
        return t
    }

    /// Clears the latch of the current transport; the next browser call starts a child again.
    public func retry() async { let t = lock.withLock { current }; await t?.retry() }
}

/// The managed Playwright transport: starts the child on demand, speaks stdio MCP to it and
/// restarts it lazily, with backoff, after an unexpected exit. There is no timer: a child that
/// died is started again by the next call, never by itself.
public actor ManagedPlaywrightTransport: PlaywrightTransport {
    public static let backoff: [TimeInterval] = [1, 2, 4, 8, 16, 30]
    public static let failureWindow: TimeInterval = 120
    public static let failureLimit = 5
    /// A child must run this long before its failure restarts the backoff at 1 s.
    public static let stableRun: TimeInterval = 60

    private let spec: ManagedLaunchSpec
    private let launcher: any ChildLauncher
    private let clock: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let initTimeout: TimeInterval
    private let healthTimeout: TimeInterval
    private let callTimeout: TimeInterval
    private let launchGate: ManagedLaunchGate?

    private var child: (any ManagedChild)?
    private var client: StdioMCPClient?
    private var starting: Task<Void, Error>?
    private var failures: [Date] = []
    private var step = 0
    /// When the current child finished its initialize; nil while none runs.
    private var startedAt: Date?
    /// Set by `shutdown()`; a closed transport never starts a child again.
    private var closed = false
    /// The child launched by an in-flight `start()`, so `shutdown()` can end it before it is adopted.
    private var launching: (any ManagedChild)?
    /// An in-flight `terminate()` after a hang or exit, so a new child is not started while the old one still holds the profile lock.
    private var terminating: Task<Void, Never>?
    private var notBefore: Date?
    public private(set) var latched = false

    public init(spec: ManagedLaunchSpec, launcher: any ChildLauncher = ProcessChildLauncher(),
                initializeTimeout: TimeInterval = StdioMCPClient.initializeTimeout,
                healthTimeout: TimeInterval = StdioMCPClient.healthTimeout,
                callTimeout: TimeInterval = StdioMCPClient.callTimeout,
                clock: @escaping @Sendable () -> Date = { Date() }, log: @escaping @Sendable (String) -> Void = { _ in },
                launchGate: ManagedLaunchGate? = nil) {
        self.spec = spec; self.launcher = launcher; self.clock = clock; self.log = log; self.launchGate = launchGate
        self.initTimeout = initializeTimeout; self.healthTimeout = healthTimeout; self.callTimeout = callTimeout
    }

    /// The delay the next failure would impose; for tests.
    var nextBackoff: TimeInterval { Self.backoff[min(step, Self.backoff.count - 1)] }

    public var isLatched: Bool { latched }
    public var isRestarting: Bool { !latched && notBefore.map { clock() < $0 } ?? false }

    public func retry() {
        latched = false; failures = []; step = 0; notBefore = nil; startedAt = nil
    }

    public func shutdown() async {
        closed = true
        let c = child, starting = self.starting, launched = launching
        child = nil; client = nil
        await c?.terminate()
        await launched?.terminate()   // its initialize ends at once instead of after the timeout
        _ = try? await starting?.value
        while let t = terminating {
            await t.value
            if terminating == t { terminating = nil }
        }
    }

    // MARK: PlaywrightTransport

    public func healthCheck() async throws {
        let fresh = child == nil
        try await ensureRunning()
        if fresh {
            child?.refreshDescendants()
            return
        }
        do {
            try await client!.ping(timeout: healthTimeout)
            child?.refreshDescendants()
        } catch {
            await noteFailure(error)
            throw error
        }
    }

    public func listTools() async throws -> [JSONValue] {
        try await ensureRunning()
        do {
            let tools = try await client!.listTools(timeout: callTimeout)
            child?.refreshDescendants()
            return tools
        }
        catch {
            // A cap, cycle or bad cursor is the server's answer on a live channel, not a crash or a hang.
            // Whether the child died while answering is still checked, and still counts.
            if Self.isServerProtocolError(error) { await noteFailureIfDead() } else { await noteFailure(error) }
            throw error
        }
    }

    private static func isServerProtocolError(_ error: Error) -> Bool {
        guard let e = error as? PlaywrightTransportError else { return false }
        return ["tools_list_too_many_tools", "tools_list_too_many_pages", "tools_list_cursor_cycle",
                "tools_list_bad_cursor"].contains(e.errorClass)
    }

    public func callTool(_ name: String, arguments: JSONValue) async throws -> JSONValue {
        try await ensureRunning()
        do {
            let result = try await client!.callTool(name, arguments: arguments, timeout: callTimeout)
            child?.refreshDescendants()
            return result
        }
        catch { await noteFailure(error); throw error }
    }

    // MARK: supervision

    private func recordFailure() {
        let now = clock()
        // Only a child that ran for `stableRun` restarts the backoff; one that dies soon after a good init does not.
        if let s = startedAt, now.timeIntervalSince(s) >= Self.stableRun { step = 0 }
        startedAt = nil
        failures = failures.filter { now.timeIntervalSince($0) < Self.failureWindow } + [now]
        notBefore = now.addingTimeInterval(Self.backoff[min(step, Self.backoff.count - 1)])
        step += 1
        if failures.count >= Self.failureLimit { latched = true; log("browser: playwright_unavailable failures=\(failures.count)") }
    }

    private func terminateChild(_ c: any ManagedChild, client cl: StdioMCPClient?) async {
        let prev = terminating
        let t = Task {
            await prev?.value
            await cl?.close()
            await c.terminate()
        }
        terminating = t
        await t.value
        if terminating == t { terminating = nil }
    }

    /// If the child is gone (or its channel closed), log one classified line, record the failure
    /// and drop it. A live child that timed out is handled by `noteFailure`.
    private func noteFailureIfDead() async {
        guard let c = child else { return }
        let closed = await client?.isClosed ?? true
        guard c.hasExited || closed else { return }
        let cls = c.stderrClass?.rawValue ?? "none"
        log("browser: playwright_exit class=\(cls) \(c.exitInfo?.summary ?? "status=unknown")")
        child = nil; client = nil
        recordFailure()
        await terminateChild(c, client: nil)
    }

    /// After a failed request: a dead child is recorded as before. A live child that timed out is
    /// asked once more for a ping; if that times out too it is hung, so it is terminated and
    /// recorded as a failure, which puts it under the same backoff and latch as a crash.
    private func noteFailure(_ error: Error) async {
        await noteFailureIfDead()
        guard let c = child, let cl = client,
              (error as? PlaywrightTransportError)?.errorClass == "playwright_timeout" else { return }
        do { try await cl.ping(timeout: healthTimeout); return } catch {}
        guard child === c else { return }   // replaced while the confirming ping ran
        log("browser: playwright_hung \(c.exitInfo?.summary ?? "status=running")")
        child = nil; client = nil
        recordFailure()
        await terminateChild(c, client: cl)
    }

    private func ensureRunning() async throws {
        if closed { throw PlaywrightTransportError(errorClass: "playwright_closed") }
        if latched { throw PlaywrightTransportError(errorClass: "playwright_unavailable") }
        if let t = starting { try await t.value; return }
        await noteFailureIfDead()
        while let t = terminating {
            await t.value
            if terminating == t { terminating = nil }
        }
        if closed { throw PlaywrightTransportError(errorClass: "playwright_closed") }
        if latched { throw PlaywrightTransportError(errorClass: "playwright_unavailable") }
        if let t = starting { try await t.value; return }
        if child != nil { return }
        if let nb = notBefore, clock() < nb { throw PlaywrightTransportError(errorClass: "playwright_restarting") }
        let t = Task { try await self.start() }
        starting = t
        defer { starting = nil }
        try await t.value
    }

    private func start() async throws {
        if closed { throw PlaywrightTransportError(errorClass: "playwright_closed") }
        // Every child launch (first start, a changed install, a restart after a crash) passes the gate first.
        // Fail closed: no spec (user's Chrome or downloaded Chromium) is ever launched without a gate (#208).
        guard let launchGate else { throw PlaywrightTransportError(errorClass: "chrome_gate_missing") }
        if let stop = launchGate(.before) { throw stop }
        let c: any ManagedChild
        do { c = try launcher.launch(spec) }
        catch { _ = launchGate(.failed); recordFailure(); throw PlaywrightTransportError(errorClass: "playwright_spawn_failed") }
        launching = c
        _ = launchGate(.spawned)
        defer { launching = nil }
        let cl = StdioMCPClient(channel: c.channel)
        do {
            try await cl.initialize(timeout: initTimeout)
        } catch {
            _ = launchGate(.failed)
            if closed { await cl.close(); await c.terminate(); throw PlaywrightTransportError(errorClass: "playwright_closed") }
            let cls = c.stderrClass
            log("browser: playwright_start_failed class=\(cls?.rawValue ?? "none") \(c.exitInfo?.summary ?? "status=running")")
            await cl.close()
            await c.terminate()
            recordFailure()
            if let cls { throw PlaywrightTransportError(errorClass: cls.rawValue) }
            throw (error as? PlaywrightTransportError) ?? PlaywrightTransportError(errorClass: "playwright_exited")
        }
        if closed {
            _ = launchGate(.failed)
            await cl.close(); await c.terminate(); throw PlaywrightTransportError(errorClass: "playwright_closed")
        }
        child = c; client = cl
        startedAt = clock()
        _ = launchGate(.succeeded)
        c.refreshDescendants()
    }
}
