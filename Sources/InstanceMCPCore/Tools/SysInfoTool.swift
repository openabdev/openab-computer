import Foundation
import CoreGraphics
import ScreenCaptureKit
import SystemConfiguration

/// Cheap orientation call for a model that just connected: what machine is this, what
/// can I see, which permissions are missing. No side effects.
public struct SysInfoTool: Tool {
    public let name = "sys_info"
    public let description = """
        Describe this Mac: hostname, macOS version, hardware, logged-in GUI user, displays, \
        Tailscale addresses, and which TCC permissions (Screen Recording, Accessibility, Full Disk \
        Access) the agent currently holds. Call this first to learn what the other tools can do here.
        """
    public let inputSchema: JSONValue = ["type": "object", "properties": [:]]

    public let agentVersion: String
    /// Browser tier state (R1.6). Non-sensitive: states, fixed classes and a managed/external mode,
    /// never a URL, tab title or page text, so `sys_info` can stay visible to `observe`.
    public let browser: (@Sendable () async -> BrowserReport)?
    /// Resolves the active Aqua console user; defaults to SystemConfiguration's dynamic store.
    let consoleUserProvider: @Sendable () -> String?

    public static let schemaVersion = 1

    public enum CapabilityStatus: String, Sendable {
        case ok
        case no
        case unknown
    }

    public struct CapabilityEntry: Sendable, Equatable {
        public let status: CapabilityStatus
        public let probed: Bool
        public let evidence: String

        public var json: JSONValue {
            [
                "status": .string(status.rawValue),
                "probed": .bool(probed),
                "evidence": .string(evidence),
            ]
        }
    }
    public init(agentVersion: String,
                browser: (@Sendable () async -> BrowserReport)? = nil) {
        self.init(agentVersion: agentVersion,
                  browser: browser,
                  consoleUserProvider: { SysInfoTool.dynamicStoreConsoleUser() })
    }

    init(agentVersion: String,
         browser: (@Sendable () async -> BrowserReport)? = nil,
         consoleUserProvider: @escaping @Sendable () -> String?) {
        self.agentVersion = agentVersion
        self.browser = browser
        self.consoleUserProvider = consoleUserProvider
    }

