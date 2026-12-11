import Darwin
import Foundation
import XCTest
@testable import InstanceMCPCore

@_silgen_name("flock")
private func testFlock(_ fd: Int32, _ operation: Int32) -> Int32

final class FirstRunSetupTests: XCTestCase {
    private var home: String!

    override func setUpWithError() throws {
        home = (FileManager.default.temporaryDirectory
            .appendingPathComponent("first-run-\(UUID().uuidString)").path)
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: home)
    }

    private func mode(of path: String) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testNoArgumentsIsTheFirstRunLaunchAndFlagsAreNot() {
        XCTAssertTrue(FirstRunSetup.isNoFlagLaunch(arguments: []))
        XCTAssertTrue(FirstRunSetup.isNoFlagLaunch(arguments: ["-psn_0_12345"]))
        XCTAssertFalse(FirstRunSetup.isNoFlagLaunch(arguments: ["--menu-bar"]))
        XCTAssertFalse(FirstRunSetup.isNoFlagLaunch(arguments: ["--port", "8796"]))
        XCTAssertFalse(FirstRunSetup.isNoFlagLaunch(arguments: ["--token-file", "/tmp/t", "--menu-bar"]))
    }

    func testTokenPathIsTheAppTokenFileAndTheOldPathIsTheLegacyOne() {
        XCTAssertEqual(FirstRunSetup.tokenPath(home: "/Users/x"),
                       "/Users/x/.config/oab-computer/token")
        XCTAssertEqual(FirstRunSetup.legacyTokenPath(home: "/Users/x"),
                       "/Users/x/.config/oab-instance-mcp/token")
    }

    func testPortInUseIsDetectedWhileAnotherProcessListens() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        var listenerClosed = false
        defer {
            if !listenerClosed { close(listener) }
        }
        var on: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        XCTAssertEqual(inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr), 1)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(listen(listener, 1), 0)

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(listener, $0, &addrLen)
            }
        }
        XCTAssertEqual(gotName, 0)
        let port = UInt16(bigEndian: boundAddr.sin_port)
        XCTAssertGreaterThan(port, 0)

        XCTAssertTrue(FirstRunSetup.isPortInUse(host: "127.0.0.1", port: port), "a listening port is reported in use")
        XCTAssertTrue(FirstRunSetup.portInUseMessage(host: "127.0.0.1", port: port).contains("\(port)"))

        close(listener)
        listenerClosed = true
        XCTAssertFalse(FirstRunSetup.isPortInUse(host: "127.0.0.1", port: port), "a closed port is reported free")
    }

    // MARK: no-flag startup (the same `prepare` call main.swift makes)

    func testNoFlagStartupCreatesTokenWithMode600AndLaterStartupReusesIt() throws {
        let first = try FirstRunSetup.prepare(home: home, detectLogin: { _ in nil })
        XCTAssertEqual(first.tokenPath, FirstRunSetup.tokenPath(home: home))
        XCTAssertTrue(first.tokenCreated)
        XCTAssertEqual(try mode(of: first.tokenPath), 0o600)
        let stored = try String(contentsOfFile: first.tokenPath, encoding: .utf8)
        let token = stored.trimmingCharacters(in: .newlines)
        XCTAssertEqual(token.count, 64)
        XCTAssertTrue(token.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        XCTAssertEqual(stored, token + "\n", "same format as `openssl rand -hex 32` written by the installer")

        let second = try FirstRunSetup.prepare(home: home, detectLogin: { _ in nil })
        XCTAssertFalse(second.tokenCreated)
        XCTAssertEqual(try String(contentsOfFile: second.tokenPath, encoding: .utf8), stored,
                       "a later launch reuses the stored token")
        XCTAssertEqual(try mode(of: second.tokenPath), 0o600)
    }

    func testNoFlagStartupWithoutTailscaleLoginSaysSoAndStillStarts() throws {
        let plan = try FirstRunSetup.prepare(home: home, detectLogin: { _ in nil })
        XCTAssertNil(plan.allowLogin)
        XCTAssertEqual(plan.notice, FirstRunSetup.tokenOnlyNotice)
        XCTAssertTrue(plan.logLines.contains { $0.contains(FirstRunSetup.tokenOnlyNotice) })
    }

    func testNoFlagStartupAppliesADetectedLoginAndLogsNoToken() throws {
        let plan = try FirstRunSetup.prepare(home: home, detectLogin: { _ in "owner@example.com" })
        XCTAssertEqual(plan.allowLogin, "owner@example.com")
        XCTAssertNil(plan.notice)
        let token = try String(contentsOfFile: plan.tokenPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(plan.logLines.joined(separator: "\n").contains(token))
    }

    private func writeToken(_ token: String, at path: String, mode: mode_t) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try (token + "\n").write(toFile: path, atomically: false, encoding: .utf8)
        XCTAssertEqual(chmod(path, mode), 0)
    }

    func testOldTokenIsCopiedOnFirstRunAndTheOldFileIsKept() throws {
        let old = String(repeating: "a", count: 64)
        let legacy = FirstRunSetup.legacyTokenPath(home: home)
        try writeToken(old, at: legacy, mode: 0o644)

        let plan = try FirstRunSetup.prepare(home: home, detectLogin: { _ in nil })
        XCTAssertEqual(plan.tokenPath, FirstRunSetup.tokenPath(home: home))
        XCTAssertFalse(plan.tokenCreated, "a copied token is not a new one")
        XCTAssertEqual(try String(contentsOfFile: plan.tokenPath, encoding: .utf8), old + "\n",
                       "the 0.11.0 token is copied byte for byte")
        XCTAssertEqual(try mode(of: plan.tokenPath), 0o600)
        XCTAssertEqual(try String(contentsOfFile: legacy, encoding: .utf8), old + "\n",
                       "the 0.11.0 file is copied, not moved, so the installed agent keeps working")
        XCTAssertTrue(plan.logLines.contains { $0.contains("copied from \(legacy)") })
        XCTAssertFalse(plan.logLines.joined(separator: "\n").contains(old), "the token is not logged")
    }

    /// The staged copy must be private from the moment it exists, even when the legacy file is 0644.
    func testStagedCopyOfALooseLegacyTokenIsNeverGroupOrOtherAccessible() throws {
        let old = String(repeating: "c", count: 64)
        let legacy = FirstRunSetup.legacyTokenPath(home: home)
        try writeToken(old, at: legacy, mode: 0o644)
        let path = FirstRunSetup.tokenPath(home: home)

        var stagedMode = -1
        var lockMode = -1
        var observed = false
        FirstRunSetup.stagedTokenObserver = { staged in
            observed = true
            stagedMode = (try? self.mode(of: staged)) ?? -1
            lockMode = (try? self.mode(of: (staged as NSString).deletingLastPathComponent)) ?? -1
        }
        defer { FirstRunSetup.stagedTokenObserver = nil }

        let made = try FirstRunSetup.loadOrCreateToken(at: path, legacyPaths: [legacy])
        XCTAssertEqual(made.copiedFrom, legacy)
        XCTAssertTrue(observed, "the copy was staged in the lock directory")
        XCTAssertEqual(stagedMode & 0o077, 0, "the staged copy has no group or other bits")
        XCTAssertEqual(stagedMode, 0o600)
        XCTAssertEqual(lockMode, 0o700, "the lock directory is private")
        XCTAssertEqual(try mode(of: path), 0o600)
        XCTAssertEqual(try mode(of: (path as NSString).deletingLastPathComponent), 0o700)
    }

    /// Deleting the new token rotates it: the migration ran once, when the directory was created.
    func testDeletingTheNewTokenGeneratesAFreshOneAndNeverCopiesTheOldOneBack() throws {
        let old = String(repeating: "a", count: 64)
        let legacy = FirstRunSetup.legacyTokenPath(home: home)
        try writeToken(old, at: legacy, mode: 0o600)
        let first = try FirstRunSetup.prepare(home: home, detectLogin: { _ in nil })
        XCTAssertEqual(try String(contentsOfFile: first.tokenPath, encoding: .utf8), old + "\n")

        try FileManager.default.removeItem(atPath: first.tokenPath)
        let second = try FirstRunSetup.prepare(home: home, detectLogin: { _ in nil })
        XCTAssertTrue(second.tokenCreated, "a fresh token is generated")
        let fresh = try String(contentsOfFile: second.tokenPath, encoding: .utf8)
        XCTAssertNotEqual(fresh, old + "\n", "the legacy token is not copied back")
        XCTAssertEqual(fresh.count, 65)
        XCTAssertEqual(try String(contentsOfFile: legacy, encoding: .utf8), old + "\n", "the legacy file is untouched")
        XCTAssertTrue(second.logLines.contains { $0.contains("created") })
    }

    /// An existing token directory means the migration is over, even when it holds no token.
    func testExistingEmptyTokenDirectoryMeansNoMigration() throws {
        let legacy = FirstRunSetup.legacyTokenPath(home: home)
        try writeToken(String(repeating: "a", count: 64), at: legacy, mode: 0o600)
        let path = FirstRunSetup.tokenPath(home: home)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        let made = try FirstRunSetup.loadOrCreateToken(at: path, legacyPaths: [legacy])
        XCTAssertTrue(made.created)
        XCTAssertNil(made.copiedFrom)
    }

    /// The 0.11.0 token wins over the pre-0.4.0 one, and a whitespace-only file counts as absent.
    func testLegacySourceOrderIsTheElevenTokenThenThePreFourToken() throws {
        let eleven = String(repeating: "b", count: 64)
        let ancient = String(repeating: "d", count: 64)
        let sources = FirstRunSetup.legacyTokenPaths(home: home)
        XCTAssertEqual(sources, [FirstRunSetup.legacyTokenPath(home: home), FirstRunSetup.oldestTokenPath(home: home)])
        try writeToken(eleven, at: sources[0], mode: 0o600)
        try writeToken(ancient, at: sources[1], mode: 0o600)
        let both = try FirstRunSetup.prepare(home: home, detectLogin: { _ in nil })
        XCTAssertEqual(try String(contentsOfFile: both.tokenPath, encoding: .utf8), eleven + "\n")
        XCTAssertEqual(try String(contentsOfFile: sources[1], encoding: .utf8), ancient + "\n", "the oldest file is untouched")

        // Only the pre-0.4.0 file usable (the 0.11.0 one is whitespace only): it is copied.
        try FileManager.default.removeItem(atPath: (both.tokenPath as NSString).deletingLastPathComponent)
        try "  \n".write(toFile: sources[0], atomically: false, encoding: .utf8)
        let onlyOldest = try FirstRunSetup.prepare(home: home, detectLogin: { _ in nil })
        XCTAssertEqual(try String(contentsOfFile: onlyOldest.tokenPath, encoding: .utf8), ancient + "\n")

        // Both whitespace only: a fresh token.
        try FileManager.default.removeItem(atPath: (both.tokenPath as NSString).deletingLastPathComponent)
        try "\n".write(toFile: sources[1], atomically: false, encoding: .utf8)
        let neither = try FirstRunSetup.prepare(home: home, detectLogin: { _ in nil })
        XCTAssertTrue(neither.tokenCreated)
    }

    func testExistingNewTokenIsNotReplacedByTheOldOne() throws {
        let path = FirstRunSetup.tokenPath(home: home)
        let current = String(repeating: "b", count: 64)
        try writeToken(current, at: path, mode: 0o600)
        try writeToken(String(repeating: "a", count: 64), at: FirstRunSetup.legacyTokenPath(home: home), mode: 0o600)

        let plan = try FirstRunSetup.prepare(home: home, detectLogin: { _ in nil })
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), current + "\n")
        XCTAssertTrue(plan.logLines.contains { $0.contains("reused") })
    }

    func testExistingTokenIsReusedEvenWhenItsModeWasLoosened() throws {
        let path = FirstRunSetup.tokenPath(home: home)
        let first = try FirstRunSetup.loadOrCreateToken(at: path)
        XCTAssertEqual(chmod(path, 0o644), 0)

        let again = try FirstRunSetup.loadOrCreateToken(at: path)
        XCTAssertEqual(again.token, first.token)
        XCTAssertEqual(try mode(of: path), 0o600, "every launch restores mode 600, as the installer does")
    }

    func testEmptyTokenFileIsReplacedNotReused() throws {
        let path = FirstRunSetup.tokenPath(home: home)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try "  \n".write(toFile: path, atomically: false, encoding: .utf8)

        let result = try FirstRunSetup.loadOrCreateToken(at: path)
        XCTAssertTrue(result.created)
        XCTAssertEqual(result.token.count, 64)
    }

    func testUnreadableTokenFileIsNotRotated() throws {
        let path = FirstRunSetup.tokenPath(home: home)
        let first = try FirstRunSetup.loadOrCreateToken(at: path)
        XCTAssertEqual(chmod(path, 0o000), 0)
        defer { chmod(path, 0o600) }

        XCTAssertThrowsError(try FirstRunSetup.loadOrCreateToken(at: path))
        XCTAssertEqual(chmod(path, 0o600), 0)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), first.token + "\n",
                       "a file that cannot be read is an error, not a reason to rotate the token")
    }

    /// Several first launches racing on one path must end with one token that every launch reads back.
    /// Threads in one process share the PID, so this also covers the per-attempt temp file names.
    func testConcurrentFirstRunsAgreeOnOneToken() throws {
        let path = FirstRunSetup.tokenPath(home: home)
        let lock = NSLock()
        var tokens: [String] = []
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            guard let made = try? FirstRunSetup.loadOrCreateToken(at: path) else { return }
            lock.lock()
            tokens.append(made.token)
            lock.unlock()
        }
        XCTAssertEqual(tokens.count, 16, "every racing launch succeeds")
        XCTAssertEqual(Set(tokens).count, 1, "every racing launch uses the same token")
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), (tokens.first ?? "") + "\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".lock"), "the lock directory is removed")
    }

    /// The installer and the no-flag launch must share the kernel-released `.flock` lock. While another holder
    /// holds `FirstRunSetup.lockPath(for: path)`, a first launch waits and writes nothing; when released, it reads
    /// the holder's token instead of replacing it.
    func testFirstRunWaitsForTheInstallersTokenLockAndReusesItsToken() throws {
        let path = FirstRunSetup.tokenPath(home: home)
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let lock = FirstRunSetup.lockPath(for: path)
        let lockFd = open(lock, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(lockFd, 0)
        var lockClosed = false
        defer { if !lockClosed { close(lockFd) } }
        XCTAssertEqual(testFlock(lockFd, LOCK_EX), 0, "the external token lock is taken first")

        let outcome = NSLock()
        var result: (token: String, created: Bool, copiedFrom: String?)?
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let made = try? FirstRunSetup.loadOrCreateToken(at: path)
            outcome.lock()
            result = made
            outcome.unlock()
            finished.signal()
        }

        usleep(400_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "the first launch writes nothing while the lock is held")

        let installerToken = String(repeating: "ab", count: 32)
        let tmp = (dir as NSString).appendingPathComponent(".installer.tmp.\(getpid())")
        XCTAssertTrue(FileManager.default.createFile(atPath: tmp,
                                                     contents: Data((installerToken + "\n").utf8),
                                                     attributes: [.posixPermissions: 0o600]))
        XCTAssertEqual(rename(tmp, path), 0)
        close(lockFd)
        lockClosed = true

        XCTAssertEqual(finished.wait(timeout: .now() + 10), .success, "the waiting launch proceeds once the lock is free")
        outcome.lock()
        let made = result
        outcome.unlock()
        XCTAssertEqual(made?.token, installerToken, "the launch uses the installer's token")
        XCTAssertEqual(made?.created, false)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), installerToken + "\n")
    }

    func testTailscaleLoginIsReadTheSameWayTheInstallerReadsIt() {
        let json = """
        {"Self":{"DNSName":"mac.tail1234.ts.net.","UserID":12345},
         "User":{"12345":{"LoginName":"owner@example.com"}}}
        """
        XCTAssertEqual(FirstRunSetup.tailscaleLogin(statusJSON: Data(json.utf8)), "owner@example.com")
    }

    func testTailscaleLoginIsNilWhenAnyInstallerFieldIsMissing() {
        let noDNS = #"{"Self":{"DNSName":"","UserID":1},"User":{"1":{"LoginName":"a@b.c"}}}"#
        let badUID = #"{"Self":{"DNSName":"m.ts.net.","UserID":"abc"},"User":{"abc":{"LoginName":"a@b.c"}}}"#
        let noUser = #"{"Self":{"DNSName":"m.ts.net.","UserID":1},"User":{"2":{"LoginName":"a@b.c"}}}"#
        let emptyLogin = #"{"Self":{"DNSName":"m.ts.net.","UserID":1},"User":{"1":{"LoginName":""}}}"#
        let notJSON = "Logged out"
        for case let body in [noDNS, badUID, noUser, emptyLogin, notJSON] {
            XCTAssertNil(FirstRunSetup.tailscaleLogin(statusJSON: Data(body.utf8)), body)
        }
    }

    func testTokenOnlyNoticeNamesTheFallback() {
        XCTAssertTrue(FirstRunSetup.tokenOnlyNotice.contains("bearer token only"))
    }

    func testAgentLogIsTheFileTheMenuOpensUnderTheSameHome() {
        XCTAssertEqual(FirstRunSetup.logPath(home: "/Users/x"),
                       "/Users/x/Library/Logs/oab-computer/agent.log")
        XCTAssertEqual(FirstRunSetup.grantsURL(home: "/Users/x").path,
                       "/Users/x/Library/Application Support/oab-computer/grants.json")
        XCTAssertEqual(FirstRunSetup.configDirectory(home: "/Users/x"), "/Users/x/.config/oab-computer")
    }

    /// The Swift half of scripts/test-name-consistency.sh: every user-visible name the app derives is
    /// the 0.12.0 name, and none is the old one. `legacyTokenPath` is the one deliberate exception.
    func testUserVisibleNamesAreOabComputer() {
        let names = [
            FirstRunSetup.configDirectory(home: "/h"),
            FirstRunSetup.logPath(home: "/h"),
            FirstRunSetup.grantsURL(home: "/h").path,
            FirstRunSetup.tokenPath(home: "/h"),
            KeychainSecretStore.service,
            LaunchdJob.ownLabel,
        ]
        for name in names {
            XCTAssertTrue(name.contains("computer"), name)
            XCTAssertFalse(name.contains("instance-mcp"), name)
        }
        XCTAssertEqual(KeychainSecretStore.service, LaunchdJob.ownLabel + ".grant")
    }

    // MARK: flag launch (process level, the built `oab-computer` binary)

    private func builtBinary() throws -> URL {
        let dir = Bundle(for: FirstRunSetupTests.self).bundleURL.deletingLastPathComponent()
        let url = dir.appendingPathComponent("oab-computer")
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw XCTSkip("oab-computer is not built next to the test bundle: \(url.path)")
        }
        return url
    }

    /// HTTP status of a request to `url`, or 0 when nothing answered.
    private func status(of url: URL, bearer: String?) -> Int {
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        if let bearer { request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
        let done = DispatchSemaphore(value: 0)
        var code = 0
        URLSession.shared.dataTask(with: request) { _, response, _ in
            code = (response as? HTTPURLResponse)?.statusCode ?? 0
            done.signal()
        }.resume()
        done.wait()
        return code
    }

    func testFlagLaunchReadsTokenFileAndStartsWithoutLoopbackListener() throws {
        let binary = try builtBinary()
        let tokenFile = home + "/flag-token"
        let token = "flag-test-" + UUID().uuidString.lowercased()
        try (token + "\n").write(toFile: tokenFile, atomically: false, encoding: .utf8)

        let child = Process()
        let errPipe = Pipe()
        child.executableURL = binary
        child.arguments = ["--token-file", tokenFile,
                           "--no-attach", "--no-grant-persistence"]
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home
        environment["OAB_COMPUTER_NO_DIRECT_BIND"] = "1"
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice
        child.standardError = errPipe
        let lock = NSLock()
        var errData = Data()
        let readHandle = errPipe.fileHandleForReading
        readHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            lock.withLock { errData.append(chunk) }
        }
        try child.run()
        defer {
            readHandle.readabilityHandler = nil
            child.terminate()
            child.waitUntilExit()
        }

        let deadline = Date().addingTimeInterval(5)
        var errText = ""
        while Date() < deadline {
            errText = lock.withLock { String(decoding: errData, as: UTF8.self) }
            if errText.contains("starting in tailnet direct-bind mode") || !child.isRunning {
                break
            }
            usleep(50_000)
        }
        errText = lock.withLock { String(decoding: errData, as: UTF8.self) }
        XCTAssertTrue(errText.contains("starting in tailnet direct-bind mode"),
                      "flag launch must start in tailnet direct-bind mode")
        XCTAssertFalse(errText.contains(token), "bearer token must never reach stderr")
        XCTAssertEqual(listeningTCP(pid: child.processIdentifier), "",
                       "flag launch must not open a 127.0.0.1 loopback listener")
    }

    // MARK: no-flag launch (process level, no arguments)

    /// Polls `url` until something answers or the attempts run out. Returns the last status (0 when nothing answered).
    private func waitForStatus(of url: URL, bearer: String?, attempts: Int = 200) -> Int {
        var code = 0
        for _ in 0..<attempts {
            code = status(of: url, bearer: bearer)
            if code != 0 { break }
            usleep(100_000)
        }
        return code
    }

    private func launchWithoutArguments(_ binary: URL, port: UInt16? = nil) throws -> Process {
        // HOME isolates the token, the agent log, the grant store and the switchboard config. The wizard's saved
        // state lives in the app's UserDefaults domain, which HOME does not move: a run on a developer Mac writes
        // those two keys (hasShown and the core-granted record) for that domain.
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home
        // Moves only the no-flag launch's port, for the free-port test. Unset means the default 8795.
        environment["OAB_COMPUTER_FIRST_RUN_PORT"] = port.map(String.init)
        // Structural guard: in test launches this disables direct-bind Tailscale probing/listening.
        environment["OAB_COMPUTER_NO_DIRECT_BIND"] = "1"
        let child = Process()
        child.executableURL = binary
        child.arguments = []
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        return child
    }

    private func stop(_ child: Process) {
        guard child.isRunning else { return }
        child.terminate()
        child.waitUntilExit()
    }

    /// Names the process listening on 127.0.0.1:8795, as lsof reports it.
    private func holderOfDefaultPort() -> String {
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-nP", "-iTCP:8795", "-sTCP:LISTEN", "-Fpc"]
        let out = Pipe()
        lsof.standardOutput = out
        lsof.standardError = FileHandle.nullDevice
        guard (try? lsof.run()) != nil else { return "an unknown process" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        lsof.waitUntilExit()
        var pid = "", command = ""
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if line.hasPrefix("p"), pid.isEmpty { pid = String(line.dropFirst()) }
            if line.hasPrefix("c"), command.isEmpty { command = String(line.dropFirst()) }
        }
        return command.isEmpty ? "an unknown process" : "\(command) (pid \(pid))"
    }

    /// A loopback port nothing is listening on, so the no-flag launch under test can bind it.
    private func freePort() -> UInt16 {
        for _ in 0..<100 {
            let candidate = UInt16(40_000 + Int.random(in: 0..<20_000))
            if !FirstRunSetup.isPortInUse(host: "127.0.0.1", port: candidate) { return candidate }
        }
        return 40_000
    }

    /// Whether the no-flag launch found a Tailscale login. When it did, the launch also requires that identity
    /// (`--allow-login`), so a bearer token alone is refused. The test checks the behavior the launch has.
    private func tailscaleLoginDetected() -> Bool {
        let log = (try? String(contentsOfFile: FirstRunSetup.logPath(home: home), encoding: .utf8)) ?? ""
        return log.contains("Tailscale login detected")
    }

    /// The agent log as bytes, and the text appended after `offset` bytes. Used to read the refusal reason of one request.
    private func logBytes() -> Data {
        (try? Data(contentsOf: URL(fileURLWithPath: FirstRunSetup.logPath(home: home)))) ?? Data()
    }

    private func logSince(_ offset: Int) -> String {
        String(decoding: logBytes().dropFirst(offset), as: UTF8.self)
    }

    /// A wrong bearer must be refused for the "bad token" reason, read from the new log lines. The bearer check runs
    /// first, so this holds with or without a Tailscale login. It also shows the request reached this server, not
    /// another process on the port. A correct token must pass the bearer check. When a Tailscale login is detected,
    /// the refusal must then be the missing identity; otherwise the token is accepted.
    private func assertTokenAuthentication(url: URL, token: String, _ label: String) {
        let beforeWrong = logBytes().count
        XCTAssertEqual(status(of: url, bearer: "wrong-" + UUID().uuidString.lowercased()), 401,
                       "\(label): a wrong bearer is refused")
        XCTAssertTrue(logSince(beforeWrong).contains("deny GET /mcp from local: bad token"),
                      "\(label): a wrong bearer is refused for the bad-token reason")

        let beforeToken = logBytes().count
        let code = status(of: url, bearer: token)
        if tailscaleLoginDetected() {
            XCTAssertEqual(code, 401, "\(label): a detected Tailscale login is also required, so the bearer alone is refused")
            XCTAssertTrue(logSince(beforeToken).contains("deny GET /mcp from local: no Tailscale identity on request"),
                          "\(label): the refusal is the missing Tailscale identity, after the bearer check passed")
        } else {
            XCTAssertNotEqual(code, 0, "\(label): the request got an HTTP response")
            XCTAssertEqual(code, 405, "\(label) is accepted: GET /mcp answers 405, not 401")
        }
    }

    /// Waits for `needle` to appear in `FirstRunSetup.logPath(home: home)`, up to 10 seconds.
    private func waitForLog(_ needle: String) -> Bool {
        let logPath = FirstRunSetup.logPath(home: home)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let text = try? String(contentsOfFile: logPath, encoding: .utf8),
               text.contains(needle) {
                return true
            }
            usleep(100_000)
        }
        return false
    }

    /// Returns any TCP listening sockets owned by `pid` via `lsof`.
    private func listeningTCP(pid: Int32) -> String {
        let p = Process()
        let out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        p.arguments = ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(pid)]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testNoArgumentLaunchCreatesTokenAndStartsWithoutLoopbackListener() throws {
        let binary = try builtBinary()
        let tokenPath = FirstRunSetup.tokenPath(home: home)

        let first = try launchWithoutArguments(binary)
        defer { stop(first) }
        XCTAssertTrue(waitForLog("starting in tailnet direct-bind mode"),
                      "no-arg launch must start in tailnet direct-bind mode")
        XCTAssertEqual(listeningTCP(pid: first.processIdentifier), "",
                       "no loopback or other TCP listener may start without a tailnet address")
        XCTAssertEqual(try mode(of: tokenPath), 0o600, "the first launch creates the token file at mode 600")
        let token = try String(contentsOfFile: tokenPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(token.count, 64)
        stop(first)

        let second = try launchWithoutArguments(binary)
        defer { stop(second) }
        XCTAssertTrue(waitForLog("no-flag launch: token file \(tokenPath) reused"),
                      "the second no-flag launch reuses the stored token")
        XCTAssertEqual(listeningTCP(pid: second.processIdentifier), "",
                       "no loopback listener on second launch either")
        XCTAssertEqual(try String(contentsOfFile: tokenPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), token, "a later launch reuses the stored token")
        XCTAssertEqual(try mode(of: tokenPath), 0o600)

        // A Finder launch has no LaunchAgent, so its first-run lines reach agent.log only through the stderr redirect.
        // Both launches must log what they did, and neither may log the token.
        let log = try String(contentsOfFile: FirstRunSetup.logPath(home: home), encoding: .utf8)
        XCTAssertFalse(log.contains(token), "the token never reaches the log")
        XCTAssertTrue(log.contains("no-flag launch: token file \(tokenPath) created"),
                      "the first launch logs that it created the token file")
        XCTAssertTrue(log.contains("no-flag launch: token file \(tokenPath) reused"),
                      "the second launch logs that it reused the token file")
        XCTAssertTrue(log.contains(FirstRunSetup.tokenOnlyNotice) || log.contains("no-flag launch: Tailscale login detected"),
                      "the Tailscale result (token-only notice or detected login) reaches the log")
    }

    func testRotateTokenProducesDistinctMode600PerNodeTokens() throws {
        let nodeA = (home as NSString).appendingPathComponent("node-a/.config/oab-computer/token")
        let nodeB = (home as NSString).appendingPathComponent("node-b/.config/oab-computer/token")

        let tokenA1 = try FirstRunSetup.rotateToken(at: nodeA)
        let tokenB1 = try FirstRunSetup.rotateToken(at: nodeB)
        XCTAssertEqual(tokenA1.count, 64)
        XCTAssertEqual(tokenB1.count, 64)
        XCTAssertNotEqual(tokenA1, tokenB1)
        XCTAssertEqual(try mode(of: nodeA), 0o600)
        XCTAssertEqual(try mode(of: nodeB), 0o600)
        XCTAssertEqual(try String(contentsOfFile: nodeA, encoding: .utf8), tokenA1 + "\n")

        let tokenA2 = try FirstRunSetup.rotateToken(at: nodeA)
        XCTAssertEqual(tokenA2.count, 64)
        XCTAssertNotEqual(tokenA1, tokenA2)
        XCTAssertEqual(try mode(of: nodeA), 0o600)
    }

    func testRotateTokenCLISubcommandRotatesWithoutPrintingSecret() throws {
        let binary = try builtBinary()
        let path = FirstRunSetup.tokenPath(home: home)
        let initial = try FirstRunSetup.loadOrCreateToken(at: path).token

        let p = Process()
        let out = Pipe()
        p.executableURL = binary
        p.arguments = ["rotate-token", "--token-file", path]
        p.standardOutput = out
        p.standardError = out
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)

        let stdout = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let rotated = try String(contentsOfFile: path, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(rotated.count, 64)
        XCTAssertNotEqual(rotated, initial)
        XCTAssertTrue(stdout.contains("rotated token at \(path)"))
        XCTAssertFalse(stdout.contains(rotated), "rotate-token CLI must never print the secret")
        XCTAssertEqual(try mode(of: path), 0o600)

        // F8 unified exit codes: bad flag -> 2, I/O error -> 1.
        let badFlag = Process()
        let badFlagErr = Pipe()
        badFlag.executableURL = binary
        badFlag.arguments = ["rotate-token", "--bogus"]
        badFlag.standardError = badFlagErr
        try badFlag.run()
        badFlag.waitUntilExit()
        XCTAssertEqual(badFlag.terminationStatus, 2)
        XCTAssertTrue(String(decoding: badFlagErr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .contains("rotate-token: unknown argument --bogus"))

        let ioErr = Process()
        let ioErrPipe = Pipe()
        ioErr.executableURL = binary
        ioErr.arguments = ["rotate-token", "--token-file", "/dev/null/sub/token"]
        ioErr.standardError = ioErrPipe
        try ioErr.run()
        ioErr.waitUntilExit()
        XCTAssertEqual(ioErr.terminationStatus, 1)
    }

    func testRotateTokenUsesFlockAndIgnoresStaleLockDirectory() throws {
        let path = FirstRunSetup.tokenPath(home: home)
        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // Simulate a leftover legacy .lock directory from a killed process + existing .flock file.
        try FileManager.default.createDirectory(atPath: path + ".lock", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: FirstRunSetup.lockPath(for: path), contents: Data())

        let first = try FirstRunSetup.loadOrCreateToken(at: path)
        XCTAssertTrue(first.created)
        let rotated = try FirstRunSetup.rotateToken(at: path)
        XCTAssertEqual(rotated.count, 64)
        XCTAssertNotEqual(rotated, first.token)
        XCTAssertEqual(try mode(of: path), 0o600)
        XCTAssertEqual(try mode(of: FirstRunSetup.lockPath(for: path)), 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir).filter { $0.hasPrefix(".token.tmp.") }
        XCTAssertTrue(leftovers.isEmpty, "staging temp files must be cleaned up: \(leftovers)")
    }

    func testFirstRunPausedAfterStagingSerializesWithConcurrentRotateToken() throws {
        let path = FirstRunSetup.tokenPath(home: home)
        let stagedReady = DispatchSemaphore(value: 0)
        let allowFirstRunRename = DispatchSemaphore(value: 0)
        let firstRunDone = DispatchSemaphore(value: 0)
        let rotateDone = DispatchSemaphore(value: 0)

        let stateLock = NSLock()
        var order: [String] = []
        var firstRunToken: String?
        var rotatedToken: String?

        FirstRunSetup.stagedTokenObserver = { staged in
            // Only pause the first-run writer (once) after its missing check and staging write.
            let shouldPause: Bool = {
                stateLock.lock()
                defer { stateLock.unlock() }
                if order.isEmpty {
                    order.append("first-run-staged")
                    return true
                }
                return false
            }()
            if shouldPause {
                XCTAssertTrue(FileManager.default.fileExists(atPath: staged))
                stagedReady.signal()
                _ = allowFirstRunRename.wait(timeout: .now() + 10)
            }
        }
        defer { FirstRunSetup.stagedTokenObserver = nil }

        DispatchQueue.global().async {
            let res = try? FirstRunSetup.loadOrCreateToken(at: path)
            stateLock.lock()
            firstRunToken = res?.token
            order.append("first-run-done")
            stateLock.unlock()
            firstRunDone.signal()
        }

        XCTAssertEqual(stagedReady.wait(timeout: .now() + 5), .success)

        // Start rotateToken concurrently while loadOrCreateToken is paused mid-write under .flock.
        DispatchQueue.global().async {
            let res = try? FirstRunSetup.rotateToken(at: path)
            stateLock.lock()
            rotatedToken = res
            order.append("rotate-done")
            stateLock.unlock()
            rotateDone.signal()
        }

        // Rotate must remain blocked on the shared .flock while loadOrCreateToken is paused.
        XCTAssertEqual(rotateDone.wait(timeout: .now() + 0.25), .timedOut,
                       "rotateToken must block on shared .flock while loadOrCreateToken holds it")

        allowFirstRunRename.signal()
        XCTAssertEqual(firstRunDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(rotateDone.wait(timeout: .now() + 5), .success)

        stateLock.lock()
        let recordedOrder = order
        let firstTok = firstRunToken
        let rotTok = rotatedToken
        stateLock.unlock()

        XCTAssertEqual(recordedOrder, ["first-run-staged", "first-run-done", "rotate-done"])
        XCTAssertNotNil(firstTok)
        XCTAssertNotNil(rotTok)
        XCTAssertNotEqual(firstTok, rotTok)
        // Last serialized writer's token wins on disk.
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), rotTok)
    }

    func testFirstRunQueuedBehindRotateTokenReusesRotatedToken() throws {
        let path = FirstRunSetup.tokenPath(home: home)
        let dir = (path as NSString).deletingLastPathComponent
        let legacy = FirstRunSetup.legacyTokenPath(home: home)
        let legacyDir = (legacy as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: legacyDir, withIntermediateDirectories: true)
        let legacyToken = String(repeating: "cc", count: 32)
        try Data((legacyToken + "\n").utf8).write(to: URL(fileURLWithPath: legacy))

        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let lockFd = open(FirstRunSetup.lockPath(for: path), O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(lockFd, 0)
        var lockClosed = false
        defer { if !lockClosed { close(lockFd) } }
        XCTAssertEqual(testFlock(lockFd, LOCK_EX), 0)

        let stateLock = NSLock()
        var firstRunResult: (token: String, created: Bool, copiedFrom: String?)?
        let firstRunDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let res = try? FirstRunSetup.loadOrCreateToken(at: path, legacyPaths: [legacy])
            stateLock.lock()
            firstRunResult = res
            stateLock.unlock()
            firstRunDone.signal()
        }

        usleep(250_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path),
                       "firstRun must wait behind .flock holder before reading or installing token")

        // Simulated rotation finishes writing the rotated token under the lock before releasing it.
        let rotatedToken = String(repeating: "dd", count: 32)
        let tmp = (dir as NSString).appendingPathComponent(".rot.tmp.\(getpid())")
        XCTAssertTrue(FileManager.default.createFile(atPath: tmp,
                                                     contents: Data((rotatedToken + "\n").utf8),
                                                     attributes: [.posixPermissions: 0o600]))
        XCTAssertEqual(rename(tmp, path), 0)
        close(lockFd)
        lockClosed = true

        XCTAssertEqual(firstRunDone.wait(timeout: .now() + 5), .success)
        stateLock.lock()
        let res = firstRunResult
        stateLock.unlock()
        XCTAssertEqual(res?.token, rotatedToken, "queued firstRun must re-read the rotated token instead of copying legacy")
        XCTAssertEqual(res?.created, false)
        XCTAssertNil(res?.copiedFrom)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), rotatedToken)
    }

    func testRotateTokenRefusesSymlinkFlockWithoutTouchingDecoy() throws {
        let nonPrivate = (home as NSString).appendingPathComponent("non-private-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: nonPrivate, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        let decoy = (nonPrivate as NSString).appendingPathComponent("decoy")
        let decoyData = Data("untouched-decoy\n".utf8)
        XCTAssertTrue(FileManager.default.createFile(atPath: decoy, contents: decoyData,
                                                     attributes: [.posixPermissions: 0o644]))
        let path = (nonPrivate as NSString).appendingPathComponent("token")
        let flock = FirstRunSetup.lockPath(for: path)
        try FileManager.default.createSymbolicLink(atPath: flock, withDestinationPath: decoy)

        XCTAssertThrowsError(try FirstRunSetup.rotateToken(at: path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: decoy)), decoyData)
        XCTAssertEqual(try mode(of: decoy), 0o644)
    }

    func testLiveTokenProviderReflectsRotatedTokenForMenuAndCopy() throws {
        let path = FirstRunSetup.tokenPath(home: home)
        let first = try FirstRunSetup.loadOrCreateToken(at: path).token
        let monitor = TokenFileMonitor(path: path)
        let provider = LiveTokenProvider(monitor: monitor, fallback: first)
        XCTAssertEqual(provider.currentToken(), first)
        XCTAssertEqual(provider.menuLabel(), "Token: \(LiveTokenProvider.mask(first))")

        Thread.sleep(forTimeInterval: 0.02)
        let second = try FirstRunSetup.rotateToken(at: path)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(provider.currentToken(), second)
        XCTAssertEqual(provider.menuLabel(), "Token: \(LiveTokenProvider.mask(second))")
    }
}
