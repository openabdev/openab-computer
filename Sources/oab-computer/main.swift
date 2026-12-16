import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import InstanceMCPCore

let version = "0.15.5"

// Hidden child of the permission wizard (not in --help). Reads the Screen Recording preflight in this fresh process,
// prints nothing, and exits 0 (granted) or 1. It runs before any other setup: no window, no log, no token, no port.
if PermissionCheckCommand.isInvocation(Array(CommandLine.arguments.dropFirst())) {
    exit(PermissionCheckCommand.exitCode(reader: SystemCorePermissionReader()))
}

// First-class rotation subcommand: `oab-computer rotate-token [--token-file <path>]`.
if CommandLine.arguments.count >= 2 && CommandLine.arguments[1] == "rotate-token" {
    var rotArgs = Array(CommandLine.arguments.dropFirst(2))
    var targetPath: String? = nil
    while !rotArgs.isEmpty {
        let flag = rotArgs.removeFirst()
        switch flag {
        case "--token-file":
            guard !rotArgs.isEmpty else {
                fputs("rotate-token: missing value for --token-file\n", stderr)
                exit(2)
            }
            targetPath = (rotArgs.removeFirst() as NSString).expandingTildeInPath
        case "-h", "--help":
            print("USAGE: oab-computer rotate-token [--token-file <path>]")
            exit(0)
        default:
            fputs("rotate-token: unknown argument \(flag)\n", stderr)
            exit(2)
        }
    }
    let resolved = targetPath ?? FirstRunSetup.tokenPath(home: FirstRunSetup.homeDirectory())
    do {
        _ = try FirstRunSetup.rotateToken(at: resolved)
        print("rotated token at \(resolved)")
        exit(0)
    } catch {
        fputs("rotate-token: \(error)\n", stderr)
        exit(1)
    }
}

// Subcommand: `oab-computer create-owner-pairing-code [--session <name>] [--ttl <secs>] [--expected-principal <principal>]`.
if CommandLine.arguments.count >= 2 && CommandLine.arguments[1] == "create-owner-pairing-code" {
    let parsed: OwnerPairingCodeCLI.Parsed
    do {
        parsed = try OwnerPairingCodeCLI.parse(Array(CommandLine.arguments.dropFirst(2)))
    } catch {
        fputs("create-owner-pairing-code: \(error)\n", stderr)
        exit(2)
    }
    if parsed.showHelp {
        print(OwnerPairingCodeCLI.usage)
        exit(0)
    }
    let semaphore = DispatchSemaphore(value: 0)
    var exitStatus: Int32 = 1
    Task {
        defer { semaphore.signal() }
        let attach = AttachManager(
            grantStore: nil,
            ownerStore: nil,
            ownerGate: LocalAuthOwnerGate(),
            ownerMaxSeconds: AttachManager.ownerGrantMaxSeconds
        )
        do {
            let pairing = try await OwnerPairingCodeCLI.run(parsed, attach: attach)
            print("pairing_code=\(pairing.code) expires_at=\(ISO8601DateFormatter().string(from: pairing.expiresAt))")
            exitStatus = 0
        } catch {
            fputs("create-owner-pairing-code: \(error)\n", stderr)
            exitStatus = 1
        }
    }
    semaphore.wait()
    exit(exitStatus)
}

struct Options {
    var path = "/mcp"
    var allowLogins: Set<String> = []
    var token: String? = nil
    var tokenFile: String? = nil
    var quiet = false
    var menuBar = false
    var publicURL: String? = nil
    var attach = true
    var persistGrants = true
    /// Raw `--max-lease` value; validated by `ServeOptions.parse` after the flag loop.
    var maxLease: String? = nil
    /// name=url pairs; each is a loopback MCP server whose tools are re-served.
    var upstreams: [(String, URL)] = []
    var playwrightRoot: String?
    /// openab-sb `…/vm/attach` to dial, its secret file, and the profile served there.
    var switchboard: String? = nil
    var switchboardSecretFile: String? = nil
    var switchboardProfile: ToolProfile = .observe
    /// The name given to --switchboard-profile when it was mapped (`desktop`, #59).
    var switchboardRequestedProfile: String? = nil
    /// Let `ui_action` set secure fields through the switchboard (refused by default).
    var switchboardAllowSecureSetValue = false
    /// Port for the tailnet direct-bind TLS listener (openabdev/openab-computer#288).
    var directBindPort: UInt16 = 8444
    /// Absolute directory for the audit file and the direct-bind directory (nil: the default paths).
    var stateDirectory: String? = nil
}

