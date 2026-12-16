import AppKit
import Darwin
import Foundation

/// Supported browsers for Tier A (Apple Events) automation (R5.2).
public enum AppleEventsBrowser: String, Sendable, CaseIterable, Codable, Equatable {
    case chrome
    case safari

    public var bundleIdentifier: String {
        switch self {
        case .chrome: return "com.google.Chrome"
        case .safari: return "com.apple.Safari"
        }
    }

    public var displayName: String {
        switch self {
        case .chrome: return "Google Chrome"
        case .safari: return "Safari"
        }
    }
}

/// Persisted or probed readiness state for a single Apple Events browser (R5.3).
public enum AppleEventsProbeState: Equatable, Sendable {
    case needsAutomation
    case notRunning
    case automationDenied
    case jsDisabled(String?)
    case noWindow
    case blockedByDialog
    case probeFailed(String)
    case ready

    public var stateName: String {
        switch self {
        case .needsAutomation: return "needsAutomation"
        case .notRunning: return "notRunning"
        case .automationDenied: return "automationDenied"
        case .jsDisabled: return "jsDisabled"
        case .noWindow: return "noWindow"
        case .blockedByDialog: return "blockedByDialog"
        case .probeFailed: return "probeFailed"
        case .ready: return "ready"
        }
    }
}

/// Action kind executed by `AppleEventsScriptRunner`.
public enum AppleEventsAction: Equatable, Sendable {
    case executeJS(javascript: String, windowId: Int?, tabId: Int?)
    case listTabs
    case newTab(url: String?)
    case closeTab(windowId: Int?, tabId: Int?)
    case selectTab(index: Int)
    case setWindowBounds(width: Int, height: Int)
    case pressKey(key: String)
}

/// Request sent to an `AppleEventsScriptRunner`.
public struct AppleEventsScriptRequest: Equatable, Sendable {
    public let browser: AppleEventsBrowser
    public let action: AppleEventsAction
    public let timeoutSeconds: TimeInterval

    public init(browser: AppleEventsBrowser, action: AppleEventsAction, timeoutSeconds: TimeInterval = 10) {
        self.browser = browser
        self.action = action
        self.timeoutSeconds = timeoutSeconds
    }
}

/// Fixed error classes from `AppleEventsScriptRunner` (never raw stderr or page text).
public enum AppleEventsRunnerError: Error, Equatable, Sendable {
    case notRunning
    case automationDenied
    case jsDisabled
    case noWindow
    case blockedByDialog
    case outputLimitExceeded
    case scriptError(String)
}

/// Protocol behind Tier A execution so unit tests can inject a fake script runner (R4.1).
public protocol AppleEventsScriptRunner: Sendable {
    func isRunning(_ browser: AppleEventsBrowser) -> Bool
    func run(_ request: AppleEventsScriptRequest) async throws -> String
}

/// Production `/usr/bin/osascript` runner (R4.1–R4.6).
///
/// Uses compiled-in AppleScript templates with no caller bytes, writes JS payloads to a 0600
/// temp file under `~/Library/Application Support/oab-computer/run/ae/` (`O_CREAT | O_EXCL | O_NOFOLLOW`),
/// and runs `/usr/bin/osascript` with a minimal allow-list environment and 1 MiB stdout cap.
public final class OSAScriptRunner: AppleEventsScriptRunner, @unchecked Sendable {
    public static let maxStdoutBytes = 1024 * 1024 // 1 MiB (R4.6)
    public static let maxStderrBytes = 1024 * 1024 // 1 MiB
    public static let staleTempAge: TimeInterval = 10 * 60 // 10 min (R4.5)

    private let runDirectory: URL
    private let log: @Sendable (String) -> Void

    public init(runDirectory: URL? = nil, log: @escaping @Sendable (String) -> Void = { _ in }) {
        let base = runDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("oab-computer/run/ae", isDirectory: true)
        self.runDirectory = base
        self.log = log
        Self.prepareRunDirectory(base)
        Self.sweepStaleFiles(in: base, olderThan: Self.staleTempAge)
    }