    public func call(arguments: JSONValue) async throws -> ToolResult {
        let pi = ProcessInfo.processInfo
        let os = pi.operatingSystemVersion
        let host = Host.current().localizedName ?? pi.hostName

        var hw: [String: JSONValue] = [:]
        hw["model"] = .string(sysctlString("hw.model") ?? "?")
        hw["chip"] = .string(sysctlString("machdep.cpu.brand_string") ?? "?")
        hw["cores"] = .number(Double(pi.activeProcessorCount))
        hw["memory_gb"] = .number((Double(pi.physicalMemory) / 1_073_741_824).rounded())

        // Displays (CoreGraphics; works without Screen Recording).
        var ids = [CGDirectDisplayID](repeating: 0, count: 16); var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        let displays: [JSONValue] = ids.prefix(Int(count)).map { id in
            let b = CGDisplayBounds(id)
            let mode = CGDisplayCopyDisplayMode(id)
            return [
                "id": .number(Double(id)),
                "main": .bool(id == CGMainDisplayID()),
                "origin": ["x": .number(b.origin.x), "y": .number(b.origin.y)],
                "points": ["width": .number(b.width), "height": .number(b.height)],
                "pixels": ["width": .number(Double(mode?.pixelWidth ?? 0)), "height": .number(Double(mode?.pixelHeight ?? 0))],
            ]
        }

        // TCC. Public non-prompting checks for screen/AX; FDA is an actual
        // open+close of a protected database (no content read).
        let permissions = PermissionProbe.current()
        let screenRecording = permissions.screenRecording.isGranted
        let accessibility = permissions.accessibility.isGranted
        let fullDiskAccess = permissions.fullDiskAccess.isGranted
        let fullDiskAccessState: String
        switch permissions.fullDiskAccess {
        case .granted: fullDiskAccessState = "granted"
        case .denied: fullDiskAccessState = "denied"
        case .unknown: fullDiskAccessState = "unknown"
        }

        let console = Self.normalizedConsoleUser(consoleUserProvider())
        let inGUISession = Self.isInGUISession(consoleUser: console, currentUser: NSUserName())
        let tail = tailnetAddresses()

        let browserReport = await browser?()
        let arch = sysctlString("hw.machine") ?? Self.compileTimeArch
        let loadAverages = Self.loadAverages()
        let loadJSON: JSONValue = loadAverages.map {
            ["load1": .number($0.load1), "load5": .number($0.load5), "load15": .number($0.load15)]
        } ?? .null
        let capabilities = Self.buildCapabilities(
            screenRecording: screenRecording,
            displayCount: displays.count,
            accessibility: accessibility,
            shellExecutable: FileManager.default.isExecutableFile(atPath: "/bin/zsh"),
            consoleUser: console,
            inGUISession: inGUISession,
            browserReport: browserReport,
            hasLoad: loadAverages != nil
        )

        var structured: JSONValue = [
            "schema_version": .number(Double(Self.schemaVersion)),
            "agent": ["name": "oab-computer", "version": .string(agentVersion), "pid": .number(Double(pi.processIdentifier))],
            "host": .string(host),
            "os": .string("macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"),
            "arch": .string(arch),
            "hardware": .object(hw),
            "load": loadJSON,
            "capabilities": .object(capabilities.mapValues(\.json)),
            "user": .string(NSUserName()),
            "console_user": .string(console ?? "none"),
            "gui_session": .bool(inGUISession),
            "displays": .array(displays),
            "tailscale_ips": .array(tail.map { .string($0) }),
            "permissions": [
                "screen_recording": .bool(screenRecording),
                "accessibility": .bool(accessibility),
                "full_disk_access": .bool(fullDiskAccess),
                "full_disk_access_state": .string(fullDiskAccessState),
            ],
            "uptime_secs": .number(pi.systemUptime.rounded()),
        ]

        if let browserReport, var o = structured.objectValue {
            o["browser"] = browserReport.json
            structured = .object(o)
        }

        var lines: [String] = []
        lines.append("\(host) — macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion), \(hw["model"]?.stringValue ?? "?"), \(hw["chip"]?.stringValue ?? "?"), \(Int(hw["memory_gb"]?.doubleValue ?? 0)) GB")
        lines.append("user \(NSUserName()); console user \(console ?? "none")\(inGUISession ? " (agent is in the GUI session)" : " (agent NOT in GUI session — screenshot/input will fail)")")
        lines.append("displays: " + displays.map { d in
            "\(Int(d["points"]?["width"]?.doubleValue ?? 0))×\(Int(d["points"]?["height"]?.doubleValue ?? 0))pt\(d["main"]?.boolValue == true ? " (main)" : "")"
        }.joined(separator: ", "))
        lines.append("tailscale: \(tail.isEmpty ? "none" : tail.joined(separator: ", "))")
        lines.append("permissions: screen_recording=\(screenRecording) accessibility=\(accessibility) full_disk_access=\(fullDiskAccessState)")
        if !screenRecording { lines.append("→ screenshot will fail until Screen Recording is granted to OpenAB Computer (oab-computer)") }
        if !accessibility { lines.append("→ mouse/key/ui_snapshot/ui_action will fail until Accessibility is granted to OpenAB Computer (oab-computer)") }
        if !fullDiskAccess { lines.append("→ protected Mail/Messages/Safari files will fail until Full Disk Access is granted to OpenAB Computer (oab-computer)") }
        if let browserReport { lines.append(browserReport.line) }
        lines.append("agent \(agentVersion)")
        return ToolResult(content: [.text(lines.joined(separator: "\n"))], structured: structured)
    }

    func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    static var compileTimeArch: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    static func loadAverages() -> (load1: Double, load5: Double, load15: Double)? {
        var avgs = [Double](repeating: 0, count: 3)
        guard getloadavg(&avgs, 3) == 3 else { return nil }
        return (avgs[0], avgs[1], avgs[2])
    }