func usage() -> Never {
    print("""
    oab-computer \(version) — MCP server exposing this Mac (exec / screenshot / ui_snapshot / ui_action / mouse / key / osascript / sys_info)

    USAGE: oab-computer [--path /mcp] [--direct-bind-port 8444]
                        [--allow-login <email>]... (--token <str> | --token-file <path>)
                        [--quiet] [--menu-bar] [--public-url <https://…/mcp>]
           oab-computer rotate-token [--token-file <path>]
           oab-computer create-owner-pairing-code [--session <name>] [--ttl <secs>] [--expected-principal <principal>]

    With no arguments (a Finder launch): starts the menu bar app and binds only the node's
    tailnet IPv4 address on port 8444 with TLS, with a bearer token at ~/.config/oab-computer/token
    (created on first run, or copied from the 0.11.0 token at ~/.config/oab-instance-mcp/token)
    and the Tailscale login when `tailscale status` reports one. If no tailnet address exists,
    no network listener is started until Tailscale is connected.

    Auth (--token or --token-file is required):
      --allow-login   Tailscale login (verified via `tailscale whois`). Repeatable.
      --token         Shared bearer token; clients send `Authorization: Bearer <token>`.
      --token-file    Read the token from a file (trailing newline stripped).

      --direct-bind-port <n>
                      Port of the tailnet TLS listener (default 8444).
      --upstream <name=url>  Re-serve the tools of a loopback MCP server (e.g. the Playwright MCP
                      at browser=http://127.0.0.1:8794/mcp) under this daemon, subject to the
                      connection's tool profile. Repeatable. Tools appear with the upstream's
                      own names; owner sees every upstream tool, observe none.
      --playwright-root <dir>
                      Where the managed Playwright is installed (absolute path; default
                      ~/Library/Application Support/oab-computer/playwright). The app runs it as
                      a child process over stdio, with no listener. Without an install the browser
                      tools stay unlisted and the menu says Playwright is not installed.
      --state-dir <absolute path>
                      Keep the audit file (audit.jsonl) and the direct-bind certificate directory under this
                      directory instead of ~/Library/Application Support/oab-computer and
                      ~/.config/oab-computer. Default: the standard paths.
      --no-attach     Disable the reverse-attach plane (POST/GET /attach, DELETE /attach/{id}):
                      the human-credentialed endpoint through which Connect / Remote lends this
                      Mac to one openab-pty session (this Mac dials the pod; see the ADR).
      --max-lease <dur>
                      The longest lease POST /attach accepts: a whole number plus s, m, h or d,
                      from 1h to 365d (7d, 30d, 365d). Default 24h. Owner grants: at most 30d.
                      Outside that range the daemon exits 64.
                      GET /attach reports max_lease_secs (observe) and owner_max_lease_secs.
      --no-grant-persistence
                      Keep reverse-attach grants in memory only. By default live grants are
                      saved (record: ~/Library/Application Support/oab-computer/grants.json,
                      mode 600; secret: login Keychain) and re-dialled after a restart.
      --switchboard <wss://host/vm/attach>
                      Dial an openab-sb switchboard and serve this computer's tools on that socket, so
                      the switchboard's callers can reach it (this Mac dials out; nothing listens).
                      Redials on its own for as long as the process runs. ws:// is loopback-only.
      --switchboard-secret-file <path>
                      The VM secret from `openab-sb gen-secret` (required with --switchboard). Re-read
                      on every dial, so rotating it is: update the file; the next retry picks it up.
      --switchboard-profile observe|owner
                      Tool profile served to the switchboard (default observe: sys_info + screenshot;
                      owner: every tool, including the shell and the browser). The switchboard's own
                      per-caller allowlist applies on top.
      --switchboard-allow-secure-set-value
                      Let ui_action set_value fill secure (password) fields through the switchboard.
                      Off by default: openab-sb writes call arguments to its audit log. Turn it on only
                      for a switchboard that does not record them (audit_args = false).
      --menu-bar      Show a status item in the menu bar (permissions, activity, restart/quit).
      --public-url    The URL clients use (shown/copied from the menu); defaults to the local one.

    Run it as a LaunchAgent in the logged-in user's GUI session (gui/<uid>), not a
    LaunchDaemon — screenshot and input tools need the Aqua session and TCC grants.
    """)
    exit(64)
}