    public func isRunning(_ browser: AppleEventsBrowser) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: browser.bundleIdentifier).isEmpty
    }

    public func run(_ request: AppleEventsScriptRequest) async throws -> String {
        guard isRunning(request.browser) else {
            throw AppleEventsRunnerError.notRunning
        }

        let script: String
        var payloadFileURL: URL?

        switch request.action {
        case .executeJS(let javascript, let windowId, let tabId):
            let fileURL = try writePayloadFile(javascript)
            payloadFileURL = fileURL
            script = Self.executeJSScript(
                browser: request.browser,
                payloadPath: fileURL.path,
                windowId: windowId,
                tabId: tabId
            )
        case .listTabs:
            script = Self.listTabsScript(browser: request.browser)
        case .newTab(let url):
            let safeURL = url ?? "about:blank"
            let fileURL = try writePayloadFile(safeURL)
            payloadFileURL = fileURL
            script = Self.newTabScript(browser: request.browser, payloadPath: fileURL.path)
        case .closeTab(let windowId, let tabId):
            script = Self.closeTabScript(browser: request.browser, windowId: windowId, tabId: tabId)
        case .selectTab(let index):
            script = Self.selectTabScript(browser: request.browser, index: index)
        case .setWindowBounds(let width, let height):
            script = Self.resizeScript(browser: request.browser, width: width, height: height)
        case .pressKey(let key):
            let fileURL = try writePayloadFile(key)
            payloadFileURL = fileURL
            script = Self.pressKeyScript(browser: request.browser, payloadPath: fileURL.path)
        }

        defer {
            if let fileURL = payloadFileURL {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }

        return try await executeOSAScript(script, timeout: request.timeoutSeconds)
    }

    // MARK: - Temp file hygiene (R4.5)

    private static func prepareRunDirectory(_ dir: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = dir
        try? mutable.setResourceValues(values)
    }

    private static func sweepStaleFiles(in dir: URL, olderThan age: TimeInterval) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-age)
        for item in items {
            if let vals = try? item.resourceValues(forKeys: [.contentModificationDateKey]),
               let mod = vals.contentModificationDate,
               mod < cutoff {
                try? fm.removeItem(at: item)
            }
        }
    }

    private func writePayloadFile(_ content: String) throws -> URL {
        Self.prepareRunDirectory(runDirectory)
        let name = "ae-\(UUID().uuidString).txt"
        let url = runDirectory.appendingPathComponent(name)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw AppleEventsRunnerError.scriptError("temp_file_create_failed")
        }
        defer { close(fd) }
        let data = Data(content.utf8)
        let written = data.withUnsafeBytes { buf -> Int in
            guard let base = buf.baseAddress else { return 0 }
            var total = 0
            while total < buf.count {
                let n = write(fd, base.advanced(by: total), buf.count - total)
                if n <= 0 { return -1 }
                total += n
            }
            return total
        }
        guard written == data.count else {
            try? FileManager.default.removeItem(at: url)
            throw AppleEventsRunnerError.scriptError("temp_file_write_failed")
        }
        return url
    }

    // MARK: - Process execution (R4.2, R4.6)

    private func executeOSAScript(_ script: String, timeout: TimeInterval) async throws -> String {
        try await Self.executeProcess(
            executableURL: URL(fileURLWithPath: "/usr/bin/osascript"),
            arguments: ["-"],
            script: script,
            timeout: timeout
        )
    }

    internal static func executeProcess(
        executableURL: URL,
        arguments: [String],
        script: String?,
        timeout: TimeInterval
    ) async throws -> String {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments

        // Minimal allow-list environment; no bearer tokens or cloud secrets (R4.2).
        let env = ProcessInfo.processInfo.environment
        var minimalEnv: [String: String] = ["PATH": "/usr/bin:/bin"]
        if let home = env["HOME"] { minimalEnv["HOME"] = home }
        if let tmp = env["TMPDIR"] { minimalEnv["TMPDIR"] = tmp }
        if let lang = env["LANG"] { minimalEnv["LANG"] = lang }
        process.environment = minimalEnv

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw AppleEventsRunnerError.scriptError("osascript_launch_failed")
        }

        if let script, let scriptData = script.data(using: .utf8) {
            stdinPipe.fileHandleForWriting.write(scriptData)
        }
        try? stdinPipe.fileHandleForWriting.close()

        let cappedTimeout = min(max(timeout, 0.5), 120.0)
        final class StreamState: @unchecked Sendable {
            private let lock = NSLock()
            private var finished = false
            private var exceeded = false
            var outData = Data()
            var errData = Data()

            func tryFinish() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if finished { return false }
                finished = true
                return true
            }

            func markExceeded() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                let first = !exceeded
                exceeded = true
                return first
            }

            var didExceed: Bool {
                lock.lock()
                defer { lock.unlock() }
                return exceeded
            }
        }

        return try await withCheckedThrowingContinuation { cont in
            let state = StreamState()

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            timer.schedule(deadline: .now() + cappedTimeout)
            timer.setEventHandler {
                if state.tryFinish() {
                    process.terminate()
                    cont.resume(throwing: AppleEventsRunnerError.blockedByDialog)
                }
            }
            timer.resume()

            let readQueue = DispatchQueue.global(qos: .userInitiated)
            let group = DispatchGroup()

            let onExceed: @Sendable () -> Void = {
                if state.markExceeded() {
                    process.terminate()
                }
            }

            group.enter()
            readQueue.async {
                state.outData = Self.readBounded(from: stdoutPipe.fileHandleForReading, maxBytes: Self.maxStdoutBytes, onExceed: onExceed)
                group.leave()
            }

            group.enter()
            readQueue.async {
                state.errData = Self.readBounded(from: stderrPipe.fileHandleForReading, maxBytes: Self.maxStderrBytes, onExceed: onExceed)
                group.leave()
            }

            group.notify(queue: readQueue) {
                process.waitUntilExit()
                timer.cancel()

                guard state.tryFinish() else { return }

                if state.didExceed {
                    cont.resume(throwing: AppleEventsRunnerError.outputLimitExceeded)
                    return
                }

                let outData = state.outData
                let errData = state.errData

                if process.terminationStatus != 0 {
                    let errStr = String(data: errData, encoding: .utf8) ?? ""
                    cont.resume(throwing: Self.mapOSAScriptError(errStr))
                    return
                }

                let stdoutStr = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                cont.resume(returning: stdoutStr)
            }
        }
    }

    private static func readBounded(
        from handle: FileHandle,
        maxBytes: Int,
        onExceed: @Sendable () -> Void
    ) -> Data {
        var data = Data()
        while true {
            let chunk = handle.readData(ofLength: 65536)
            if chunk.isEmpty { break }
            data.append(chunk)
            if data.count > maxBytes {
                onExceed()
                break
            }
        }
        return data
    }

    static func mapOSAScriptError(_ stderr: String) -> AppleEventsRunnerError {
        let lower = stderr.lowercased()
        if stderr.contains("-1743") || lower.contains("not authorized to send apple events") || lower.contains("not permitted") {
            return .automationDenied
        }
        if lower.contains("turned off") || lower.contains("allow javascript from apple events") {
            return .jsDisabled
        }
        if lower.contains("application isn’t running") || lower.contains("application isn't running") || lower.contains("not running") || stderr.contains("-600") {
            return .notRunning
        }
        if lower.contains("can’t get window") || lower.contains("can't get window") || lower.contains("can’t get tab") || lower.contains("can't get tab") || lower.contains("invalid index") || stderr.contains("-1728") || stderr.contains("-1719") {
            return .noWindow
        }
        return .scriptError("osascript_error")
    }

    // MARK: - Static AppleScript templates (R4.3, zero caller bytes)

    private static func executeJSScript(browser: AppleEventsBrowser, payloadPath: String, windowId: Int?, tabId: Int?) -> String {
        let quotedPath = appleScriptStringLiteral(payloadPath)
        switch browser {
        case .chrome:
            let target = (windowId != nil && tabId != nil)
                ? "tell (first tab of (first window whose id is \(windowId!)) whose id is \(tabId!)) to set jsResult to execute javascript jsCode"
                : "tell active tab of front window to set jsResult to execute javascript jsCode"
            return """
            if application id "com.google.Chrome" is not running then error "not running" number -600
            set jsCode to read POSIX file \(quotedPath) as «class utf8»
            tell application id "com.google.Chrome"
                if (count of windows) is 0 then error "no window" number -1728
                \(target)
            end tell
            return jsResult
            """
        case .safari:
            return """
            if application id "com.apple.Safari" is not running then error "not running" number -600
            set jsCode to read POSIX file \(quotedPath) as «class utf8»
            tell application id "com.apple.Safari"
                if (count of windows) is 0 then error "no window" number -1728
                set jsResult to do JavaScript jsCode in current tab of front window
            end tell
            return jsResult
            """
        }
    }

    private static func listTabsScript(browser: AppleEventsBrowser) -> String {
        switch browser {
        case .chrome:
            return """
            if application id "com.google.Chrome" is not running then error "not running" number -600
            tell application id "com.google.Chrome"
                if (count of windows) is 0 then return "[]"
                set w to front window
                set activeIdx to active tab index of w
                set outList to {}
                set i to 0
                repeat with t in tabs of w
                    set tTitle to title of t
                    set tURL to URL of t
                    set end of outList to ((i as text) & "\\t" & ((i + 1) = activeIdx) as text) & "\\t" & tTitle & "\\t" & tURL
                    set i to i + 1
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outList as text
            end tell
            """
        case .safari:
            return """
            if application id "com.apple.Safari" is not running then error "not running" number -600
            tell application id "com.apple.Safari"
                if (count of windows) is 0 then return ""
                set w to front window
                set curTab to current tab of w
                set outList to {}
                set i to 0
                repeat with t in tabs of w
                    set isCur to (index of t is equal to index of curTab)
                    set tTitle to name of t
                    set tURL to URL of t
                    set end of outList to ((i as text) & "\\t" & (isCur as text) & "\\t" & tTitle & "\\t" & tURL)
                    set i to i + 1
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outList as text
            end tell
            """
        }
    }

    private static func newTabScript(browser: AppleEventsBrowser, payloadPath: String) -> String {
        let quotedPath = appleScriptStringLiteral(payloadPath)
        switch browser {
        case .chrome:
            return """
            if application id "com.google.Chrome" is not running then error "not running" number -600
            set targetURL to read POSIX file \(quotedPath) as «class utf8»
            tell application id "com.google.Chrome"
                if (count of windows) is 0 then
                    make new window
                end if
                tell front window
                    set newTab to make new tab with properties {URL:targetURL}
                end tell
            end tell
            """
        case .safari:
            return """
            if application id "com.apple.Safari" is not running then error "not running" number -600
            set targetURL to read POSIX file \(quotedPath) as «class utf8»
            tell application id "com.apple.Safari"
                if (count of windows) is 0 then
                    make new document with properties {URL:targetURL}
                else
                    tell front window
                        set newTab to make new tab with properties {URL:targetURL}
                        set current tab to newTab
                    end tell
                end if
            end tell
            """
        }
    }

    private static func closeTabScript(browser: AppleEventsBrowser, windowId: Int?, tabId: Int?) -> String {
        switch browser {
        case .chrome:
            return """
            if application id "com.google.Chrome" is not running then error "not running" number -600
            tell application id "com.google.Chrome"
                if (count of windows) is 0 then error "no window" number -1728
                close active tab of front window
            end tell
            """
        case .safari:
            return """
            if application id "com.apple.Safari" is not running then error "not running" number -600
            tell application id "com.apple.Safari"
                if (count of windows) is 0 then error "no window" number -1728
                close current tab of front window
            end tell
            """
        }
    }

    private static func selectTabScript(browser: AppleEventsBrowser, index: Int) -> String {
        let oneBased = max(1, index + 1)
        switch browser {
        case .chrome:
            return """
            if application id "com.google.Chrome" is not running then error "not running" number -600
            tell application id "com.google.Chrome"
                if (count of windows) is 0 then error "no window" number -1728
                set active tab index of front window to \(oneBased)
            end tell
            """
        case .safari:
            return """
            if application id "com.apple.Safari" is not running then error "not running" number -600
            tell application id "com.apple.Safari"
                if (count of windows) is 0 then error "no window" number -1728
                set current tab of front window to tab \(oneBased) of front window
            end tell
            """
        }
    }

    private static func resizeScript(browser: AppleEventsBrowser, width: Int, height: Int) -> String {
        let w = max(100, min(width, 10000))
        let h = max(100, min(height, 10000))
        switch browser {
        case .chrome:
            return """
            if application id "com.google.Chrome" is not running then error "not running" number -600
            tell application id "com.google.Chrome"
                if (count of windows) is 0 then error "no window" number -1728
                set b to bounds of front window
                set bounds of front window to {item 1 of b, item 2 of b, (item 1 of b) + \(w), (item 2 of b) + \(h)}
            end tell
            """
        case .safari:
            return """
            if application id "com.apple.Safari" is not running then error "not running" number -600
            tell application id "com.apple.Safari"
                if (count of windows) is 0 then error "no window" number -1728
                set b to bounds of front window
                set bounds of front window to {item 1 of b, item 2 of b, (item 1 of b) + \(w), (item 2 of b) + \(h)}
            end tell
            """
        }
    }

    private static func pressKeyScript(browser: AppleEventsBrowser, payloadPath: String) -> String {
        let quotedPath = appleScriptStringLiteral(payloadPath)
        return """
        if application id "\(browser.bundleIdentifier)" is not running then error "not running" number -600
        set keyName to read POSIX file \(quotedPath) as «class utf8»
        tell application id "\(browser.bundleIdentifier)" to activate
        tell application "System Events"
            keystroke keyName
        end tell
        """
    }

    private static func appleScriptStringLiteral(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}