    static func buildCapabilities(
        screenRecording: Bool,
        displayCount: Int,
        accessibility: Bool,
        shellExecutable: Bool,
        consoleUser: String?,
        inGUISession: Bool,
        browserReport: BrowserReport?,
        hasLoad: Bool
    ) -> [String: CapabilityEntry] {
        let screen: CapabilityEntry
        if !screenRecording {
            screen = CapabilityEntry(status: .no, probed: true, evidence: "cg_preflight_screen_capture_denied")
        } else if displayCount == 0 {
            screen = CapabilityEntry(status: .no, probed: true, evidence: "cg_active_displays_empty")
        } else {
            screen = CapabilityEntry(status: .ok, probed: true, evidence: "cg_preflight_screen_capture+cg_active_displays")
        }

        let input = CapabilityEntry(
            status: accessibility ? .ok : .no,
            probed: true,
            evidence: accessibility ? "ax_is_process_trusted" : "ax_is_process_trusted_denied"
        )

        let shell = CapabilityEntry(
            status: shellExecutable ? .ok : .no,
            probed: true,
            evidence: shellExecutable ? "zsh_executable" : "zsh_missing"
        )

        let gui: CapabilityEntry
        if inGUISession {
            gui = CapabilityEntry(status: .ok, probed: true, evidence: "aqua_console_user_match")
        } else if consoleUser != nil {
            gui = CapabilityEntry(status: .no, probed: true, evidence: "aqua_console_user_mismatch")
        } else {
            gui = CapabilityEntry(status: .unknown, probed: true, evidence: "aqua_console_user_absent")
        }

        let browser: CapabilityEntry
        if let report = browserReport {
            if let active = report.active {
                let activeProbed = report.backends.first(where: { $0.id == active })?.probed ?? false
                if activeProbed {
                    browser = CapabilityEntry(status: .ok, probed: true, evidence: "browser_router_ready")
                } else {
                    browser = CapabilityEntry(status: .unknown, probed: false, evidence: "browser_not_started")
                }
            } else if report.backends.isEmpty || report.backends.allSatisfy({ $0.errorClass == "not_checked" }) {
                browser = CapabilityEntry(status: .unknown, probed: false, evidence: "browser_router_not_checked")
            } else {
                let reason = report.backends
                    .first(where: { $0.errorClass != "not_checked" })?
                    .errorClass ?? "browser_router_unavailable"
                browser = CapabilityEntry(status: .no, probed: true, evidence: reason)
            }
        } else {
            browser = CapabilityEntry(status: .unknown, probed: false, evidence: "no_browser_router")
        }

        let load = CapabilityEntry(
            status: hasLoad ? .ok : .unknown,
            probed: true,
            evidence: hasLoad ? "bsd_getloadavg" : "bsd_getloadavg_failed"
        )

        return [
            "screen": screen,
            "input": input,
            "shell": shell,
            "gui": gui,
            "browser": browser,
            "load": load,
        ]
    }

    static let nonHumanConsoleUsers: Set<String> = ["", "root", "loginwindow", "_mbsetupuser"]

    static func normalizedConsoleUser(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    /// Reads the console user from SystemConfiguration's dynamic store rather than `/dev/console` ownership.
    static func dynamicStoreConsoleUser() -> String? {
        guard let cfName = SCDynamicStoreCopyConsoleUser(nil, nil, nil) else { return nil }
        return normalizedConsoleUser(cfName as String)
    }

    static func isHumanConsoleUser(_ user: String?) -> Bool {
        guard let user = normalizedConsoleUser(user) else { return false }
        return !nonHumanConsoleUsers.contains(user)
    }

    static func isInGUISession(consoleUser: String?, currentUser: String) -> Bool {
        guard let console = normalizedConsoleUser(consoleUser) else { return false }
        return isHumanConsoleUser(console) && console == currentUser
    }

    /// Interfaces with a CGNAT (100.64/10) v4 or fd7a:115c:a1e0::/48 v6 address — Tailscale's ranges.
    func tailnetAddresses() -> [String] {
        var out: [String] = []
        var ifap: UnsafeMutablePointer<ifaddrs>? = nil
        guard getifaddrs(&ifap) == 0, let first = ifap else { return [] }
        defer { freeifaddrs(ifap) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = p.pointee.ifa_addr else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let len = socklen_t(sa.pointee.sa_family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard sa.pointee.sa_family == AF_INET || sa.pointee.sa_family == AF_INET6 else { continue }
            guard getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let s = String(cString: host)
            if s.hasPrefix("100.") , let second = s.split(separator: ".").dropFirst().first, let n = Int(second), (64...127).contains(n) {
                out.append(s)
            } else if s.lowercased().hasPrefix("fd7a:115c:a1e0") {
                out.append(s.components(separatedBy: "%").first ?? s)
            }
        }
        return out
    }
}