var opts = Options()
var args = Array(CommandLine.arguments.dropFirst())
// A launch with no flags takes the first-run path below. Its arguments are cleared so the flag loop does nothing.
let firstRunLaunch = FirstRunSetup.isNoFlagLaunch(arguments: args)
if firstRunLaunch { args = [] }
func next(_ flag: String) -> String {
    guard !args.isEmpty else { fputs("missing value for \(flag)\n", stderr); usage() }
    return args.removeFirst()
}
while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "--path": opts.path = next(a)
    case "--allow-login": opts.allowLogins.insert(next(a))
    case "--token":
        let t = next(a)
        guard !t.isEmpty else { fputs("--token is empty\n", stderr); usage() }
        opts.token = t
    case "--token-file": opts.tokenFile = next(a)
    case "--quiet": opts.quiet = true
    case "--menu-bar": opts.menuBar = true
    case "--no-grant-persistence": opts.persistGrants = false
    case "--public-url": opts.publicURL = next(a)
    case "--no-attach": opts.attach = false
    case "--max-lease": opts.maxLease = next(a)
    case "--direct-bind-port":
        guard let p = UInt16(next(a)), p != 0 else { fputs("bad --direct-bind-port\n", stderr); usage() }
        opts.directBindPort = p
    case "--state-dir":
        guard let dir = StatePaths.parseStateDirectory(next(a)) else {
            fputs("--state-dir wants an absolute path without . or .. components\n", stderr); usage()
        }
        opts.stateDirectory = dir
    case "--switchboard": opts.switchboard = next(a)
    case "--switchboard-secret-file": opts.switchboardSecretFile = next(a)
    case "--switchboard-allow-secure-set-value": opts.switchboardAllowSecureSetValue = true
    case "--switchboard-profile":
        let v = next(a)
        // The retired `desktop` (a 0.8.x plist flag) serves `observe` with a warning
        // rather than exiting: launchd would restart a refusing daemon forever and
        // take /mcp and /attach down with it (#59).
        guard let r = ToolProfile.resolve(requested: v) else {
            fputs("--switchboard-profile wants observe or owner\n", stderr); usage()
        }
        if let warning = r.warning {
            fputs("--switchboard-profile \(v): \(warning)\n", stderr)
            opts.switchboardRequestedProfile = v
        }
        opts.switchboardProfile = r.profile
    case "--upstream":
        let v = next(a)
        guard let eq = v.firstIndex(of: "="), let u = URL(string: String(v[v.index(after: eq)...])),
              u.host != nil else { fputs("--upstream wants name=http://host:port/path\n", stderr); usage() }
        // The upstream named `browser` is an external Playwright: literal loopback only (R7.5.2).
        if String(v[..<eq]) == "browser" {
            if opts.upstreams.contains(where: { $0.0 == "browser" }) {
                fputs("--upstream browser= may be given only once\n", stderr); exit(64)
            }
            do { _ = try BrowserUpstreamURL.endpoint(u) } catch {
                fputs("--upstream browser: \(error)\n", stderr); exit(64)
            }
        }
        opts.upstreams.append((String(v[..<eq]), u))
    case "--playwright-root":
        let v = next(a)
        guard v.hasPrefix("/") else { fputs("--playwright-root wants an absolute path\n", stderr); exit(64) }
        opts.playwrightRoot = v
    case "--version": print(version); exit(0)
    case "-h", "--help": usage()
    default: fputs("unknown flag \(a)\n", stderr); usage()
    }
}
let serveOptions: ServeOptions
switch ServeOptions.parse(maxLease: opts.maxLease) {
case .success(let o): serveOptions = o
case .failure(let e): fputs("\(e)\n", stderr); exit(64)
}

// No flags: the menu bar app with the bearer token file (~/.config/oab-computer/token), created on first
// run or copied from the 0.11.0 token, and the Tailscale login if one is detected. Without a login the launch
// continues with the token alone.
// Flag launches never reach this block, so their behavior and the installer's path are unchanged.
/// Writes the reason to stderr (the agent log, for a no-flag launch) and shows it in an alert, then the caller exits.
func showFirstRunAlert(_ message: String) {
    fputs(message + "\n", stderr)
    MainActor.assumeIsolated {
        _ = NSApplication.shared
        let alert = NSAlert()
        alert.messageText = "OpenAB Computer did not start"
        alert.informativeText = message
        alert.runModal()
    }
}

