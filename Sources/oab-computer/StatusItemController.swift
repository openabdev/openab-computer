import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import InstanceMCPCore

/// Menu bar presence for the daemon: at-a-glance health (permissions, activity) and the
/// handful of actions a human at the Mac actually needs. Everything else stays CLI/MCP.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let item: NSStatusItem
    private let menu = NSMenu()
    private let version: String
    private let url: String
    /// Live direct-bind tailnet URL (`https://<fqdn>:<port><path>`), set once Tailscale resolves a node name.
    var directBindURL: String? {
        didSet { refreshSwitchboardTitle() }
    }
    /// What the menu shows and copies as the URL: the live direct-bind tailnet URL, else `--public-url` if configured.
    private var currentURL: String? { directBindURL ?? (url.isEmpty ? nil : url) }
    /// The launchd job label when this process is a launchd job (`XPC_SERVICE_NAME`), nil for a Finder or terminal run.
    private let launchdJobLabel: String?
    private var underLaunchd: Bool { launchdJobLabel != nil }
    private let logPath: String
    private let tokenProvider: () -> String?
    /// Shown in the menu when the no-flag launch found no Tailscale login (token-only auth).
    private let notice: String?
    private let defaults: UserDefaults
    private let store: SetupWizardStore
    private let migrationNotesStore: MigrationNotesStore
    private var permissionSetupWindow: PermissionSetupWindowController?
    private var migrationNotesWindow: MigrationNotesWindowController?
    /// Relaunches the app for Screen Recording (design Q3): the new instance is started first, then this one quits.
    private lazy var relaunchCoordinator = RelaunchCoordinator(
        store: store,
        launch: { [launchdJobLabel] in
            // Under this app's LaunchAgent, KeepAlive brings the app back after the exit. Otherwise a detached shell
            // waits for this pid to exit (which frees the direct-bind port) and then starts the same invocation again: the
            // bundle for a Finder launch, the same executable and arguments for a flag launch from a terminal.
            guard launchdJobLabel == nil else { return true }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            // Without the job label, so an orphaned waiter or the copy it starts is never taken for the launchd job.
            p.environment = LaunchdJob.childEnvironment(ProcessInfo.processInfo.environment)
            let wait = "i=0; while kill -0 \"$1\" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done; if kill -0 \"$1\" 2>/dev/null; then echo \"relaunch: the old process (pid $1) still holds the port after 10 s; not starting a second copy\" >&2; exit 1; fi; shift; "
            if Bundle.main.bundlePath.hasSuffix(".app") {
                p.arguments = ["-c", wait + "exec /usr/bin/open -n \"$1\"", "sh", String(getpid()), Bundle.main.bundlePath]
            } else {
                let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
                p.arguments = ["-c", wait + "exec \"$@\"", "sh", String(getpid()), exe] + Array(CommandLine.arguments.dropFirst())
            }
            return (try? p.run()) != nil
        },
        terminate: { exit(0) })
    /// Revocation watch: 30 seconds, preflight reads only (`CoreWatch`). Runs for the life of the menu bar process.
    private var coreWatchTimer: Timer?
    private let coreReader = SystemCorePermissionReader()
    private let probeCache = ScreenRecordingProbeCache.shared
    /// The menu rows that show permission state, replaced in place when the shared status changes under an open menu.
    private var permissionItems: [NSMenuItem] = []
    private let attach: AttachManager?
    private let switchboardSupervisor: SwitchboardSupervisor?
    private lazy var switchboardMenu: SwitchboardMenu? = switchboardSupervisor.map { SwitchboardMenu(supervisor: $0) }
    /// Latest switchboard status, pushed from the supervisor. The menu is built synchronously, so it reads this.
    var switchboardStatus: SwitchboardStatus? {
        didSet { refreshSwitchboardTitle() }
    }
    private var switchboardTitleItem: NSMenuItem?
    /// The separator after the switchboard and grant rows; grant rows are inserted before it.
    private var grantAnchorItem: NSMenuItem?
    private var attachRowItem: NSMenuItem?
    private var tailnetRowItem: NSMenuItem?
    /// Last live-grant count seen; nil until the first async count lands.
    private var lastGrantCount: Int?
    private let upstreams: [NetworkUpstream]
    private let attachEnabled: Bool
    private let browserReport: (@Sendable () async -> BrowserReport)?
    /// Last known browser state. Refreshed from `peekStatus` (never starts the child) when the menu opens.
    private var browserState: NetworkBrowser?
    private var browserRowItem: NSMenuItem?
    private var browserRetryItem: NSMenuItem?
    /// Clears the managed child's failure latch (Retry). Nil when there is no managed browser.
    private let browserRetry: (@Sendable () async -> Void)?
    /// Install, update, remove and sign-in for the managed Playwright. Nil when Playwright is external (operator flag).
    private let browserTools: BrowserToolsController?
    private var grantRowItems: [NSMenuItem] = []
    private var grantTimer: Timer?
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    private var sessions = 0
    private var calls = 0
    private var denies = 0
    private var lastCall: (tool: String, who: String, at: Date)?
    private var flashWork: DispatchWorkItem?

    init(version: String, url: String, logPath: String, token: String? = nil,
         tokenProvider: (() -> String?)? = nil,
         defaults: UserDefaults = .standard, attach: AttachManager? = nil,
         switchboard: SwitchboardSupervisor? = nil, notice: String? = nil,
         upstreams: [NetworkUpstream] = [], attachEnabled: Bool = true,
         browserReport: (@Sendable () async -> BrowserReport)? = nil,
         browserTools: BrowserToolsController? = nil,
         browserRetry: (@Sendable () async -> Void)? = nil,
         migrationNotesStore: MigrationNotesStore = MigrationNotesStore(),
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.upstreams = upstreams
        self.attachEnabled = attachEnabled
        self.browserReport = browserReport
        self.browserTools = browserTools
        self.browserRetry = browserRetry
        self.migrationNotesStore = migrationNotesStore
        self.launchdJobLabel = LaunchdJob.jobLabel(environment: environment)
        self.version = version
        self.url = url
        self.logPath = logPath
        self.tokenProvider = tokenProvider ?? { token }
        self.notice = notice
        self.defaults = defaults
        self.store = SetupWizardStore(defaults: defaults)
        self.attach = attach
        self.switchboardSupervisor = switchboard
        self.item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        item.button?.image = Self.icon(active: false)
        item.button?.image?.isTemplate = true
        item.button?.toolTip = "OpenAB Computer \(version)"
        menu.delegate = self
        // Items set their own isEnabled. With auto-enabling on, AppKit validates each item by whether its target
        // answers the action and ignores isEnabled, so Reconnect and Disconnect & forget could not be grayed out.
        menu.autoenablesItems = false
        item.menu = menu
        startCoreWatch()
        refreshPermissionStatus()
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reopenSetupIfCoreMissing() }
        }
    }

    /// Show on the first launch that has anything missing. A machine that already has every grant is marked
    /// complete without a window. Missing core permissions show the wizard regardless of earlier closes.
    func showPermissionSetupIfNeeded() {
        // Right after a relaunch from the Restart button: reopen on the page the previous instance was on, even when
        // everything is granted. A silent relaunch after Finish has no page and falls through to the normal rules.
        if let page = store.consumeRelaunch()?.page {
            openPermissionSetup(page: page)
            return
        }
        let snapshot = resolvedPermissions().shown
        clearSpentIfGranted(snapshot)
        if snapshot.allGranted {
            store.hasShown = true
            // Permissions are done, but the Browser tools page is offered until it has been completed once (R5.1).
            if let page = BrowserWizardPolicy.pageOnAutoSetup(allGranted: true, browserTools: browserTools) {
                openPermissionSetup(page: page)
            }
            return
        }
        if PermissionSetupPolicy.shouldAutoShow(hasShown: store.hasShown, snapshot: snapshot) {
            showPermissionSetup()
        }
    }

    @objc func showPermissionSetup() {
        openPermissionSetup(page: nil)
    }

    /// Shows installer migration notes automatically once on first GUI launch after an upgrade (`#285`).
    /// No-op when no migration notes are pending.
    func showMigrationNotesIfPending() {
        guard let bundle = migrationNotesStore.pendingBundle() else { return }
        openMigrationNotes(bundle: bundle)
    }

    @objc func showMigrationNotes() {
        guard let bundle = migrationNotesStore.load() else { return }
        openMigrationNotes(bundle: bundle)
    }

    private func openMigrationNotes(bundle: MigrationNotesBundle) {
        if migrationNotesWindow == nil {
            migrationNotesWindow = MigrationNotesWindowController(
                store: migrationNotesStore,
                onOpenLog: { [weak self] in self?.openLog() }
            )
        }
        migrationNotesWindow?.show(bundle: bundle)
    }

    private func showAlert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func openPermissionSetup(page: WizardPage?) {
        if permissionSetupWindow == nil {
            permissionSetupWindow = PermissionSetupWindowController(store: store, relaunch: relaunchCoordinator,
                                                                    browserTools: browserTools)
        }
        permissionSetupWindow?.show(resume: page)
    }

    /// A process that sees Screen Recording granted has consumed the grant, including after the silent Finish relaunch
    /// (which reopens no wizard). A later revoke and re-grant may then relaunch once more.
    private func clearSpentIfGranted(_ snap: PermissionSnapshot) {
        if snap.screenRecording.isGranted, store.autoRelaunchSpent { store.autoRelaunchSpent = false }
    }

    /// Reopens the wizard after the user closed it, while a core permission is still missing.
    private func reopenSetupIfCoreMissing() {
        let visible = permissionSetupWindow?.isWindowVisible ?? false
        if PermissionSetupPolicy.shouldReopenOnActivation(windowVisible: visible, snapshot: resolvedPermissions().shown) {
            showPermissionSetup()
        }
    }

    /// Every 30 seconds: read Screen Recording and Accessibility with preflight calls only (no prompt, no
    /// capture, no Full Disk Access probe). Records that core was once granted, flags a later revocation in the
    /// status item tooltip, and pushes the two core results to the wizard if it is open. It never opens the window.
    /// With the window closed, the menu shows "Setup incomplete" on next open.
    private func startCoreWatch() {
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickCoreWatch() }
        }
        RunLoop.main.add(timer, forMode: .common)
        coreWatchTimer = timer
    }

    private func tickCoreWatch() {
        // Same timer: refresh the shared Screen Recording status so a grant made while the app runs reaches the menu.
        refreshPermissionStatus()
        let current = SharedPermissionStatus.resolve(process: CoreWatch.poll(coreReader), child: probeCache.latest).shown
        store.coreGrantedSeen = CoreWatch.seenAfter(previouslySeen: store.coreGrantedSeen, current: current)
        let revoked = CoreWatch.revoked(previouslySeen: store.coreGrantedSeen, current: current)
        item.button?.toolTip = revoked
            ? "OpenAB Computer \(version) · \(WizardCopy.setupIncomplete)"
            : "OpenAB Computer \(version)"
        if permissionSetupWindow?.isWindowVisible == true {
            permissionSetupWindow?.refreshCore(CoreWatch.poll(coreReader))
        }
    }

    /// Asks the shared cache for a fresh child probe (off the main thread, at most one per few seconds) when this
    /// process reports Screen Recording off, then redraws the permission rows if the menu is built.
    private func refreshPermissionStatus() {
        guard !coreReader.screenRecordingGranted() else { renderPermissionItems(); return }
        probeCache.refreshIfStale { [weak self] value in
            guard value != nil else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.renderPermissionItems() } }
        }
    }

    private func resolvedPermissions() -> ResolvedPermissions {
        SharedPermissionStatus.resolve(process: PermissionProbe.current(), child: probeCache.latest)
    }
    private static func icon(active: Bool) -> NSImage? {
        let name = active ? "desktopcomputer.and.arrow.down.fill" : "desktopcomputer.and.arrow.down"
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        return NSImage(systemSymbolName: name, accessibilityDescription: "OpenAB Computer")?.withSymbolConfiguration(cfg)
    }

    /// Fed every server log line; cheap string matching keeps the coupling to one closure.
    func observe(_ line: String) {
        if line.contains(" tools/call ") {
            calls += 1
            // "<principal> tools/call <tool>"
            let parts = line.split(separator: " ")
            if let i = parts.firstIndex(of: "tools/call"), i + 1 < parts.count {
                lastCall = (String(parts[i + 1]), i > 0 ? String(parts[i - 1]) : "?", Date())
            }
            flash()
        } else if line.contains(" opened by ") {
            sessions += 1
        } else if line.hasPrefix("deny ") || line.contains(" deny ") {
            denies += 1
        }
    }

    private func flash() {
        item.button?.image = Self.icon(active: true)
        flashWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.item.button?.image = Self.icon(active: false) }
        flashWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }

    // MARK: menu

    /// Reads the browser report (last known state; it never starts the child) and redraws the Browser tools row.
    func refreshBrowserState() {
        guard let browserReport else { return }
        Task { [weak self] in
            let r = await browserReport()
            await MainActor.run {
                guard let self else { return }
                self.browserState = NetworkBrowser(report: r)
                self.refreshSwitchboardTitle()
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()
        refreshBrowserState()
        refreshPermissionStatus()

        menu.addItem(label("OpenAB Computer \(version)"))
        if let u = currentURL {
            menu.addItem(label(u, action: #selector(copyURL), tip: "Click to copy"))
        } else {
            menu.addItem(label("Not listening (waiting for tailnet address)"))
        }
        if let token = tokenProvider(), !token.isEmpty {
            menu.addItem(label("Token: \(LiveTokenProvider.mask(token))", action: #selector(copyToken), tip: "Click to copy the bearer token"))
        }
        if let notice {
            menu.addItem(label(notice))
        }
        let section = currentNetworkSection()
        menu.addItem(.separator())
        menu.addItem(label(section.header))
        switchboardTitleItem = nil
        attachRowItem = nil
        tailnetRowItem = nil
        browserRowItem = nil
        for row in section.rows {
            if row.kind == .reverseAttach && attachEnabled && attach == nil { continue }
            let item = label(row.text, action: row.copyValue == nil ? nil : #selector(copyRow(_:)),
                             tip: row.copyValue == nil ? nil : "Click to copy")
            item.representedObject = row.copyValue
            menu.addItem(item)
            switch row.kind {
            case .switchboard: switchboardTitleItem = item
            case .reverseAttach: attachRowItem = item
            case .browser: browserRowItem = item
            case .tailnet: tailnetRowItem = item
            default: break
            }
        }
        menu.addItem(.separator())

        permissionItems = permissionMenuItems(resolvedPermissions())
        for item in permissionItems { menu.addItem(item) }
        menu.addItem(.separator())

        addBrowserToolsSection()

        addSwitchboardSection()
        addGrantSection()

        menu.addItem(label("Sessions \(sessions) · Calls \(calls)" + (denies > 0 ? " · Denied \(denies)" : "")))
        if let l = lastCall {
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            menu.addItem(label("Last: \(l.tool) by \(l.who) at \(f.string(from: l.at))"))
        } else {
            menu.addItem(label("No tool calls yet"))
        }
        menu.addItem(.separator())

        if let migrationTitle = MigrationNotesPresentation.menuItemTitle(bundle: migrationNotesStore.load()) {
            menu.addItem(label(migrationTitle, action: #selector(showMigrationNotes),
                               tip: "Review upgrade changes and warnings from the installer"))
        }
        menu.addItem(label("Open Log", action: #selector(openLog)))
        menu.addItem(label("Restart Agent", action: #selector(restart)))
        menu.addItem(label(MenuModel.quitTitle(underLaunchd: underLaunchd), action: #selector(quit)))
        startRefreshTimer()
    }

    // MARK: Playwright items

    /// Reads `install.json` only (no network, no process) and lists what the state allows.
    private func addBrowserToolsSection() {
        guard let browserTools else { return }
        browserTools.refresh()
        let installing: PlaywrightInstallProgress?? = {
            guard browserTools.model.isInstalling else { return nil }
            if case .installing(let p) = browserTools.model.phase { return .some(p) }
            return .some(nil)
        }()
        let items = MenuModel.playwrightMenu(state: browserTools.installState, plan: browserTools.plan,
                                             installing: installing, lastFailed: browserTools.lastFailed,
                                             externalProvider: browserTools.model.externalProvider,
                                             chromeOffered: browserTools.model.footer.showsUseInstalledChrome,
                                             engine: browserTools.installer.selectedEngine(),
                                             chromeVersion: browserTools.installer.installedChromeLiveVersion())
        for entry in items {
            let action: Selector?
            switch entry.kind {
            case .line: action = nil
            case .setUp: action = #selector(showBrowserSetup)
            case .install: action = #selector(installPlaywright)
            case .update: action = #selector(updatePlaywright)
            case .remove: action = #selector(removePlaywright)
            case .signIn: action = #selector(signInPlaywright)
            case .cancelInstall: action = #selector(cancelPlaywrightInstall)
            case .useChrome: action = #selector(useInstalledChrome)
            case .useDownloaded: action = #selector(useDownloadedChromium)
            }
            menu.addItem(label(entry.title, action: action, tip: entry.tip))
        }
        // Shown only while the managed child is latched as unavailable; kept hidden otherwise so a state refresh can reveal it.
        browserRetryItem = nil
        if browserRetry != nil {
            let r = label(WizardCopy.browserRetryMenu, action: #selector(retryPlaywright),
                          tip: "The browser child failed repeatedly and was stopped; start it again")
            r.isHidden = !(browserState?.offersRetry ?? false)
            menu.addItem(r)
            browserRetryItem = r
        }
        menu.addItem(.separator())
    }

    @objc private func retryPlaywright() {
        guard let browserRetry else { return }
        Task { [weak self] in
            await browserRetry()
            await MainActor.run { self?.refreshBrowserState() }
        }
    }

    @objc private func showBrowserSetup() { openPermissionSetup(page: .browser) }

    /// The consent sheet (R7.2 step 1): the same text as the wizard row. Nothing is downloaded before Install.
    @objc private func installPlaywright() {
        guard let browserTools else { return }
        confirmAndInstall(browserTools, title: WizardCopy.installSheetTitle(update: false),
                          text: WizardCopy.playwrightConsent(plan: browserTools.plan))
    }

    /// The update prompt (R7.7): never silent. It names the change and what is downloaded.
    @objc private func updatePlaywright() {
        guard let browserTools, case .installed(let id, _, _) = browserTools.installState else { return }
        // An update keeps the chosen browser: with the installed Chrome it downloads no Chromium and says so.
        let text = browserTools.installer.selectedEngine() == .installedChrome
            ? WizardCopy.updatePromptChrome(installed: id, plan: browserTools.plan)
            : WizardCopy.updatePrompt(installed: id, plan: browserTools.plan)
        confirmAndInstall(browserTools, title: WizardCopy.installSheetTitle(update: true), text: text)
    }

    /// **Use my installed Google Chrome…**: the same consent step as the wizard page. Nothing happens before the button.
    @objc private func useInstalledChrome() {
        guard let browserTools, let offer = browserTools.requestChromeConsent() else { return }
        switch offer {
        case .problem(let problem):
            showAlert(WizardCopy.chromeConsentTitle, WizardCopy.chromeProblem(problem))
        case .consent(let title, let text, _):
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = text
            alert.addButton(withTitle: WizardCopy.chromeConsentConfirm)
            alert.addButton(withTitle: WizardCopy.browserCancel)
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { browserTools.cancelChromeConsent(); return }
            browserTools.confirmChromeConsent { [weak self] result, _ in
                switch result {
                case .success: self?.showAlert("Playwright", WizardCopy.installReady)
                case .failure(.cancelled): break
                case .failure(let f): self?.showAlert("Playwright", WizardCopy.installFailure(f))
                }
            }
        }
    }

    /// Back to the downloaded Chromium. It asks first; the installed Chrome keeps working until the download succeeds.
    @objc private func useDownloadedChromium() {
        guard let browserTools, !browserTools.model.isInstalling else { return }
        let alert = NSAlert()
        alert.messageText = WizardCopy.chromeSwitchBackTitle
        alert.informativeText = WizardCopy.switchBackConsent + " " + WizardCopy.playwrightConsent(plan: browserTools.plan)
        alert.addButton(withTitle: WizardCopy.chromeSwitchBackConfirm)
        alert.addButton(withTitle: WizardCopy.browserCancel)
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        browserTools.useDownloadedChromium { [weak self] result, _ in
            switch result {
            case .success: self?.showAlert("Playwright", WizardCopy.installReady)
            case .failure(.cancelled): break
            case .failure(let f): self?.showAlert("Playwright", WizardCopy.installFailure(f))
            }
        }
    }

    private func confirmAndInstall(_ tools: BrowserToolsController, title: String, text: String) {
        guard !tools.model.isInstalling else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "Install")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        _ = tools.startInstall { [weak self] result, _ in
            switch result {
            case .success: self?.showAlert("Playwright", WizardCopy.installReady)
            case .failure(.cancelled): break
            case .failure(let f): self?.showAlert("Playwright", WizardCopy.installFailure(f))
            }
        }
    }

    @objc private func cancelPlaywrightInstall() { browserTools?.cancelInstall() }

    @objc private func removePlaywright() {
        guard let browserTools else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = WizardCopy.browserRemoveMenu.replacingOccurrences(of: "…", with: "?")
        alert.informativeText = WizardCopy.removalConfirmation(path: browserTools.plan.installPath)
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Remove")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        Task { @MainActor [weak self] in
            let outcome = await browserTools.remove()
            self?.showAlert("Playwright", WizardCopy.removalMessage(outcome, path: browserTools.plan.installPath))
        }
    }

    /// Opens the headed Playwright window on its own profile (the wizard page carries the note about it).
    @objc private func signInPlaywright() {
        guard let browserTools else { return }
        Task { @MainActor [weak self] in
            if case .failed(let c) = await browserTools.signIn() {
                self?.showAlert("Playwright", WizardCopy.signInFailed(c))
            }
        }
    }

    private func permissionMenuItems(_ resolved: ResolvedPermissions) -> [NSMenuItem] {
        let permissions = resolved.shown
        var items = [label("Set Up Permissions…", action: #selector(showPermissionSetup))]
        if SetupGate.evaluate(snapshot: permissions).blocksCore {
            items.append(label(WizardCopy.setupIncomplete))
        }
        items.append(permissionMenuItem("Screen Recording", kind: .screenRecording,
                                        state: permissions.screenRecording, action: #selector(openScreenPane)))
        items.append(permissionMenuItem("Accessibility", kind: .accessibility,
                                        state: permissions.accessibility, action: #selector(openAXPane)))
        items.append(permissionMenuItem("Full Disk Access", kind: .fullDiskAccess,
                                        state: permissions.fullDiskAccess, action: #selector(openFDAPane)))
        if let line = SharedPermissionStatus.menuRestartLine(resolved) {
            items.append(label(line, action: #selector(restartToFinishSetup),
                               tip: "macOS applies Screen Recording to a running app only after it restarts"))
        }
        return items
    }

    /// Replaces the permission rows in place. A no-op while the menu is not built.
    private func renderPermissionItems() {
        guard let first = permissionItems.first, menu.index(of: first) >= 0 else { return }
        let index = menu.index(of: first)
        for item in permissionItems { menu.removeItem(item) }
        permissionItems = permissionMenuItems(resolvedPermissions())
        for (offset, item) in permissionItems.enumerated() { menu.insertItem(item, at: index + offset) }
    }

    /// The same coordinator as the wizard's Finish: one request per app launch, new instance first, then quit.
    @objc private func restartToFinishSetup() {
        if !relaunchCoordinator.requestRelaunch(page: nil, automatic: true) {
            log("menu: restart to finish setup not started")
            showAlert("OpenAB Computer", WizardCopy.restartFailed)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        grantTimer?.invalidate()
        grantTimer = nil
    }

    /// Refreshes the grant rows and the backoff countdown while the menu is open. Added in
    /// `.common` mode: a `.default` timer does not fire while the menu tracks the mouse.
    private func startRefreshTimer() {
        grantTimer?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshGrants()
                self?.refreshSwitchboardTitle()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        grantTimer = timer
    }

    // MARK: switchboard

    private func addSwitchboardSection() {
        guard switchboardSupervisor != nil else { return }
        if let note = switchboardStatus?.note {
            menu.addItem(label(note))
        }
        // With no config there is nothing to reconnect or forget. A process dialling from
        // explicit flags cannot edit the saved files, so Configure and Forget are off there.
        let enabled = MenuModel.switchboardEnablement(switchboardStatus)
        let configure = label("Configure…", action: #selector(configureSwitchboard))
        configure.isEnabled = enabled.configure
        menu.addItem(configure)
        let reconnect = label("Reconnect", action: #selector(reconnectSwitchboard))
        reconnect.isEnabled = enabled.reconnect
        menu.addItem(reconnect)
        let forget = label("Disconnect & forget…", action: #selector(forgetSwitchboard))
        forget.isEnabled = enabled.forget
        menu.addItem(forget)
    }

    private func switchboardRowInput() -> NetworkSwitchboard {
        NetworkSwitchboard(status: switchboardStatus) { Self.timeFormatter.string(from: $0) }
    }

    /// The one place the Network rows are computed, for the first draw and every in-place refresh.
    private func currentNetworkSection() -> NetworkSection {
        MenuModel.directBindNetworkSection(
            directBindURL: directBindURL,
            upstreams: upstreams,
            switchboard: switchboardSupervisor == nil ? nil : switchboardRowInput(),
            liveGrants: lastGrantCount,
            attachEnabled: attachEnabled,
            publicURL: url.isEmpty ? nil : url,
            browser: browserState)
    }

    /// Update the Tailnet, Switchboard and Reverse attach rows in place from the single model function.
    private func refreshSwitchboardTitle() {
        let section = currentNetworkSection()
        for row in section.rows {
            switch row.kind {
            case .tailnet:
                tailnetRowItem?.title = row.text
                tailnetRowItem?.representedObject = row.copyValue
                tailnetRowItem?.target = self
                tailnetRowItem?.action = row.copyValue == nil ? nil : #selector(copyRow(_:))
                tailnetRowItem?.toolTip = row.copyValue == nil ? nil : "Click to copy"
            case .switchboard: switchboardTitleItem?.title = row.text
            case .reverseAttach: attachRowItem?.title = row.text
            case .browser: browserRowItem?.title = row.text
            default: break
            }
        }
        browserRetryItem?.isHidden = !(browserState?.offersRetry ?? false)
    }

    @objc private func configureSwitchboard() {
        Task { await switchboardMenu?.configure() }
    }

    @objc private func reconnectSwitchboard() {
        Task { await switchboardMenu?.reconnect() }
    }

    @objc private func forgetSwitchboard() {
        Task { await switchboardMenu?.forget() }
    }

    // MARK: reverse-attach grants

    /// The anchor separator always ends the block; grant rows (with their header, when there are any) go before it.
    private func addGrantSection() {
        let anchor = NSMenuItem.separator()
        grantAnchorItem = anchor
        grantRowItems = []
        menu.addItem(anchor)
        if attach != nil { refreshGrants() }
    }

    private func refreshGrants() {
        guard let attach else { return }
        Task { renderGrants(await attach.liveGrants()) }
    }

    /// Replace the grant rows under the header. The menu may be open while this runs.
    private func renderGrants(_ grants: [AttachManager.Grant]) {
        guard let anchor = grantAnchorItem, menu.index(of: anchor) >= 0 else { return }
        for item in grantRowItems { menu.removeItem(item) }
        grantRowItems = []
        lastGrantCount = grants.count
        refreshSwitchboardTitle()
        var index = menu.index(of: anchor)
        func insert(_ item: NSMenuItem) {
            menu.insertItem(item, at: index)
            grantRowItems.append(item)
            index += 1
        }
        if grants.isEmpty {
            insert(label("Reverse-attach grants: none"))
        } else {
            insert(label("Reverse-attach grants"))
        }
        let standaloneOwner = label("   Create owner grant…", action: #selector(createStandaloneOwnerGrant))
        insert(standaloneOwner)
        let now = Date()
        for grant in grants {
            let row = GrantRowModel.make(grant, now: now)
            let shell = row.shellEquivalent ? " · shell-equivalent" : ""
            insert(label("\(row.session) · \(row.profile)\(shell) · \(row.stateLabel) · \(row.expiresText)"))
            if let requested = row.requestedProfile {
                insert(label("   requested \(requested), served as \(row.profile)"))
            }
            if let warning = row.warning {
                insert(label("   ⚠︎ \(warning)"))
            }
            let revoke = label("   Revoke \(row.session)…", action: #selector(revokeGrant(_:)))
            revoke.representedObject = row.id
            insert(revoke)
            // Kept as a convenience shortcut when an observe row already exists; standalone pairing above works with zero rows (#332).
            if row.profile != ToolProfile.owner.rawValue {
                let makeOwner = label("   Create owner grant for \(row.session)…", action: #selector(createOwnerGrant(_:)))
                makeOwner.representedObject = row.id
                insert(makeOwner)
            }
        }
    }

    /// Standalone owner-grant pairing flow (#332): works with zero live grants.
    /// Presence check runs before generating the single-use, memory-only pairing code.
    @objc private func createStandaloneOwnerGrant() {
        guard let attach, let input = standaloneOwnerGrantInput() else { return }
        Task {
            do {
                let pairing = try await attach.createOwnerPairingCode(
                    ttl: input.duration,
                    sessionHint: input.sessionHint,
                    expectedPrincipal: input.expectedPrincipal
                )
                showPairingCodeAlert(pairing)
            } catch let failure as AttachManager.Failure {
                showOwnerGrantFailure(failure.description)
            } catch {
                showOwnerGrantFailure("\(error)")
            }
            renderGrants(await attach.liveGrants())
        }
    }

    private func standaloneOwnerGrantInput() -> OwnerPairingCodeInput? {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Create owner grant pairing code"
        alert.informativeText = "Generates a one-time pairing code (valid 10 minutes) that an agent can redeem over direct :8444 /attach for full owner control of this Mac. Touch ID or your password is asked next."
        let sessionField = NSTextField(frame: NSRect(x: 0, y: 96, width: 320, height: 24))
        sessionField.placeholderString = "Optional session name (e.g. mac)"
        let sessionHintLabel = NSTextField(wrappingLabelWithString: "Leave blank or enter the session on this Mac (e.g. mac), not the pod/connection name.")
        sessionHintLabel.frame = NSRect(x: 0, y: 62, width: 320, height: 28)
        sessionHintLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        sessionHintLabel.textColor = .secondaryLabelColor
        let expectedPrincipalField = NSTextField(frame: NSRect(x: 0, y: 32, width: 320, height: 24))
        expectedPrincipalField.placeholderString = "Optional expected principal (default: bearer)"
        let lifetime = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26), pullsDown: false)
        let options: [(String, TimeInterval)] = [("1 hour", 3600), ("24 hours", 86400),
                                                 ("365 days", AttachManager.ownerGrantMaxSeconds)]
        for (title, seconds) in options {
            lifetime.addItem(withTitle: title)
            lifetime.lastItem?.tag = Int(seconds)
        }
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 124))
        accessory.addSubview(sessionField)
        accessory.addSubview(sessionHintLabel)
        accessory.addSubview(expectedPrincipalField)
        accessory.addSubview(lifetime)
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return OwnerPairingCodeInput(
            rawSession: sessionField.stringValue,
            rawExpectedPrincipal: expectedPrincipalField.stringValue,
            duration: TimeInterval(lifetime.selectedItem?.tag ?? Int(AttachManager.defaultTTL))
        )
    }

    static func maskedPairingCode(_ code: String) -> String {
        String(repeating: "•", count: min(max(code.count, 8), 16))
    }

    static let concealedPasteboardType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    /// Copies the pairing code to `pasteboard` and marks the item with `org.nspasteboard.ConcealedType`
    /// as a voluntary hint to cooperating clipboard-history managers not to persist it.
    static func copyPairingCode(_ code: String, to pasteboard: NSPasteboard = .general) {
        let item = NSPasteboardItem()
        item.setString(code, forType: .string)
        item.setData(Data(), forType: concealedPasteboardType)
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }

    static func makePairingCodeAlert(_ pairing: AttachManager.PairingCode) -> (alert: NSAlert, codeField: NSTextField) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Owner pairing code ready"
        let ttlMinutes = max(1, Int(pairing.expiresAt.timeIntervalSinceNow.rounded() / 60))
        alert.informativeText = "Click Copy Code to copy this single-use code (kept masked on screen) and redeem via POST /attach on :8444. It expires in about \(ttlMinutes) minutes and is stored in memory only."
        let codeField = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        codeField.stringValue = maskedPairingCode(pairing.code)
        codeField.isEditable = false
        codeField.isSelectable = false
        codeField.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
        alert.accessoryView = codeField
        alert.addButton(withTitle: "Copy Code")
        alert.addButton(withTitle: "Done")
        return (alert, codeField)
    }

    private func showPairingCodeAlert(_ pairing: AttachManager.PairingCode) {
        let (alert, _) = Self.makePairingCodeAlert(pairing)
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            Self.copyPairingCode(pairing.code)
        }
    }

    /// Creates an owner grant to the same runtime and session as `sender`'s row. The admin credential is typed here,
    /// used for one mint and never stored. `AttachManager.createOwner` asks for presence before any mint.
    @objc private func createOwnerGrant(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let attach else { return }
        Task {
            guard let grant = await attach.get(id), let input = ownerGrantInput(session: grant.session) else { return }
            let request = AttachManager.Request(runtime: grant.runtime, session: grant.session, profile: .owner,
                                                ttl: input.duration, secret: nil, adminCredential: input.credential)
            do {
                _ = try await attach.createOwner(request, principal: "local user \(NSUserName())")
            } catch let failure as AttachManager.Failure {
                showOwnerGrantFailure(failure.description)
            } catch {
                showOwnerGrantFailure("\(error)")
            }
            renderGrants(await attach.liveGrants())
        }
    }

    /// Asks for the runtime's admin credential and the lifetime. Returns nil when cancelled or left empty.
    private func ownerGrantInput(session: String) -> (credential: String, duration: TimeInterval)? {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Create owner grant for \(session)?"
        alert.informativeText = "An owner grant gives full control of this Mac, including the shell. "
            + "Touch ID or your password is asked next. The admin credential is used once and not stored."
        let credentialField = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 300, height: 24))
        credentialField.placeholderString = "Runtime admin credential"
        let lifetime = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26), pullsDown: false)
        let options: [(String, TimeInterval)] = [("1 hour", 3600), ("24 hours", 86400),
                                                 ("365 days", AttachManager.ownerGrantMaxSeconds)]
        for (title, seconds) in options {
            lifetime.addItem(withTitle: title)
            lifetime.lastItem?.tag = Int(seconds)
        }
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        accessory.addSubview(credentialField)
        accessory.addSubview(lifetime)
        alert.accessoryView = accessory
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let credential = credentialField.stringValue
        guard !credential.isEmpty else { return nil }
        return (credential, TimeInterval(lifetime.selectedItem?.tag ?? Int(AttachManager.defaultTTL)))
    }

    private func showOwnerGrantFailure(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Owner grant not created"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        _ = alert.runModal()
    }

    @objc private func revokeGrant(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let attach else { return }
        Task {
            guard confirmRevoke() else { return }
            await attach.revokeIfPresent(id, reason: "revoked from the menu bar")
            renderGrants(await attach.liveGrants())
        }
    }

    /// Revoking closes the reverse-attach session, and the runtime's agent loses it.
    private func confirmRevoke() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Revoke this grant?"
        alert.informativeText = "The reverse-attach session closes now. Granting it again needs a new attach request."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Revoke")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func label(_ title: String, action: Selector? = nil, tip: String? = nil) -> NSMenuItem {
        let m = NSMenuItem(title: title, action: action, keyEquivalent: "")
        m.target = self
        m.isEnabled = action != nil
        m.toolTip = tip
        return m
    }

    private func permissionMenuItem(_ title: String, kind: PermissionKind,
                                    state: PermissionState, action: Selector) -> NSMenuItem {
        let mark: String
        switch state {
        case .granted: mark = "✓"
        case .denied: mark = "✗"
        case .unknown: mark = "?"
        }
        let item = label("\(mark) \(title)", action: state.isGranted ? nil : action)
        if kind == .fullDiskAccess && state == .unknown {
            item.toolTip = "No protected probe database was found; open settings to verify manually"
        }
        return item
    }

    @objc private func copyURL() {
        guard let u = currentURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(u, forType: .string)
    }
    @objc private func copyRow(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
    @objc private func copyToken() {
        guard let token = tokenProvider(), !token.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(token, forType: .string)
    }
    @objc private func openScreenPane() {
        NSWorkspace.shared.open(PermissionKind.screenRecording.settingsURL)
    }
    @objc private func openAXPane() {
        NSWorkspace.shared.open(PermissionKind.accessibility.settingsURL)
    }
    @objc private func openFDAPane() {
        NSWorkspace.shared.open(PermissionKind.fullDiskAccess.settingsURL)
    }
    @objc private func openLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
    }
    @objc private func restart() {
        let started = MenuModel.restart(
            underLaunchd: underLaunchd,
            relaunch: { relaunchCoordinator.requestRelaunch(page: nil, automatic: false) },
            exitProcess: { exit(0) })
        if !started {
            log("menu: restart not started")
            showAlert("OpenAB Computer", WizardCopy.restartFailed)
        }
    }
    @objc private func quit() {
        MenuModel.quit(jobLabel: launchdJobLabel, bootout: { label in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["bootout", "gui/\(getuid())/\(label)"]
            try? p.run()          // bootout SIGTERMs us; if it fails just exit
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) }
        }, exitProcess: { exit(0) })
    }
}