var firstRunNotice: String? = nil
var firstRunLines: [String] = []
/// The home directory a no-flag launch writes under; nil for flag launches, which keep their defaults.
var firstRunHome: String? = nil
if firstRunLaunch {
    opts.menuBar = true
    let home = FirstRunSetup.homeDirectory()
    firstRunHome = home
    // Before anything else writes: a Finder launch's stderr would otherwise go to /dev/null.
    FirstRunSetup.redirectStderr(toLogAt: FirstRunSetup.logPath(home: home))
    #if DEBUG
    let skipPortProbe = ProcessInfo.processInfo.environment["OAB_COMPUTER_NO_DIRECT_BIND"] != nil
    #else
    let skipPortProbe = false
    #endif
    if !skipPortProbe,
       let cli = FirstRunSetup.tailscaleCandidates().first,
       let tailnetIP = try? DirectBindCertificate.tailnetIPv4(cli: cli, runner: FirstRunSetup.systemTailscaleCommandRunner) {
        if SetupWizardStore().relaunchJustHappened {
            _ = FirstRunSetup.waitForPortFree(host: tailnetIP, port: opts.directBindPort, timeout: 5)
        }
        if FirstRunSetup.isPortInUse(host: tailnetIP, port: opts.directBindPort) {
            showFirstRunAlert(FirstRunSetup.portInUseMessage(host: tailnetIP, port: opts.directBindPort))
            exit(75)
        }
    }
    do {
        let plan = try FirstRunSetup.prepare(home: home)
        opts.tokenFile = plan.tokenPath
        if let login = plan.allowLogin { opts.allowLogins.insert(login) }
        firstRunNotice = plan.notice
        firstRunLines = plan.logLines
    } catch {
        showFirstRunAlert("Could not prepare the token file: \(error). Quit any other oab-computer or installer that is running, " +
                          "then open the app again. Details are in \(FirstRunSetup.logPath(home: home)).")
        exit(73)
    }
}

if opts.token != nil && opts.tokenFile != nil {
    fputs("set only one of --token or --token-file\n", stderr); exit(64)
}

if let f = opts.tokenFile {
    guard let s = try? String(contentsOfFile: (f as NSString).expandingTildeInPath, encoding: .utf8) else {
        fputs("cannot read --token-file \(f)\n", stderr); exit(66)
    }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty else { fputs("--token-file is empty\n", stderr); exit(66) }
    opts.token = t
}

// Validated before anything starts, so a typo fails the launch instead of a dial.
var switchboardTarget: (url: URL, file: URL, secret: String)? = nil
if let raw = opts.switchboard {
    let url: URL
    do { url = try Switchboard.validate(raw) } catch { fputs("\(error)\n", stderr); exit(64) }
    guard let f = opts.switchboardSecretFile else {
        fputs("--switchboard needs --switchboard-secret-file\n", stderr); exit(64)
    }
    let file = URL(fileURLWithPath: (f as NSString).expandingTildeInPath)
    // An unreadable secret file does not exit under the menu bar: launchd would restart a refusing
    // daemon forever and take /mcp and /attach down with it. The switchboard stays off unless
    // a saved config exists (SwitchboardStartup logs why). A headless process still exits 66.
    if let s = try? String(contentsOf: file, encoding: .utf8),
       !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        switchboardTarget = (url, file, s.trimmingCharacters(in: .whitespacesAndNewlines))
    } else if !opts.menuBar {
        fputs("cannot read --switchboard-secret-file \(f), or it is empty\n", stderr); exit(66)
    }
} else if opts.switchboardSecretFile != nil {
    fputs("--switchboard-secret-file needs --switchboard\n", stderr); exit(64)
} else if opts.switchboardAllowSecureSetValue && !opts.menuBar {
    fputs("--switchboard-allow-secure-set-value needs --switchboard or --menu-bar\n", stderr); exit(64)
}

let auth = AuthPolicy(allowedLogins: opts.allowLogins, bearerToken: opts.token, allowLocalUnauthenticated: false)
do { try auth.validate() } catch { fputs("\(error)\n", stderr); exit(64) }
if let refusal = auth.directBindRefusal(directBind: true) {
    fputs("\(refusal)\n", stderr); exit(64)
}

let fmt = ISO8601DateFormatter()
nonisolated(unsafe) var statusItem: StatusItemController? = nil
let log: @Sendable (String) -> Void = { msg in
    if !opts.quiet {
        FileHandle.standardError.write(Data("\(fmt.string(from: Date())) \(msg)\n".utf8))
    }
    if statusItem != nil {
        DispatchQueue.main.async { MainActor.assumeIsolated { statusItem?.observe(msg) } }
    }
}

// `--upstream browser=URL` is handed to the Playwright tier as an external Playwright, trusted
// because the operator passed the flag (R1.7, R7.8); the managed child is then not used. Without
// the flag the managed tier serves, or reports that Playwright is not installed. Other upstreams
// stay generic.
let playwrightLocator = ManagedPlaywrightLocator(
    root: opts.playwrightRoot.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? ManagedPlaywrightLocator.defaultRoot)
// The Retry menu item reaches the managed transport through this handle (the backend builds its transports with it).
let managedRetryHandle = ManagedTransportRetryHandle()
let playwrightBackend: PlaywrightBackend = {
    if let b = opts.upstreams.first(where: { $0.0 == "browser" }), let ep = try? BrowserUpstreamURL.endpoint(b.1) {
        return PlaywrightBackend(external: ExternalPlaywrightClient(url: b.1), endpoint: ep,
                                 probe: LibprocPortOwnerProbe(), trust: .operatorFlag, log: log)
    }
    return PlaywrightBackend(managed: playwrightLocator, makeTransport: managedRetryHandle.make, log: log)
}()
// The installer writes the same root the locator reads, so an install, an update or a removal takes
// effect on the next `browser_*` call with no restart. In external mode the serving check is skipped.
let playwrightInstaller = PlaywrightInstaller.standard(
    root: playwrightLocator.root,
    stopManaged: { await playwrightBackend.shutdown() },
    invalidateLaunch: { await playwrightLocator.invalidateAndDrain() },
    endRemoval: { playwrightLocator.endRemoval() },
    // With an external provider the router serves that one, so the managed copy cannot be "serving" yet; its own
    // health check already ran before this point.
    verifyServing: { await BrowserWizardWiring.verifyServing(upstreams: opts.upstreams, managedIsReady: { await playwrightBackend.status().isReady }) },
    onRemoved: { UserDefaultsBrowserPreferenceStore(log: log).resetIfPlaywright() },
    log: log)
let appleEventsBackend = AppleEventsBackend(log: log)
let browserRouter = BrowserRouter(appleEvents: appleEventsBackend, playwright: playwrightBackend,
                                  store: UserDefaultsBrowserPreferenceStore(log: log), log: log)
let browserServedExternally: Bool = opts.upstreams.contains(where: { $0.0 == "browser" })
let browserServed: Bool = opts.upstreams.contains(where: { $0.0 == "browser" })
    || { if case .success = playwrightLocator.locate() { return true }; return false }()
let server = MCPServer(
    name: "oab-computer",
    version: version,
    instructions: """
        You are operating a real Mac (\(Host.current().localizedName ?? "unknown")) through its logged-in \
        desktop session; a human may be watching the screen. Work in a see→act→see loop: `screenshot`, \
        decide, `mouse`/`key`/`osascript`, then `screenshot` again to confirm — never assume an action landed.
        Coordinates: `screenshot` at the default scale 1.0 returns one pixel per display point, and `mouse` \
        takes display points, so image pixel (x,y) is the click target. To read small text (menu bar, dialogs) \
        pass `region: {x,y,width,height}` with `scale: 2`; the crop's pixel (px,py) is point \
        (region.x + px/2, region.y + py/2). Prefer `osascript` over pixel-hunting for scriptable apps \
        (activate, quit, window titles, Safari URLs). If `osascript` times out, a permission dialog is \
        probably showing: screenshot it and click Allow. `exec` is a plain `zsh -f` shell as the desktop user \
        (add `/opt/homebrew/bin` to PATH via `env` if needed) and is the right tool for files and commands; \
        for long jobs (builds) that outlive one request use `exec_start` then `exec_poll`/`exec_cancel`. \
        Call `sys_info` when unsure which permissions or displays exist. If `ui_snapshot` is available, \
        use it for native apps: it returns the window's accessibility tree (roles, titles, values, frames \
        in the same display points `mouse` takes), cheaper and more exact than reading a screenshot; fall \
        back to `screenshot` for custom-drawn content. To act on a node, call `ui_action` with its \
        `snapshot_id`, `ref` and `action` (press, set_value, focus, …): no pointer movement, no focus \
        stealing; then take a new `ui_snapshot` to confirm. Use `mouse` for drags and custom-drawn \
        content.\(opts.upstreams.isEmpty && !browserServed ? "" : """
         A browser is available through the `browser_*` tools (Playwright, a real window on this Mac's \
        desktop): prefer `browser_navigate` + `browser_snapshot` (accessibility tree as text) to read a \
        page, and `browser_click` / `browser_type` / `browser_fill_form` to act — they are exact and need \
        no screenshots. Fall back to `screenshot` only for things outside the browser.
        """)
        """,
    tools: ToolCatalog.local(agentVersion: version, browser: { await browserRouter.report() }),
    upstreams: opts.upstreams.filter { $0.0 != "browser" }.map { UpstreamMCP(name: $0.0, url: $0.1, log: log) },
    browser: browserRouter
)
/// Every `desktop` → `observe` mapping is recorded here as well as in the log (#59).
let auditLog = FileAuditLog(url: StatePaths.auditURL(stateDirectory: opts.stateDirectory), log: log)
let attachManager: AttachManager? = opts.attach
    ? makeAttachManager(options: serveOptions, server: server,
                        ownerGate: LocalAuthOwnerGate(),
                        notifier: UserNotificationGrantNotifier(log: log),
                        store: opts.persistGrants ? FileGrantStore(url: StatePaths.grantsURL(stateDirectory: opts.stateDirectory, home: firstRunHome),
                                                                     log: log) : nil,
                        audit: auditLog,
                        log: log)
    : nil
// Debug builds only: the process tests set an environment variable so a test-launched binary never touches Tailscale.
#if DEBUG
let tailnetDisabledForTests = ProcessInfo.processInfo.environment["OAB_COMPUTER_NO_DIRECT_BIND"] != nil
#else
let tailnetDisabledForTests = false
#endif
let expandedTokenFile = opts.tokenFile.map { ($0 as NSString).expandingTildeInPath }
let tokenMonitor = expandedTokenFile.map { TokenFileMonitor(path: $0) }
let liveTokenProvider = LiveTokenProvider(monitor: tokenMonitor, fallback: opts.token)
/// `connect-room` (#330): on only when `<state>/connect-room.json` exists. A bad file is logged and leaves the action off.
let connectRoomManager: ConnectRoomManager? = {
    let configURL = StatePaths.connectRoomConfigURL(stateDirectory: opts.stateDirectory, home: firstRunHome ?? FirstRunSetup.homeDirectory())
    guard FileManager.default.fileExists(atPath: configURL.path) else { return nil }
    do {
        let cfg = try ConnectRoomConfig.load(from: configURL)
        log("connect-room: enabled for \(cfg.clients.count) pre-provisioned room client(s)")
        return ConnectRoomManager(config: cfg,
                                  stateURL: StatePaths.connectRoomStateURL(stateDirectory: opts.stateDirectory, home: firstRunHome ?? FirstRunSetup.homeDirectory()),
                                  log: log)
    } catch {
        log("connect-room: disabled, \(error)")
        return nil
    }
}()
let endpoint = MCPHTTPEndpoint(path: opts.path, server: server, auth: auth, attach: attachManager,
                               connectRoom: connectRoomManager,
                               tokenFile: expandedTokenFile, tokenMonitor: tokenMonitor, log: log)

// Tailnet direct-bind (openabdev/openab-computer#288) is the sole network listener.
// If no tailnet address or CLI is available, no network listener is started (no loopback fallback).
nonisolated(unsafe) var directBindRenewal: DirectBindRenewal? = nil
nonisolated(unsafe) var resolvedDirectBindURL: String? = nil
if !tailnetDisabledForTests {
    if !DirectBindCertificate.isSupported {
        log("direct-bind: needs macOS 15 or later; no network listener started")
    } else if let cli = FirstRunSetup.tailscaleCandidates().first {
        let whoisCache = DirectBindWhoIsCache(cli: cli, runner: FirstRunSetup.systemTailscaleCommandRunner)
        let audit = DirectBindAudit(allowLogins: opts.allowLogins, auditLog: auditLog, log: log)
        var initialAllowedHosts: Set<String> = []
        if let pub = opts.publicURL, let host = URL(string: pub)?.host?.lowercased() {
            initialAllowedHosts.insert(host)
        }
        let directListener = DirectBindListener(
            address: { try DirectBindCertificate.tailnetIPv4(cli: cli, runner: FirstRunSetup.systemTailscaleCommandRunner) },
            port: opts.directBindPort, endpoint: endpoint, log: log,
            identify: { ip in await whoisCache.lookup(ip: ip) },
            whois: { ip, port, req, auth, id in audit.record(peerIP: ip, peerPort: port, request: req, auth: auth, identity: id) },
            onAuditDrop: { audit.recordDrop(dropped: $0) },
            allowedHosts: initialAllowedHosts,
            allowLoopbackHosts: false)
        let directPort = opts.directBindPort
        let mcpPath = opts.path
        directBindRenewal = DirectBindRenewal(cli: cli, runner: FirstRunSetup.systemTailscaleCommandRunner,
                                              directory: StatePaths.directBindDirectory(stateDirectory: opts.stateDirectory),
                                              cliStaging: DirectBindCertificate.cliStagingDirectory(), log: log,
                                              onIdentity: { directListener.install(identity: $0) },
                                              onIdentityChain: { directListener.install($0) },
                                              onFQDN: { fqdn in
                                                  directListener.setAllowedHosts([fqdn.lowercased()])
                                                  let url = "https://\(fqdn):\(directPort)\(mcpPath)"
                                                  DispatchQueue.main.async {
                                                      MainActor.assumeIsolated {
                                                          resolvedDirectBindURL = url
                                                          statusItem?.directBindURL = url
                                                      }
                                                  }
                                              },
                                              onTick: { directListener.tick() })
        directBindRenewal?.start()
    } else {
        log("direct-bind: no tailscale CLI found; no network listener started")
    }
}
let startupPermissions = PermissionProbe.current()
log("oab-computer \(version) starting in tailnet direct-bind mode on port \(opts.directBindPort)\(opts.path) " +
    "auth=[logins:\(opts.allowLogins.sorted().joined(separator: ",")) token:\(opts.token != nil)] " +
    "attach=\(opts.attach) upstreams=[\(opts.upstreams.map { $0.0 }.joined(separator: ","))] " +
    "screen_recording=\(startupPermissions.screenRecording.isGranted) " +
    "accessibility=\(startupPermissions.accessibility.isGranted) " +
    "full_disk_access=\(startupPermissions.fullDiskAccess.isGranted)")
for line in firstRunLines { log(line) }
if !opts.upstreams.contains(where: { $0.0 == "browser" }) {
    // Leftovers of an install that was killed halfway: staging directories, an orphaned version
    // directory, a dead lock. Touches nothing else.
    playwrightInstaller.sweepStaging()
}
if let attachManager {
    Task {
        let n = await attachManager.resume()
        if n > 0 { log("resumed \(n) reverse-attach grant(s) from the previous run") }
    }
    // Retire ended and expired grants and owner rows without waiting for an HTTP request.
    Task {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            await attachManager.sweep()
        }
    }
}

// The switchboard supervisor owns the config files and the one live dialer. Saved files
// win over flags (SwitchboardStartup); the menu bar edits the saved files.
let switchboardStore = SwitchboardConfigStore(
    directory: firstRunHome.map { URL(fileURLWithPath: FirstRunSetup.configDirectory(home: $0)) }
        ?? SwitchboardConfigStore.defaultDirectory)
let switchboardAllowSecure = opts.switchboardAllowSecureSetValue
// The secret file named by the flags, readable or not. Saved files apply only when the
// flags name the installer's file, or when this is a menu bar process with no flags.
let switchboardFlagFile: URL? = opts.switchboardSecretFile.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
let switchboardSavedApply = SwitchboardStartup.savedFilesApply(
    flagSecretFile: switchboardFlagFile, menuBar: opts.menuBar, store: switchboardStore)
let switchboardSaved: SwitchboardConfigStore.Loaded = switchboardSavedApply ? switchboardStore.inspect() : .absent
let switchboardStartup = SwitchboardStartup.resolve(
    saved: switchboardSaved.config,
    flags: switchboardTarget.map {
        SwitchboardConfig(url: $0.url, secret: $0.secret, profile: opts.switchboardProfile,
                          requestedProfile: opts.switchboardRequestedProfile,
                          profileWarning: opts.switchboardRequestedProfile == nil ? nil : ToolProfile.retiredWarning)
    },
    flagsGiven: opts.switchboard != nil,
    unsealed: switchboardSaved.unsealed)
if let warning = switchboardStartup.warning { log(warning) }
// The profile mapping is logged and audited for whichever source won (#59).
if let cfg = switchboardStartup.config, let warning = cfg.profileWarning {
    log("switchboard: \(warning)")
    auditLog.append(ProfileAudit.mapped(source: switchboardStartup.mode == .saved ? "switchboard-saved" : "switchboard",
                                        requested: cfg.requestedProfile, profile: cfg.profile))
}
let switchboardSupervisor = SwitchboardSupervisor(
    store: switchboardStore,
    computer: Host.current().localizedName ?? "this Mac",
    managesSaved: switchboardSavedApply,
    factory: { cfg, onState in
        // The secret file is re-read on every dial: the installer's saved file when saved files
        // apply, otherwise the file the flags name.
        let secretFile = switchboardSavedApply ? switchboardStore.secretFile : (switchboardFlagFile ?? switchboardStore.secretFile)
        return Switchboard.client(url: cfg.url, secretFile: secretFile, secret: cfg.secret, profile: cfg.profile,
                                  server: server, allowSecureSetValue: switchboardAllowSecure,
                                  onStateChange: onState, log: log)
    },
    log: log)
if let cfg = switchboardStartup.config {
    log("switchboard: \(switchboardStartup.mode == .saved ? "saved" : "flagged") config, profile \(cfg.profile.rawValue)" +
        (cfg.requestedProfile != cfg.profile.rawValue ? " (requested \(cfg.requestedProfile))" : "") +
        (cfg.profile.allows("ui_action")
            ? " secure_set_value=\(switchboardAllowSecure ? "allowed" : "refused")" : ""))
}
Task {
    await switchboardSupervisor.applyStartup(switchboardStartup)
    if let cfg = switchboardStartup.config { await switchboardSupervisor.start(cfg) }
}

signal(SIGPIPE, SIG_IGN)
// Menu Quit ends in exit(), which runs this: the managed browser child's process group is stopped.
atexit { ManagedChildRegistry.shared.terminateAllSync() }
let stopSources = ShutdownSignals.install { sig in
    log("signal \(sig), exiting"); ManagedChildRegistry.shared.terminateAllSync(); exit(0)
}

if opts.menuBar {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)     // no Dock icon, no main menu; status item only
    let logPath = FirstRunSetup.logPath(home: firstRunHome ?? NSHomeDirectory())
    // The managed Playwright's install, update, removal and sign-in. With an operator-supplied external Playwright the
    // installer still manages its own folder; the page shows a note that the external provider is used first (R5.1).
    let browserTools: BrowserToolsController? = MainActor.assumeIsolated {
        BrowserWizardWiring.makeController(
            upstreams: opts.upstreams, installer: playwrightInstaller, store: BrowserToolsStore(log: log),
            signIn: { name, args in try await playwrightBackend.call(name, arguments: args) }, log: log)
    }
    let publicURL = opts.publicURL ?? ""
    // No Retry with an external provider: there is no managed child to restart.
    var browserRetry: (@Sendable () async -> Void)?
    if !browserServedExternally { let h = managedRetryHandle; browserRetry = { await h.retry() } }
    let retryAction = browserRetry
    statusItem = MainActor.assumeIsolated {
        let migrationNotesStore = MigrationNotesStore(
            url: StatePaths.migrationNotesURL(stateDirectory: opts.stateDirectory),
            log: log)
        let ctrl = StatusItemController(version: version, url: publicURL, logPath: logPath, token: opts.token,
                                        tokenProvider: { liveTokenProvider.currentToken(log: log) },
                                        attach: attachManager, switchboard: switchboardSupervisor, notice: firstRunNotice,
                                        upstreams: opts.upstreams.map { NetworkUpstream(name: $0.0, url: $0.1) },
                                        attachEnabled: opts.attach, browserReport: { await browserRouter.report() },
                                        browserTools: browserTools,
                                        browserRetry: retryAction,
                                        migrationNotesStore: migrationNotesStore)
        ctrl.directBindURL = resolvedDirectBindURL
        return ctrl
    }
    MainActor.assumeIsolated { statusItem?.refreshBrowserState() }
    Task {
        await switchboardSupervisor.setOnChange { s in
            DispatchQueue.main.async { MainActor.assumeIsolated { statusItem?.switchboardStatus = s } }
        }
    }
    DispatchQueue.main.async {
        MainActor.assumeIsolated {
            statusItem?.showPermissionSetupIfNeeded()
            statusItem?.showMigrationNotesIfPending()
        }
    }
    app.run()
} else {
    RunLoop.main.run()
}
