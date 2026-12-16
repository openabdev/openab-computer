import Foundation
import XCTest
@testable import InstanceMCPCore

/// The installed Google Chrome route (#128, ADR Q3 and Q5, R7.3). Chrome here is a fake bundle in a temp folder and
/// the signature check is injected: nothing launches Chrome, opens a window or reads the real Chrome.

final class StubChromeVerifier: ChromeSignatureVerifying, @unchecked Sendable {
    let result: MutableBox<Bool>
    let calls = MutableBox(0)
    init(_ r: Bool = true) { result = MutableBox(r) }
    func verify(app: URL) -> Bool { calls.value += 1; return result.value }
}

/// `<root>/Applications/Google Chrome.app` with an Info.plist and a program that is never run.
final class FakeChromeBundle {
    let tmp = TempDir()
    let applications: URL
    var app: URL { applications.appendingPathComponent("Google Chrome.app", isDirectory: true) }
    var executable: URL { app.appendingPathComponent("Contents/MacOS/Google Chrome") }

    init(version: String = "157.0.8103.79", bundleID: String = "com.google.Chrome", executableName: String = "Google Chrome") throws {
        applications = tmp.dir("Applications")
        try write(version: version, bundleID: bundleID, executableName: executableName)
    }

    func write(version: String, bundleID: String = "com.google.Chrome", executableName: String = "Google Chrome") throws {
        let fm = FileManager.default
        try fm.createDirectory(at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleExecutable": executableName,
                                    "CFBundleShortVersionString": version]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        let exe = app.appendingPathComponent("Contents/MacOS/\(executableName)")
        try "#!/bin/sh\nexit 97\n".write(to: exe, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    }

    func checker(_ v: StubChromeVerifier = StubChromeVerifier(), minimumMajor: Int = 120) -> InstalledChromeChecker {
        InstalledChromeChecker(directories: [applications], verifier: v, minimumMajor: minimumMajor)
    }

    /// Names, sizes and bytes of every file: proves the app did not change the bundle.
    func snapshot() -> [String: Data] {
        var out: [String: Data] = [:]
        let e = FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil)
        while let u = e?.nextObject() as? URL {
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
            out[u.path] = isDir.boolValue ? Data("dir".utf8) : (try? Data(contentsOf: u))
        }
        return out
    }
}

final class InstalledChromeCheckerTests: XCTestCase {
    func testAGoogleChromeBundleIsAcceptedAndItsVersionComesFromTheBundle() throws {
        let b = try FakeChromeBundle(version: "157.0.8103.79")
        let v = StubChromeVerifier()
        guard case .success(let c) = b.checker(v).check() else { return XCTFail() }
        XCTAssertEqual(c.version, "157.0.8103.79")
        XCTAssertEqual(c.major, 157)
        XCTAssertEqual(c.executablePath, b.executable.path)
        XCTAssertEqual(v.calls.value, 1)
        XCTAssertTrue(b.checker().isInstalled())
    }

    func testMissingChromeIsNotInstalledAndNotFound() throws {
        let tmp = TempDir(); defer { tmp.remove() }
        let c = InstalledChromeChecker(directories: [tmp.dir("Applications")], verifier: StubChromeVerifier())
        XCTAssertFalse(c.isInstalled())
        XCTAssertEqual(c.check(), .failure(.notFound))
    }

    func testOnlyBothApplicationsFoldersAreLookedAt() throws {
        let b = try FakeChromeBundle()
        let elsewhere = TempDir(); defer { elsewhere.remove() }
        let c = InstalledChromeChecker(directories: [elsewhere.dir("Applications"), b.applications], verifier: StubChromeVerifier())
        XCTAssertEqual(try? c.check().get().appPath, b.app.path, "the second folder is searched when the first has none")
        // A recorded path outside the allowed folders is refused before any signature check.
        let v = StubChromeVerifier()
        let other = try FakeChromeBundle()
        XCTAssertEqual(InstalledChromeChecker(directories: [b.applications], verifier: v).check(appPath: other.app.path),
                       .failure(.notGoogleChrome))
        XCTAssertEqual(v.calls.value, 0)
    }

    func testChromiumForksAndOtherBuildsNamedChromeAreRefused() throws {
        for (id, exe) in [("org.chromium.Chromium", "Chromium"), ("com.google.Chrome.beta", "Google Chrome Beta"),
                          ("com.google.Chrome", "Chromium"), ("com.example.fork", "Google Chrome")] {
            let b = try FakeChromeBundle(bundleID: id, executableName: exe)
            let v = StubChromeVerifier()
            XCTAssertEqual(b.checker(v).check(), .failure(.notGoogleChrome), "\(id) / \(exe)")
            XCTAssertEqual(v.calls.value, 0, "an obvious non-Chrome never reaches the signature check")
        }
    }

    func testASymlinkedAppIsNeverAccepted() throws {
        let real = try FakeChromeBundle()
        let tmp = TempDir(); defer { tmp.remove() }
        let apps = tmp.dir("Applications")
        try FileManager.default.createSymbolicLink(at: apps.appendingPathComponent("Google Chrome.app"), withDestinationURL: real.app)
        let v = StubChromeVerifier()
        XCTAssertEqual(InstalledChromeChecker(directories: [apps], verifier: v).check(), .failure(.notGoogleChrome))
        XCTAssertEqual(v.calls.value, 0)
    }

    func testABundleThatFailsTheSignatureCheckIsRefused() throws {
        let b = try FakeChromeBundle()
        XCTAssertEqual(b.checker(StubChromeVerifier(false)).check(), .failure(.invalidSignature))
    }

    func testTooOldChromeIsRefusedWithTheNumbers() throws {
        let b = try FakeChromeBundle(version: "119.0.1")
        XCTAssertEqual(b.checker(minimumMajor: 120).check(), .failure(.tooOld(found: 119, minimum: 120)))
        let ok = try FakeChromeBundle(version: "120.0.1")
        XCTAssertNotNil(try? ok.checker(minimumMajor: 120).check().get())
        let junk = try FakeChromeBundle(version: "abc")
        XCTAssertEqual(junk.checker().check(), .failure(.unreadable))
    }

    func testTheCheckerItselfRunsTheFullSignatureCheckOnEveryCheckCall() throws {
        // The checker never reuses a result; the per-start rule lives in the locator (see InstalledChromeStartCheckTests).
        let b = try FakeChromeBundle()
        let v = StubChromeVerifier()
        let c = b.checker(v)
        _ = c.check(); _ = c.check()
        XCTAssertEqual(v.calls.value, 2)
        try b.write(version: "158.0.1")
        guard case .success(let updated) = c.check() else { return XCTFail() }
        XCTAssertEqual(updated.version, "158.0.1")
        XCTAssertEqual(v.calls.value, 3)
        v.result.value = false
        XCTAssertEqual(c.check(), .failure(.invalidSignature))
        XCTAssertEqual(c.check(), .failure(.invalidSignature))
        XCTAssertEqual(v.calls.value, 5)
    }

    func testAValidCopyInHomeApplicationsIsUsedWhenTheSystemCopyFails() throws {
        struct PathVerifier: ChromeSignatureVerifying {
            let valid: String
            func verify(app: URL) -> Bool { app.standardizedFileURL.path == valid }
        }
        let system = try FakeChromeBundle()
        let home = try FakeChromeBundle()
        let v = PathVerifier(valid: home.app.standardizedFileURL.path)
        let both = InstalledChromeChecker(directories: [system.applications, home.applications], verifier: v)
        guard case .success(let chrome) = both.check() else { return XCTFail("the ~/Applications copy is valid and must be used") }
        XCTAssertEqual(chrome.appPath, home.app.standardizedFileURL.path)
        // Both copies fail with different classes: the system copy is first in priority, so its class is reported.
        try system.write(version: "100.0.0")
        let oldFirst = InstalledChromeChecker(directories: [system.applications, home.applications],
                                              verifier: PathVerifier(valid: system.app.standardizedFileURL.path))
        XCTAssertEqual(oldFirst.check(), .failure(.tooOld(found: 100, minimum: 120)))
    }

    func testChromeProblemDuringBrowserUseIsLoggedWithItsClass() async throws {
        let tree = try InstallTree()
        let chrome = try FakeChromeBundle()
        let record = "{\"version\":\"1.0\",\"chromiumExecutable\":\"chromium/chrome\","
            + "\"systemChrome\":{\"appPath\":\"\(chrome.app.path)\",\"versionAtConsent\":\"157.0.8103.79\"}}"
        try record.write(to: tree.root.appendingPathComponent("install.json"), atomically: true, encoding: .utf8)
        let logs = MutableBox<[String]>([])
        let backend = PlaywrightBackend(managed: ManagedPlaywrightLocator(root: tree.root, chrome: chrome.checker(StubChromeVerifier(false))),
                                        log: { logs.value += [$0] })
        _ = try? await backend.call("browser_navigate", arguments: .object([:]))
        XCTAssertTrue(logs.value.contains("browser: chrome_check_failed class=chrome_invalid_signature"), "\(logs.value)")
        XCTAssertFalse(logs.value.joined().contains(chrome.app.path), "no path in a log line")
    }

    func testTheRequirementNamesGoogleLLCAndTheRealVerifierRefusesAnUnsignedBundle() throws {
        let r = InstalledChromePolicy.requirement
        XCTAssertTrue(r.contains("anchor apple generic"))
        XCTAssertTrue(r.contains("certificate leaf[subject.OU] = \"EQHXZ8M8AV\""))
        XCTAssertTrue(r.contains("identifier \"com.google.Chrome\""))
        XCTAssertTrue(r.contains("1.2.840.113635.100.6.1.13"), "a Developer ID Application leaf")
        let b = try FakeChromeBundle()
        XCTAssertFalse(SecurityFrameworkChromeVerifier().verify(app: b.app), "a bundle named Google Chrome is not enough")
    }
}

/// Runs `onVerify` inside the signature check, to model a swap while the check runs.
final class HookChromeVerifier: ChromeSignatureVerifying, @unchecked Sendable {
    let calls = MutableBox(0)
    let onVerify = MutableBox<(() -> Void)?>(nil)
    func verify(app: URL) -> Bool { calls.value += 1; onVerify.value?(); return true }
}

/// #169: the full signature check runs right before a managed child is launched. A call that starts no child never
/// records a pass; between launches the identity (device, inode, size, mode, mtime and ctime of four files) stands in.
final class InstalledChromeStartCheckTests: XCTestCase {
    /// The Chrome of the last `setup`; the launch gate checks the bundle a spec launches, so the tests name it.
    private var appPath: String?

    private func record(_ tree: InstallTree, _ chrome: FakeChromeBundle, systemChrome: Bool = true) throws {
        let sys = systemChrome
            ? ",\"systemChrome\":{\"appPath\":\"\(chrome.app.path)\",\"versionAtConsent\":\"157.0.8103.79\"}" : ""
        try "{\"version\":\"1.0\",\"chromiumExecutable\":\"chromium/chrome\"\(sys)}"
            .write(to: tree.root.appendingPathComponent("install.json"), atomically: true, encoding: .utf8)
    }

    /// A launch that succeeded: the gate before the spawn, then after the child's initialize.
    private func launch(_ l: ManagedPlaywrightLocator) -> PlaywrightTransportError? {
        if let e = l.checkAtLaunch(.before, chromeAppPath: appPath) { return e }
        _ = l.checkAtLaunch(.succeeded, chromeAppPath: appPath)
        return nil
    }

    private func setup(_ v: any ChromeSignatureVerifying, clock: @escaping @Sendable () -> Date = { Date() })
        throws -> (tree: InstallTree, chrome: FakeChromeBundle, locator: ManagedPlaywrightLocator) {
        let tree = try InstallTree()
        let chrome = try FakeChromeBundle()
        try record(tree, chrome)
        let checker = InstalledChromeChecker(directories: [chrome.applications], verifier: v)
        appPath = chrome.app.path
        return (tree, chrome, ManagedPlaywrightLocator(root: tree.root, chrome: checker, clock: clock))
    }

    private func touch(_ url: URL, _ seconds: TimeInterval) throws {
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: url.path)
    }

    /// Rewrites a file in place with the same size and puts its old mtime back; only ctime can tell.
    private func editKeepingMtime(_ url: URL) throws {
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        let data = try Data(contentsOf: url)
        var edited = data; edited[edited.count - 2] = edited[edited.count - 2] == 0x41 ? 0x42 : 0x41
        let h = try FileHandle(forWritingTo: url); try h.write(contentsOf: edited); try h.close()
        var times = [st.st_atimespec, st.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, url.path, &times, 0), 0)
    }

    func testALaunchRunsOneFullCheckAndLaterCallsOnlyCompareTheIdentity() throws {
        let v = StubChromeVerifier()
        let (tree, _, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        XCTAssertNil(launch(locator))
        XCTAssertEqual(v.calls.value, 1)
        for _ in 0..<5 { guard case .success = locator.locate() else { return XCTFail() } }
        XCTAssertEqual(v.calls.value, 1, "the launch-time pass stands while the identity is unchanged")
    }

    func testACallThatStartsNoChildNeverFillsTheCache() throws {
        let v = StubChromeVerifier()
        let (tree, _, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        for _ in 0..<3 { guard case .success = locator.locate() else { return XCTFail() } }
        XCTAssertEqual(v.calls.value, 3, "each locate() without a launch runs the full check; none is remembered")
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 4, "locate() reuses nothing it recorded itself, so it checks every time")
        XCTAssertNil(launch(locator))
        XCTAssertEqual(v.calls.value, 4, "the launch right after takes over the pending check")
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 4, "only a successful launch made the pass reusable")
    }

    func testAChangedIdentityRunsTheFullCheckAgainBeforeTheNextCall() throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        XCTAssertNil(launch(locator))
        var n = v.calls.value
        let plist = chrome.app.appendingPathComponent("Contents/Info.plist")
        for (label, change) in [("program mtime", { try self.touch(chrome.executable, 1_000_000) }),
                                ("bundle directory mtime", { try self.touch(chrome.app, 2_000_000) }),
                                ("Info.plist mtime", { try self.touch(plist, 3_000_000) }),
                                ("program replaced", { try chrome.write(version: "158.0.1") })] as [(String, () throws -> Void)] {
            try change()
            guard case .success = locator.locate() else { return XCTFail(label) }
            n += 1
            XCTAssertEqual(v.calls.value, n, "\(label) changed, so the full check ran")
            XCTAssertNil(launch(locator))
            XCTAssertEqual(v.calls.value, n, "the launch took over the pending check")
            _ = locator.locate()
            XCTAssertEqual(v.calls.value, n, "after the launch the new identity stands")
        }
    }

    func testTheFirstLaunchCostsOneFullCheckAndAStalePendingCheckIsNotTakenOver() throws {
        let clock = TestClock()
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v, clock: { clock.date() })
        defer { withExtendedLifetime(tree) {} }
        _ = locator.locate()
        XCTAssertNil(launch(locator))
        XCTAssertEqual(v.calls.value, 1, "locate() then the first launch: one full check")
        locator.forgetChromeCheck()
        _ = locator.locate()
        clock.advance(ManagedPlaywrightLocator.pendingTTL + 1)
        XCTAssertNil(launch(locator))
        XCTAssertEqual(v.calls.value, 3, "a pending check older than the TTL is not taken over")
        locator.forgetChromeCheck()
        _ = locator.locate()
        try touch(chrome.executable, 1_000_000)
        XCTAssertNil(launch(locator))
        XCTAssertEqual(v.calls.value, 5, "a pending check of another identity is not taken over")
    }

    func testAnEditThatRestoresMtimeIsStillSeenThroughCtimeAndCodeResources() throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        let sig = chrome.app.appendingPathComponent("Contents/_CodeSignature")
        try FileManager.default.createDirectory(at: sig, withIntermediateDirectories: true)
        let resources = sig.appendingPathComponent("CodeResources")
        try "<plist>AAAA</plist>".write(to: resources, atomically: true, encoding: .utf8)
        XCTAssertNil(launch(locator))
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 1)
        try editKeepingMtime(chrome.executable)
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 2, "program edited in place with its old mtime put back: ctime differs")
        XCTAssertNil(launch(locator))
        let after = v.calls.value
        try editKeepingMtime(resources)
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, after + 1, "CodeResources is part of the identity")
        XCTAssertNil(launch(locator))
        let again = v.calls.value
        try FileManager.default.removeItem(at: resources)
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, again + 1, "CodeResources vanishing is a change")
    }

    func testASwapDuringTheCheckRunsTheCheckOnceMoreAndThenRefusesTheLaunch() throws {
        let v = HookChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        let swaps = MutableBox(0)
        // One swap during the first check: the second check sees a stable bundle and the launch goes on.
        v.onVerify.value = { if swaps.value == 0 { swaps.value = 1; try? self.touch(chrome.executable, 1_000_000) } }
        XCTAssertNil(launch(locator))
        XCTAssertEqual(v.calls.value, 2)
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 2, "the stable second check was recorded")
        // A bundle that keeps changing: the launch is refused with a retryable class and no pass is left.
        locator.forgetChromeCheck()
        v.onVerify.value = { swaps.value += 1; try? self.touch(chrome.executable, TimeInterval(2_000_000 + swaps.value)) }
        XCTAssertEqual(locator.checkAtLaunch(.before, chromeAppPath: appPath)?.errorClass, "chrome_changed_during_check")
        XCTAssertEqual(v.calls.value, 4)
        v.onVerify.value = nil
        _ = locator.checkAtLaunch(.succeeded, chromeAppPath: appPath)
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 5, "no pass was recorded")
    }

    func testAnEngineSwitchClearsThePass() throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        XCTAssertNil(launch(locator))
        try record(tree, chrome, systemChrome: false)
        // The downloaded Chromium: the managed install has no chromium file here, so only the effect on the pass is read.
        _ = locator.locate()
        try record(tree, chrome, systemChrome: true)
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 2, "switching away and back needs a full check again")
    }

    func testAFailureAtLaunchIsReturnedAndNeverRemembered() throws {
        let v = StubChromeVerifier()
        let (tree, _, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        XCTAssertNil(launch(locator))
        v.result.value = false
        XCTAssertEqual(locator.checkAtLaunch(chromeAppPath: appPath)?.errorClass, "chrome_invalid_signature")
        v.result.value = true
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 3, "the failed launch check dropped the earlier pass")
    }

    func testAFailingRecheckFailsTheCallAndIsNeverRemembered() throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        XCTAssertNil(launch(locator))
        v.result.value = false
        try touch(chrome.executable, 1_000_000)
        guard case .failure(let e) = locator.locate() else { return XCTFail("a failing re-check must fail") }
        XCTAssertEqual(e.errorClass, "chrome_invalid_signature")
        guard case .failure(let again) = locator.locate() else { return XCTFail() }
        XCTAssertEqual(again.errorClass, "chrome_invalid_signature")
        XCTAssertEqual(v.calls.value, 3)
        v.result.value = true
        guard case .success = locator.locate() else { return XCTFail() }
    }

    func testACrashRestartRunsTheFullCheckAgain() async throws {
        let v = StubChromeVerifier()
        let (tree, _, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        guard case .success(let spec) = locator.locate() else { return XCTFail() }
        locator.forgetChromeCheck()
        let launcher = FakeLauncher(.healthy)
        let clock = TestClock()
        let t = ManagedPlaywrightTransport(spec: spec, launcher: launcher, initializeTimeout: 2, clock: { clock.date() },
                                           launchGate: locator.launchGate(for: spec))
        let base = v.calls.value
        try await t.healthCheck()
        XCTAssertEqual(v.calls.value, base + 1, "the first launch is checked")
        try await t.healthCheck()
        XCTAssertEqual(v.calls.value, base + 1, "a ping launches nothing")
        launcher.last?.die(1)
        _ = try? await t.healthCheck()   // notices the exit and records the failure
        clock.advance(2)
        try await t.healthCheck()
        XCTAssertEqual(launcher.launches, 2)
        XCTAssertEqual(v.calls.value, base + 2, "the restarted child is checked in full again")
        await t.shutdown()
    }

    func testAFailingLaunchCheckStopsTheLaunch() async throws {
        let v = StubChromeVerifier(false)
        let (tree, _, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        let launcher = FakeLauncher(.healthy)
        let spec = ManagedLaunchSpec(executable: "/bin/false", arguments: [], environment: [:], workingDirectory: "/tmp",
                                     chromeAppPath: appPath, locatorGeneration: 0)
        let t = ManagedPlaywrightTransport(spec: spec, launcher: launcher, initializeTimeout: 2, launchGate: locator.launchGate(for: spec))
        do { try await t.healthCheck(); XCTFail("must throw") }
        catch let e as PlaywrightTransportError { XCTAssertEqual(e.errorClass, "chrome_invalid_signature") }
        XCTAssertEqual(launcher.launches, 0)
    }

    private final class ThrowingLauncher: ChildLauncher, @unchecked Sendable {
        func launch(_ spec: ManagedLaunchSpec) throws -> any ManagedChild { throw CocoaError(.fileNoSuchFile) }
    }

    func testAFailedSpawnLeavesNoPass() async throws {
        let v = StubChromeVerifier()
        let (tree, _, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        XCTAssertNil(launch(locator))   // an earlier successful launch left a pass
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 1)
        let spec = ManagedLaunchSpec(executable: "/bin/false", arguments: [], environment: [:], workingDirectory: "/tmp",
                                     chromeAppPath: appPath, locatorGeneration: 0)
        let t = ManagedPlaywrightTransport(spec: spec, launcher: ThrowingLauncher(), initializeTimeout: 2, launchGate: locator.launchGate(for: spec))
        do { try await t.healthCheck(); XCTFail("must throw") }
        catch let e as PlaywrightTransportError { XCTAssertEqual(e.errorClass, "playwright_spawn_failed") }
        XCTAssertEqual(v.calls.value, 2, "the launch check ran")
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 3, "the failed launch left no reusable pass")
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 4)
    }

    func testAFailedInitializeLeavesNoPass() async throws {
        let v = StubChromeVerifier()
        let (tree, _, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        XCTAssertNil(launch(locator))
        let spec = ManagedLaunchSpec(executable: "/bin/false", arguments: [], environment: [:], workingDirectory: "/tmp",
                                     chromeAppPath: appPath, locatorGeneration: 0)
        let t = ManagedPlaywrightTransport(spec: spec, launcher: FakeLauncher(.dieAtStart), initializeTimeout: 2,
                                           launchGate: locator.launchGate(for: spec))
        do { try await t.healthCheck(); XCTFail("must throw") } catch {}
        let n = v.calls.value
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, n + 1, "the failed launch left no reusable pass")
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, n + 2)
    }

    func testAShutdownClearsThePass() async throws {
        let v = StubChromeVerifier()
        let (tree, _, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        XCTAssertNil(launch(locator))
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 1)
        let backend = PlaywrightBackend(managed: locator)
        await backend.shutdown()
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 2, "shutdown dropped the pass")
    }

    func testALaunchTimeCheckFailureBehavesLikeALocateFailureThroughTheBackend() async throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        XCTAssertNil(launch(locator))   // a pass for this identity
        let logs = MutableBox<[String]>([])
        let backend = PlaywrightBackend(managed: locator, makeTransport: { spec, gate, log in
            ManagedPlaywrightTransport(spec: spec, launcher: FakeLauncher(.healthy), initializeTimeout: 2, log: log, launchGate: gate)
        }, log: { logs.value += [$0] })
        v.result.value = false   // identity unchanged: locate() passes on the pass, the launch gate fails
        let status = await backend.status()
        XCTAssertEqual(status, .needsSetup("chrome_invalid_signature"))
        XCTAssertEqual(logs.value, ["browser: chrome_check_failed class=chrome_invalid_signature"])
        // The same through call(): setupLost, and the line is logged again.
        v.result.value = true
        XCTAssertNil(launch(locator))
        v.result.value = false
        do { _ = try await backend.call("browser_navigate", arguments: .object([:])); XCTFail("must throw") }
        catch let e as BrowserBackendError { XCTAssertEqual(e, BrowserBackendError("chrome_invalid_signature", setupLost: true)) }
        XCTAssertEqual(logs.value.count, 2)
        XCTAssertEqual(logs.value.last, "browser: chrome_check_failed class=chrome_invalid_signature")
        XCTAssertFalse(logs.value.joined().contains(chrome.app.path), "no path in a log line")
    }

    func testAChangeDuringTheLaunchCheckIsLoggedAndRetriedThroughTheBackend() async throws {
        let v = HookChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        let logs = MutableBox<[String]>([])
        let backend = PlaywrightBackend(managed: locator, makeTransport: { spec, gate, log in
            ManagedPlaywrightTransport(spec: spec, launcher: FakeLauncher(.healthy), initializeTimeout: 2, log: log, launchGate: gate)
        }, log: { logs.value += [$0] })
        // A bundle that keeps changing: every launch-time check sees another identity, so every launch is refused.
        let swaps = MutableBox(0)
        v.onVerify.value = { swaps.value += 1; try? self.touch(chrome.executable, TimeInterval(3_000_000 + swaps.value)) }
        let retry = "browser: chrome_check_retry class=chrome_changed_during_check"
        let status = await backend.status()
        XCTAssertEqual(status, .unavailable("chrome_changed_during_check"))
        let tools = await backend.tools()
        XCTAssertEqual(tools, [])
        do { _ = try await backend.call("browser_navigate", arguments: .object([:])); XCTFail("must throw") }
        catch let e as BrowserBackendError {
            XCTAssertEqual(e, BrowserBackendError("chrome_changed_during_check"), "retryable: never setupLost")
        }
        XCTAssertEqual(logs.value, [retry, retry, retry])
        XCTAssertFalse(logs.value.joined().contains(chrome.app.path), "no path in a log line")
        // A stable bundle again: the next call needs no setup step, it launches.
        v.onVerify.value = nil
        let again = await backend.status()
        XCTAssertEqual(again, .ready)
    }

    func testASpecForTheUsersChromeIsNeverLaunchedWithoutTheGate() async throws {
        let v = StubChromeVerifier()
        let (tree, _, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        guard case .success(let spec) = locator.locate() else { return XCTFail() }
        XCTAssertNotNil(spec.chromeAppPath)
        let launcher = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: spec, launcher: launcher, initializeTimeout: 2)   // no gate
        do { try await t.healthCheck(); XCTFail("must refuse") }
        catch let e as PlaywrightTransportError { XCTAssertEqual(e.errorClass, "chrome_gate_missing") }
        XCTAssertEqual(launcher.launches, 0, "nothing was launched")
        // F3: a nil-Chrome (downloaded Chromium) spec without a gate also fails closed (#208).
        let plain = ManagedLaunchSpec(executable: "/bin/false", arguments: [], environment: [:], workingDirectory: "/tmp")
        let plainNoGate = ManagedPlaywrightTransport(spec: plain, launcher: launcher, initializeTimeout: 2)
        do { try await plainNoGate.healthCheck(); XCTFail("must refuse") }
        catch let e as PlaywrightTransportError { XCTAssertEqual(e.errorClass, "chrome_gate_missing") }
        XCTAssertEqual(launcher.launches, 0, "nothing was launched without a gate")
        try await ManagedPlaywrightTransport(spec: plain, launcher: launcher, initializeTimeout: 2,
                                             launchGate: { _ in nil }).healthCheck()
        XCTAssertEqual(launcher.launches, 1)
    }

    func testOneBundleHasOneKeyWhateverTheSpellingInInstallJson() throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        let odd = chrome.applications.path + "/./../Applications/Google Chrome.app/"
        XCTAssertNotEqual(odd, chrome.app.path)
        let record = "{\"version\":\"1.0\",\"chromiumExecutable\":\"chromium/chrome\","
            + "\"systemChrome\":{\"appPath\":\"\(odd)\",\"versionAtConsent\":\"157.0.8103.79\"}}"
        try record.write(to: tree.root.appendingPathComponent("install.json"), atomically: true, encoding: .utf8)
        guard case .success(let spec) = locator.locate() else { return XCTFail() }
        XCTAssertEqual(spec.chromeAppPath, chrome.app.path, "the spec carries the standardized path")
        // A gate given another spelling of the same bundle and the locator's own key meet in the same slot.
        XCTAssertNil(locator.checkAtLaunch(.before, chromeAppPath: odd))
        _ = locator.checkAtLaunch(.succeeded, chromeAppPath: chrome.app.path)
        let n = v.calls.value
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, n, "the pass made through one spelling is found through the other")
    }

    func testTheFailureIsLoggedAndReturnedByTheBackendOnARecheck() async throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        XCTAssertNil(launch(locator))
        let logs = MutableBox<[String]>([])
        let backend = PlaywrightBackend(managed: locator, log: { logs.value += [$0] })
        v.result.value = false
        try touch(chrome.executable, 1_000_000)
        do { _ = try await backend.call("browser_navigate", arguments: .object([:])); XCTFail("must throw") }
        catch let e as BrowserBackendError {
            XCTAssertEqual(e, BrowserBackendError("chrome_invalid_signature", setupLost: true))
        }
        XCTAssertTrue(logs.value.contains("browser: chrome_check_failed class=chrome_invalid_signature"), "\(logs.value)")
        XCTAssertFalse(logs.value.joined().contains(chrome.app.path), "no path in a log line")
    }

    func testTheLaunchGateChecksTheChromeOfTheSpecEvenWhenTheRecordChangedAfterLocate() async throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        guard case .success(let spec) = locator.locate() else { return XCTFail() }
        XCTAssertEqual(spec.chromeAppPath, chrome.app.path)
        locator.forgetChromeCheck()
        // install.json is gone after locate(): the gate does not read it, it checks the Chrome the spec launches.
        try FileManager.default.removeItem(at: tree.root.appendingPathComponent("install.json"))
        let launcher = FakeLauncher(.healthy)
        let base = v.calls.value
        let t = ManagedPlaywrightTransport(spec: spec, launcher: launcher, initializeTimeout: 2, launchGate: locator.launchGate(for: spec))
        try await t.healthCheck()
        XCTAssertEqual(v.calls.value, base + 1, "the spec's Chrome was checked in full")
        await t.shutdown()
        // A failing check of that Chrome stops the launch; there is no unchecked launch.
        v.result.value = false
        let t2 = ManagedPlaywrightTransport(spec: spec, launcher: launcher, initializeTimeout: 2, launchGate: locator.launchGate(for: spec))
        do { try await t2.healthCheck(); XCTFail("must throw") }
        catch let e as PlaywrightTransportError { XCTAssertEqual(e.errorClass, "chrome_invalid_signature") }
        XCTAssertEqual(launcher.launches, 1)
    }

    func testAChromeUpdateWhileTheChildRunsCostsOneFullCheck() async throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        let launcher = FakeLauncher(.healthy)
        let backend = PlaywrightBackend(managed: locator, makeTransport: { spec, gate, log in
            ManagedPlaywrightTransport(spec: spec, launcher: launcher, initializeTimeout: 2, log: log, launchGate: gate)
        }, log: { _ in })
        let first = await backend.status()
        XCTAssertEqual(first, .ready)
        XCTAssertEqual(v.calls.value, 1, "locate() and the first launch: one full check")
        // Chrome updates itself in place: same path, so the spec and the running child stay.
        try touch(chrome.executable, 4_000_000)
        for _ in 0..<4 { _ = await backend.status() }
        XCTAssertEqual(v.calls.value, 2, "one full check of the updated bundle, then its identity stands")
        XCTAssertEqual(launcher.launches, 1, "the running child is kept")
        await backend.shutdown()
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 3, "without a standing launch locate() checks in full")
        _ = locator.locate()
        XCTAssertEqual(v.calls.value, 4, "and what it checked is not reusable by the next locate()")
    }

    private func makeOwned(_ tree: InstallTree, _ chrome: FakeChromeBundle, systemChrome: Bool = true, manifestId: Bool = true) throws {
        let manifestField = manifestId ? ",\"manifestId\":\"1.0\"" : ""
        let chromeField = systemChrome ? ",\"systemChrome\":{\"appPath\":\"\(chrome.app.path)\",\"versionAtConsent\":\"157.0.8103.79\"}" : ""
        try "{\"version\":\"1.0\",\"chromiumExecutable\":\"chromium/chrome\"\(manifestField)\(chromeField)}"
            .write(to: tree.root.appendingPathComponent("install.json"), atomically: true, encoding: .utf8)
        FileManager.default.createFile(
            atPath: tree.root.appendingPathComponent("1.0/\(PlaywrightInstaller.ownershipMarker)").path,
            contents: Data()
        )
    }

    func testRemoveInvalidatesPreRemovalLaunchGateBeforeStopManaged() async throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        try makeOwned(tree, chrome)
        guard case .success(let spec) = locator.locate() else { return XCTFail() }
        let gate = locator.launchGate(for: spec)

        let gateActor = StopManagedGate()
        let installer = PlaywrightInstaller.standard(
            root: tree.root,
            stopManaged: { await gateActor.pause() },
            invalidateLaunch: { await locator.invalidateAndDrain() },
            endRemoval: { locator.endRemoval() },
            verifyServing: { false },
            onRemoved: {},
            log: { _ in }
        )

        let removeTask = Task { await installer.remove() }
        await gateActor.waitUntilEntered()

        // F3: owned record means remove() actually unlinks install.json before stopManaged().
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("install.json").path))

        // While remove() is paused inside stopManaged(), an in-flight transport holding a
        // pre-removal spec + launchGate must be refused before spawning a child (#208).
        let launcher = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(
            spec: spec,
            launcher: launcher,
            initializeTimeout: 2,
            launchGate: gate
        )
        do {
            try await t.healthCheck()
            XCTFail("expected launchGate to refuse pre-removal spec")
        } catch let e as PlaywrightTransportError {
            XCTAssertEqual(e.errorClass, "playwright_not_installed")
        }
        XCTAssertEqual(launcher.launches, 0)

        await gateActor.release()
        let result = await removeTask.value
        if case .failure(let err) = result {
            XCTFail("expected remove() to succeed, got \(err)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("1.0").path))
    }

    func testRemoveInvalidatesSpecBeforeLaunchGateIsBuilt() async throws {
        let v = StubChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        try makeOwned(tree, chrome)
        guard case .success(let spec) = locator.locate() else { return XCTFail() }

        // F1: invalidate() runs after locate() obtained spec, BEFORE launchGate(for: spec) is built.
        locator.invalidate()
        let gate = locator.launchGate(for: spec)

        let launcher = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(
            spec: spec,
            launcher: launcher,
            initializeTimeout: 2,
            launchGate: gate
        )
        do {
            try await t.healthCheck()
            XCTFail("expected launchGate built from stale spec to refuse launch")
        } catch let e as PlaywrightTransportError {
            XCTAssertEqual(e.errorClass, "playwright_not_installed")
        }
        XCTAssertEqual(launcher.launches, 0)
    }

    func testRemoveDuringBeforeCheckDrainsAndRefusesLaunch() async throws {
        let v = HookChromeVerifier()
        let (tree, chrome, locator) = try setup(v)
        defer { withExtendedLifetime(tree) {} }
        try makeOwned(tree, chrome)
        guard case .success(let spec) = locator.locate() else { return XCTFail() }
        // Clear pending so .before runs the full chrome.check() rather than taking over locate()'s pending pass.
        locator.forgetChromeCheck()

        let enteredCheck = DispatchSemaphore(value: 0)
        let releaseCheck = DispatchSemaphore(value: 0)
        let signaledOnce = MutableBox(false)
        v.onVerify.value = {
            if !signaledOnce.value {
                signaledOnce.value = true
                enteredCheck.signal()
                releaseCheck.wait()
            }
        }

        let launcher = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(
            spec: spec,
            launcher: launcher,
            initializeTimeout: 2,
            launchGate: locator.launchGate(for: spec)
        )

        let launchTask = Task {
            try await t.healthCheck()
        }

        // Wait until .before is mid-check inside chrome.check().
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                enteredCheck.wait()
                cont.resume()
            }
        }

        let drainWaitGate = StopManagedGate()
        locator.onDrainWait = { Task { await drainWaitGate.markEntered() } }
        let stopEntered = MutableBox(false)
        let installer = PlaywrightInstaller.standard(
            root: tree.root,
            stopManaged: { stopEntered.value = true },
            invalidateLaunch: { await locator.invalidateAndDrain() },
            endRemoval: { locator.endRemoval() },
            verifyServing: { false },
            onRemoved: {},
            log: { _ in }
        )

        let removeTask = Task { await installer.remove() }
        await drainWaitGate.waitUntilEntered()
        // install.json is unlinked before drain so locate() cannot mint a post-invalidation spec, while
        // stopManaged() and the version directory remain blocked until the in-flight .before drains.
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("install.json").path))
        XCTAssertFalse(stopEntered.value)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("1.0").path))

        // Let .before finish chrome.check(); it must observe the bumped generation and refuse without spawning.
        releaseCheck.signal()
        do {
            try await launchTask.value
            XCTFail("expected mid-.before invalidation to refuse launch")
        } catch let e as PlaywrightTransportError {
            XCTAssertEqual(e.errorClass, "playwright_not_installed")
        }
        XCTAssertEqual(launcher.launches, 0)

        let removeResult = await removeTask.value
        if case .failure(let err) = removeResult {
            XCTFail("expected remove() to succeed, got \(err)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("install.json").path))
    }

    func testNilChromeRemoveAfterBeforeCheckDrainsAndRefusesLaunch() async throws {
        let (tree, chrome, locator) = try setup(StubChromeVerifier())
        defer { withExtendedLifetime(tree) {} }
        try makeOwned(tree, chrome, systemChrome: false)
        guard case .success(let spec) = locator.locate() else { return XCTFail() }
        XCTAssertNil(spec.chromeAppPath)

        let enteredNilChrome = DispatchSemaphore(value: 0)
        let releaseNilChrome = DispatchSemaphore(value: 0)
        let pausedOnce = MutableBox(false)
        locator.onNilChromeBeforeRevalidate = {
            if !pausedOnce.value {
                pausedOnce.value = true
                enteredNilChrome.signal()
                releaseNilChrome.wait()
            }
        }
        let drainWaitGate = StopManagedGate()
        locator.onDrainWait = { Task { await drainWaitGate.markEntered() } }

        let launcher = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(
            spec: spec,
            launcher: launcher,
            initializeTimeout: 2,
            launchGate: locator.launchGate(for: spec)
        )
        let launchTask = Task {
            try await t.healthCheck()
        }

        // Wait until .before has entered the nil-Chrome branch (before revalidation).
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                enteredNilChrome.wait()
                cont.resume()
            }
        }

        let stopEntered = MutableBox(false)
        let installer = PlaywrightInstaller.standard(
            root: tree.root,
            stopManaged: { stopEntered.value = true },
            invalidateLaunch: { await locator.invalidateAndDrain() },
            endRemoval: { locator.endRemoval() },
            verifyServing: { false },
            onRemoved: {},
            log: { _ in }
        )

        let removeTask = Task { await installer.remove() }
        await drainWaitGate.waitUntilEntered()
        XCTAssertFalse(stopEntered.value, "remove() must wait for in-flight nil-Chrome .before to drain")

        // Resume nil-Chrome .before; it must observe the bumped generation and refuse without spawning.
        releaseNilChrome.signal()
        do {
            try await launchTask.value
            XCTFail("expected mid-.before invalidation on nil-Chrome path to refuse launch")
        } catch let e as PlaywrightTransportError {
            XCTAssertEqual(e.errorClass, "playwright_not_installed")
        }
        XCTAssertEqual(launcher.launches, 0)

        let removeResult = await removeTask.value
        if case .failure(let err) = removeResult {
            XCTFail("expected remove() to succeed, got \(err)")
        }
        XCTAssertTrue(stopEntered.value)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("install.json").path))
    }

    func testLocateDuringRemoveInvalidateCannotMintLaunchableSpec() async throws {
        let (tree, chrome, locator) = try setup(StubChromeVerifier())
        defer { withExtendedLifetime(tree) {} }
        try makeOwned(tree, chrome)
        guard case .success(let preSpec) = locator.locate() else { return XCTFail() }

        let postDrainGate = StopManagedGate()
        let installer = PlaywrightInstaller.standard(
            root: tree.root,
            stopManaged: {},
            invalidateLaunch: {
                await locator.invalidateAndDrain()
                await postDrainGate.pause()
            },
            endRemoval: { locator.endRemoval() },
            verifyServing: { false },
            onRemoved: {},
            log: { _ in }
        )

        let removeTask = Task { await installer.remove() }
        await postDrainGate.waitUntilEntered()

        // On the owned path, install.json is unlinked before invalidateAndDrain() runs.
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("install.json").path))
        // F1: during remove() after invalidateAndDrain() returns, locate() must fail closed.
        switch locator.locate() {
        case .success:
            XCTFail("locate() must not mint a new spec once removal has begun")
        case .failure(let err):
            XCTAssertEqual(err.errorClass, "playwright_not_installed")
        }

        await postDrainGate.release()
        let removeResult = await removeTask.value
        if case .failure(let err) = removeResult {
            XCTFail("expected remove() to succeed, got \(err)")
        }

        let launcher = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(
            spec: preSpec,
            launcher: launcher,
            initializeTimeout: 2,
            launchGate: locator.launchGate(for: preSpec)
        )
        do {
            try await t.healthCheck()
            XCTFail("expected pre-removal spec to be refused after remove()")
        } catch let e as PlaywrightTransportError {
            XCTAssertEqual(e.errorClass, "playwright_not_installed")
        }
        XCTAssertEqual(launcher.launches, 0)
    }

    func testOwnsRootFalseRemoveDuringStopManagedCannotMintOrLaunchSpec() async throws {
        let (tree, chrome, locator) = try setup(StubChromeVerifier())
        defer { withExtendedLifetime(tree) {} }
        // ownsRoot == false: install.json lacks manifestId, while version dir 1.0 carries .oab-owned.
        try makeOwned(tree, chrome, systemChrome: false, manifestId: false)
        guard case .success(let preSpec) = locator.locate() else { return XCTFail() }

        let stopGate = StopManagedGate()
        let installer = PlaywrightInstaller.standard(
            root: tree.root,
            stopManaged: { await stopGate.pause() },
            invalidateLaunch: { await locator.invalidateAndDrain() },
            endRemoval: { locator.endRemoval() },
            verifyServing: { false },
            onRemoved: {},
            log: { _ in }
        )

        let removeTask = Task { await installer.remove() }
        await stopGate.waitUntilEntered()

        // install.json is still on disk (ownsRoot == false), yet locate() must fail closed during remove().
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("install.json").path))
        let launcher = FakeLauncher(.healthy)
        switch locator.locate() {
        case .success(let midSpec):
            let t = ManagedPlaywrightTransport(
                spec: midSpec,
                launcher: launcher,
                initializeTimeout: 2,
                launchGate: locator.launchGate(for: midSpec)
            )
            try? await t.healthCheck()
            XCTFail("locate() must not mint a launchable spec during ownsRoot == false remove()")
        case .failure(let err):
            XCTAssertEqual(err.errorClass, "playwright_not_installed")
        }

        // A pre-removal spec is also refused by its gate.
        let preTransport = ManagedPlaywrightTransport(
            spec: preSpec,
            launcher: launcher,
            initializeTimeout: 2,
            launchGate: locator.launchGate(for: preSpec)
        )
        do {
            try await preTransport.healthCheck()
            XCTFail("expected pre-removal spec to be refused during ownsRoot == false remove()")
        } catch let e as PlaywrightTransportError {
            XCTAssertEqual(e.errorClass, "playwright_not_installed")
        }
        XCTAssertEqual(launcher.launches, 0)

        await stopGate.release()
        let removeResult = await removeTask.value
        if case .failure(let err) = removeResult {
            XCTFail("expected remove() to succeed, got \(err)")
        }
        // Marked version dir 1.0 was deleted; install.json stayed (ownsRoot == false).
        XCTAssertFalse(FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("1.0").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.root.appendingPathComponent("install.json").path))
        if case .success = locator.locate() {
            XCTFail("locate() must fail after marked version directory is deleted")
        }
        // endRemoval() cleared the removal-in-progress state so a subsequent install can be located.
        let freshTree = try InstallTree()
        defer { withExtendedLifetime(freshTree) {} }
        try FileManager.default.copyItem(at: freshTree.root.appendingPathComponent("1.0"), to: tree.root.appendingPathComponent("1.0"))
        try makeOwned(tree, chrome, systemChrome: false, manifestId: true)
        if case .failure(let err) = locator.locate() {
            XCTFail("expected locate() to succeed after next install, got \(err)")
        }
    }

    func testBackendManagedTransportForReentrancyDuringRemoveRefusesLaunch() async throws {
        let (tree, chrome, locator) = try setup(StubChromeVerifier())
        defer { withExtendedLifetime(tree) {} }
        try makeOwned(tree, chrome, systemChrome: false)

        let oldShutdownGate = StopManagedGate()
        let oldTransport = PausingShutdownTransport(shutdownGate: oldShutdownGate)
        let launcher = FakeLauncher(.healthy)
        let transportIndex = MutableBox(0)

        let backend = PlaywrightBackend(
            managed: locator,
            makeTransport: { spec, gate, _ in
                let idx = transportIndex.value
                transportIndex.value = idx + 1
                if idx == 0 { return oldTransport }
                return ManagedPlaywrightTransport(spec: spec, launcher: launcher, initializeTimeout: 2, launchGate: gate)
            },
            log: { _ in }
        )

        // First status() caches oldTransport for the nil-Chrome spec.
        let initialStatus = await backend.status()
        XCTAssertEqual(initialStatus, .ready)

        // Change install.json to systemChrome so the next managedTransportFor() sees spec != old.spec and
        // suspends at `await old.transport.shutdown()`.
        try makeOwned(tree, chrome, systemChrome: true)
        let statusTask = Task { await backend.status() }
        await oldShutdownGate.waitUntilEntered()

        // While managedTransportFor() is suspended across await old.transport.shutdown(), run remove().
        let drainedGate = StopManagedGate()
        let installer = PlaywrightInstaller.standard(
            root: tree.root,
            stopManaged: { await backend.shutdown() },
            invalidateLaunch: {
                await locator.invalidateAndDrain()
                await drainedGate.markEntered()
            },
            endRemoval: { locator.endRemoval() },
            verifyServing: { false },
            onRemoved: {},
            log: { _ in }
        )
        let removeTask = Task { await installer.remove() }
        await drainedGate.waitUntilEntered()

        // Resume oldTransport.shutdown(); both backend.status() and backend.shutdown() proceed.
        await oldShutdownGate.release()
        let statusAfterRemove = await statusTask.value
        XCTAssertEqual(statusAfterRemove, .unavailable("playwright_not_installed"))
        XCTAssertEqual(launcher.launches, 0)
        let laterStatus = await backend.status()
        XCTAssertEqual(laterStatus, .needsSetup("playwright_not_installed"))
        XCTAssertEqual(launcher.launches, 0)

        let removeResult = await removeTask.value
        if case .failure(let err) = removeResult {
            XCTFail("expected remove() to succeed, got \(err)")
        }
    }

    func testNilChromeSpecWithoutLaunchGateRefusesAfterRemove() async throws {
        let (tree, chrome, locator) = try setup(StubChromeVerifier())
        defer { withExtendedLifetime(tree) {} }
        try makeOwned(tree, chrome, systemChrome: false)
        guard case .success(let spec) = locator.locate() else { return XCTFail() }
        XCTAssertNil(spec.chromeAppPath)

        let installer = PlaywrightInstaller.standard(
            root: tree.root,
            stopManaged: {},
            invalidateLaunch: { await locator.invalidateAndDrain() },
            endRemoval: { locator.endRemoval() },
            verifyServing: { false },
            onRemoved: {},
            log: { _ in }
        )
        let removeResult = await installer.remove()
        if case .failure(let err) = removeResult {
            XCTFail("expected remove() to succeed, got \(err)")
        }

        let launcher = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: spec, launcher: launcher, initializeTimeout: 2, launchGate: nil)
        do {
            try await t.healthCheck()
            XCTFail("expected nil-Chrome spec without launchGate to fail closed")
        } catch let e as PlaywrightTransportError {
            XCTAssertEqual(e.errorClass, "chrome_gate_missing")
        }
        XCTAssertEqual(launcher.launches, 0)
    }

    func testLaunchGateRefusesNilGenerationSpec() async throws {
        let (tree, _, locator) = try setup(StubChromeVerifier())
        defer { withExtendedLifetime(tree) {} }
        let spec = ManagedLaunchSpec(executable: "/bin/false", arguments: [], environment: [:], workingDirectory: "/tmp",
                                     chromeAppPath: nil, locatorGeneration: nil)
        locator.invalidate()
        let gate = locator.launchGate(for: spec)
        XCTAssertEqual(gate(.before)?.errorClass, "playwright_not_installed")

        let launcher = FakeLauncher(.healthy)
        let t = ManagedPlaywrightTransport(spec: spec, launcher: launcher, initializeTimeout: 2, launchGate: gate)
        do {
            try await t.healthCheck()
            XCTFail("expected nil-generation spec to be refused by launchGate(for:)")
        } catch let e as PlaywrightTransportError {
            XCTAssertEqual(e.errorClass, "playwright_not_installed")
        }
        XCTAssertEqual(launcher.launches, 0)
    }
}

private final class PausingShutdownTransport: PlaywrightTransport, @unchecked Sendable {
    private let shutdownGate: StopManagedGate
    init(shutdownGate: StopManagedGate) { self.shutdownGate = shutdownGate }
    func healthCheck() async throws {}
    func listTools() async throws -> [JSONValue] { [] }
    func callTool(_ name: String, arguments: JSONValue) async throws -> JSONValue { .object([:]) }
    func shutdown() async { await shutdownGate.pause() }
}

private actor StopManagedGate {
    private var entered = false
    private var released = false
    private var enteredConts: [CheckedContinuation<Void, Never>] = []
    private var releaseConts: [CheckedContinuation<Void, Never>] = []

    func markEntered() {
        entered = true
        let conts = enteredConts
        enteredConts.removeAll()
        for c in conts { c.resume() }
    }

    func pause() async {
        markEntered()
        if released { return }
        await withCheckedContinuation { cont in
            if released { cont.resume() } else { releaseConts.append(cont) }
        }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { cont in
            enteredConts.append(cont)
        }
    }

    func release() {
        released = true
        let conts = releaseConts
        releaseConts.removeAll()
        for c in conts { c.resume() }
    }
}

@MainActor
final class InstalledChromeFlowTests: InstallerTestCase {
    private lazy var chrome: FakeChromeBundle = {
        let b = try! FakeChromeBundle()
        addTeardownBlock { b.tmp.remove() }
        return b
    }()

    private func controller(_ installer: PlaywrightInstaller, logs: MutableBox<[String]> = MutableBox([])) -> BrowserToolsController {
        let name = "oab-chrome-test-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return BrowserToolsController(installer: installer, store: BrowserToolsStore(defaults: UserDefaults(suiteName: name)!),
                                      signIn: { _, _ in .null }, log: { logs.value += [$0] })
    }

    private func scriptedDownloader(_ fx: FakeInstallFixture) -> ScriptedDownloader {
        ScriptedDownloader(inner: URLSessionArtifactDownloader(policy: DownloadPolicy(allowedHosts: Set(fx.manifest.hosts), allowLoopbackHTTP: true), requestTimeout: 10))
    }

    private func refusingDownloader(_ fx: FakeInstallFixture) -> ScriptedDownloader {
        let d = scriptedDownloader(fx)
        d.failFirst.value = .launchRefused
        return d
    }

    private func finish(_ c: BrowserToolsController, _ start: (@escaping (Result<PlaywrightInstallState, PlaywrightInstallFailure>, BrowserPageStep) -> Void) -> Bool) async -> Result<PlaywrightInstallState, PlaywrightInstallFailure>? {
        let out = MutableBox<Result<PlaywrightInstallState, PlaywrightInstallFailure>?>(nil)
        XCTAssertTrue(start { r, _ in out.value = r })
        _ = await waitFor { out.value != nil }
        return out.value
    }

    /// A controller whose first install is refused by macOS (simulated at the downloader), with the fake Chrome present.
    private func refusedController(fx: FakeInstallFixture, verifier: StubChromeVerifier = StubChromeVerifier(),
                                   logs: MutableBox<[String]> = MutableBox([]), chromePresent: Bool = true)
        async -> (BrowserToolsController, PlaywrightInstaller)? {
        let dl = refusingDownloader(fx)
        let checker: any InstalledChromeChecking = chromePresent ? chrome.checker(verifier)
            : InstalledChromeChecker(directories: [chrome.tmp.dir("Empty")], verifier: verifier)
        let installer = fx.installer(root: root, logs: logs, downloader: dl, chromeChecker: checker)
        let c = controller(installer, logs: logs)
        let r = await finish(c) { c.startInstall(finished: $0) }
        guard case .failure(.launchRefused)? = r else { XCTFail("expected launchRefused, got \(String(describing: r))"); return nil }
        return (c, installer)
    }

    // MARK: the offer

    func testLaunchRefusedWithChromeOffersRetryContinueWithoutAndUseMyInstalledChrome() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, _) = await refusedController(fx: fx) else { return }
        let f = c.model.footer
        XCTAssertTrue(f.showsRetry); XCTAssertTrue(f.showsContinueWithout); XCTAssertTrue(f.showsUseInstalledChrome)
        XCTAssertFalse(f.showsContinue); XCTAssertFalse(f.showsCancel); XCTAssertFalse(f.showsSignIn)
        XCTAssertEqual(c.model.failure, .launchRefused)
    }

    func testLaunchRefusedWithoutChromeOffersOnlyRetryAndContinueWithout() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, _) = await refusedController(fx: fx, chromePresent: false) else { return }
        XCTAssertFalse(c.model.footer.showsUseInstalledChrome)
        XCTAssertTrue(c.model.footer.showsRetry); XCTAssertTrue(c.model.footer.showsContinueWithout)
        XCTAssertNil(c.requestChromeConsent(), "no button, no consent step")
    }

    func testNoOtherFailureEverOffersChrome() {
        let failures: [PlaywrightInstallFailure] = [
            .offline, .interrupted, .tls, .digestMismatch, .notEnoughDisk(needed: 2, available: 1), .archiveRejected, .nodeSignature,
            .lockHeld, .healthCheckFailed, .other("x_y"), .other("chrome_too_old"), .other("launch_refused")]
        for f in failures {
            var m = BrowserPageModel(installState: .notInstalled)
            m.setChromeDetected(true)
            XCTAssertTrue(m.continuePressed() == .startInstall)
            _ = m.finished(.failure(f))
            XCTAssertFalse(m.footer.showsUseInstalledChrome, "\(f)")
            XCTAssertFalse(m.useInstalledChromePressed(), "\(f)")
        }
        var m = BrowserPageModel(installState: .notInstalled)
        m.setChromeDetected(true)
        XCTAssertFalse(m.footer.showsUseInstalledChrome, "not offered before any failure")
        _ = m.continuePressed(); _ = m.finished(.failure(.launchRefused))
        XCTAssertTrue(m.footer.showsUseInstalledChrome)
    }

    // MARK: consent

    func testChoosingItOnlyShowsTheConsentAndCancelLeavesEverythingAsItWas() async throws {
        let fx = try FakeInstallFixture()
        let logs = MutableBox<[String]>([])
        guard let (c, installer) = await refusedController(fx: fx, logs: logs) else { return }
        let before = c.model
        let requestsBefore = fx.requested.value

        guard case .consent(let title, let text, let found)? = c.requestChromeConsent(home: "/Users/someone") else { return XCTFail() }
        XCTAssertEqual(title, "Use your installed Google Chrome?")
        XCTAssertEqual(found.appPath, chrome.app.path)
        XCTAssertTrue(c.model.chromeConsentOpen)
        // Nothing is launched, downloaded or recorded while the consent step shows.
        assertNothingInstalled()
        XCTAssertEqual(fx.requested.value, requestsBefore)
        XCTAssertEqual(installer.state(), .notInstalled)

        c.cancelChromeConsent()
        XCTAssertEqual(c.model, before, "cancel returns to the failure state unchanged")
        XCTAssertFalse(c.confirmChromeConsent { _, _ in }, "a confirm without an open consent step does nothing")
        assertNothingInstalled()
        XCTAssertTrue(text.contains("157.0.8103.79"))
        XCTAssertTrue(logs.value.contains("browser: chrome_consent_shown"))
        XCTAssertTrue(logs.value.contains("browser: chrome_consent_cancelled"))
    }

    func testTheConsentTextSaysWhatChangesAndNeverClaimsPinningOrADigestForChrome() {
        let p = PlaywrightInstallPlan(manifest: .embedded, arch: .arm64, root: URL(fileURLWithPath: "/Users/someone/Library/Application Support/oab-computer/playwright"))
        let c = InstalledChrome(appPath: "/Applications/Google Chrome.app", executablePath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", version: "157.0.1", major: 157)
        let t = WizardCopy.chromeConsent(plan: p, chrome: c, home: "/Users/someone")
        XCTAssertTrue(t.contains("does not pin the version of your Chrome and does not check a digest of it"), t)
        XCTAssertTrue(t.contains("own separate browser profile"), t)
        XCTAssertTrue(t.contains("~/Library/Application Support/oab-computer/playwright/profile"), t)
        XCTAssertTrue(t.contains("Your Chrome profile, bookmarks and sign-ins are never used or changed"), t)
        XCTAssertTrue(t.contains("signed by Google LLC"), t)
        XCTAssertTrue(t.contains("Chromium is not downloaded"), t)
        XCTAssertTrue(t.contains(WizardCopy.megabytes(p.chromeDownloadBytes)), t)
        XCTAssertTrue(t.contains("never copies, changes or deletes Chrome"), t)
        XCTAssertTrue(t.contains("Nothing is installed until you press the button below"), t)
        XCTAssertTrue(t.contains("157.0.1"), t)
        XCTAssertLessThan(p.chromeDownloadBytes, p.downloadBytes, "the Chromium archive is not part of this download")
        for line in [t, WizardCopy.chromeStatusLine(version: "157.0.1"), WizardCopy.browserChromeInstalledNote,
                     WizardCopy.updatePromptChrome(installed: "a", plan: p, home: "/Users/someone")] {
            XCTAssertFalse(line.lowercased().contains("pinned and"), line)
            XCTAssertFalse(line.lowercased().contains("verified chrome"), line)
        }
        XCTAssertTrue(WizardCopy.chromeStatusLine(version: "157.0.1").contains("not pinned, no digest checked"))
    }

    func testEveryChromeProblemHasItsOwnMessageAndNothingIsConsentedWhenCheckingFails() async throws {
        let problems: [InstalledChromeProblem] = [.notFound, .notGoogleChrome, .invalidSignature, .tooOld(found: 1, minimum: 120), .unreadable]
        for p in problems {
            XCTAssertFalse(WizardCopy.chromeProblem(p).isEmpty)
            XCTAssertNotNil(WizardCopy.chromeFailureMessage(p.errorClass), p.errorClass)
            XCTAssertTrue(InstalledChromeProblem.classes.contains(p.errorClass))
        }
        let fx = try FakeInstallFixture()
        let v = StubChromeVerifier()
        guard let (c, installer) = await refusedController(fx: fx, verifier: v) else { return }
        v.result.value = false
        guard case .problem(let p)? = c.requestChromeConsent() else { return XCTFail() }
        XCTAssertEqual(p, .invalidSignature)
        XCTAssertFalse(c.model.chromeConsentOpen, "no consent step for a Chrome that failed its check")
        XCTAssertEqual(c.model.failure, .launchRefused, "the failure state is unchanged")
        XCTAssertEqual(installer.state(), .notInstalled)
        assertNothingInstalled()
    }

    // MARK: after consent

    func testAfterConsentThePinnedPartsAreInstalledNoChromiumIsDownloadedAndTheChoiceIsRecorded() async throws {
        let fx = try FakeInstallFixture()
        let logs = MutableBox<[String]>([])
        guard let (c, installer) = await refusedController(fx: fx, logs: logs) else { return }
        XCTAssertNotNil(c.requestChromeConsent())
        let out = MutableBox<Result<PlaywrightInstallState, PlaywrightInstallFailure>?>(nil)
        XCTAssertTrue(c.confirmChromeConsent { r, _ in out.value = r })
        _ = await waitFor { out.value != nil }
        guard case .success(.installed(let id, _, _))? = out.value else { return XCTFail("\(String(describing: out.value))") }
        XCTAssertEqual(id, fx.manifest.id)

        XCTAssertFalse(fx.requested.value.contains("/chromium.zip"), "the Chromium archive is not downloaded: \(fx.requested.value)")
        XCTAssertTrue(fx.requested.value.contains("/node.tgz"))
        XCTAssertEqual(installer.selectedEngine(), .installedChrome)
        XCTAssertEqual(installer.installedChromeSelection()?.appPath, chrome.app.path)
        XCTAssertEqual(installer.installedChromeSelection()?.versionAtConsent, "157.0.8103.79")
        XCTAssertTrue(c.model.usesInstalledChrome)
        XCTAssertEqual(c.model.phase, .installed(updateAvailable: false))
        // The installer's own ownership rules are unchanged: its record, its marked version folder, its data markers.
        let rec = try XCTUnwrap(installer.readRecord())
        XCTAssertTrue(installer.recordIsOurs(rec))
        XCTAssertTrue(installer.hasOwnershipMarker(rec.version))
        XCTAssertNil(rec.digests?.chromium, "no digest of Chrome is recorded: there is none")
        XCTAssertNil(rec.chromiumRevision)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(rec.version).appendingPathComponent("chromium").path))
        XCTAssertTrue(installer.hasDataMarker("profile"))
        XCTAssertTrue(logs.value.contains("browser: chrome_consent_confirmed"))
        XCTAssertTrue(logs.value.contains("browser: playwright_install_engine engine=installed_chrome"))
        let pattern = try NSRegularExpression(pattern: "^browser: [a-z_]+( [a-z]+=[A-Za-z0-9_.-]+)*$")
        for l in logs.value where l.hasPrefix("browser: ") {
            XCTAssertNotNil(pattern.firstMatch(in: l, range: NSRange(l.startIndex..., in: l)), l)
            XCTAssertFalse(l.contains("/"), "no paths or URLs in a log line: \(l)")
        }
    }

    func testTheChoiceSurvivesARestart() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, _) = await refusedController(fx: fx) else { return }
        XCTAssertNotNil(c.requestChromeConsent())
        let r = await finish(c) { c.confirmChromeConsent(finished: $0) }
        guard case .success? = r else { return XCTFail() }
        // A new installer and a new controller on the same folder, as after a restart.
        let again = fx.installer(root: root, chromeChecker: chrome.checker())
        XCTAssertEqual(again.selectedEngine(), .installedChrome)
        let c2 = controller(again)
        XCTAssertTrue(c2.model.usesInstalledChrome)
        XCTAssertEqual(c2.model.phase, .installed(updateAvailable: false))
        let loc = ManagedPlaywrightLocator(root: root, chrome: chrome.checker())
        XCTAssertEqual(loc.systemChromeSummary(), .systemChrome(version: "157.0.8103.79"))
    }

    func testConsentIsNeverInferredAPlainRetryOrASecondFailureStaysOnTheDownloadedChromium() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, installer) = await refusedController(fx: fx) else { return }
        // Retry is the downloaded Chromium, not Chrome.
        XCTAssertEqual(c.pageRetry(), .startInstall)
        let out = MutableBox<Result<PlaywrightInstallState, PlaywrightInstallFailure>?>(nil)
        c.runInstall { r, _ in out.value = r }
        _ = await waitFor { out.value != nil }
        guard case .success? = out.value else { return XCTFail() }
        XCTAssertEqual(installer.selectedEngine(), .downloadedChromium)
        XCTAssertNil(installer.installedChromeSelection())
        XCTAssertNil(installer.readRecord()?.systemChrome)
        XCTAssertTrue(fx.requested.value.contains("/chromium.zip"))
    }

    func testAnInstallThatDrivesChromeStopsBeforeAnyDownloadWhenChromeFailsItsCheck() async throws {
        let fx = try FakeInstallFixture()
        let v = StubChromeVerifier(false)
        let installer = fx.installer(root: root, chromeChecker: chrome.checker(v))
        let r = await installer.install(engine: .installedChrome) { _ in }
        XCTAssertEqual(r, .failure(.other("chrome_invalid_signature")))
        XCTAssertEqual(fx.requested.value, [], "nothing was downloaded")
        assertNothingInstalled()
        XCTAssertTrue(WizardCopy.installFailure(.other("chrome_invalid_signature")).contains("Google LLC"))
    }

    // MARK: ownership, remove, turn off

    func testRemoveDeletesOnlyWhatTheInstallerOwnsAndLeavesChromeByteForByte() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, _) = await refusedController(fx: fx) else { return }
        XCTAssertNotNil(c.requestChromeConsent())
        _ = await finish(c) { c.confirmChromeConsent(finished: $0) }
        let before = chrome.snapshot()
        try Data("mine".utf8).write(to: root.appendingPathComponent("keep.txt"))

        let outcome = await c.remove()

        XCTAssertEqual(outcome, .partial, "a file the installer did not create stays, and the outcome says so")
        XCTAssertEqual(c.installState, .notInstalled)
        XCTAssertNil(c.installer.selectedEngine(), "the choice was only a setting in install.json and is gone with it")
        XCTAssertFalse(c.model.usesInstalledChrome)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("keep.txt").path))
        XCTAssertEqual(chrome.snapshot(), before, "Chrome is untouched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: chrome.executable.path))
    }

    func testRemoveWithNothingElseInTheFolderIsFullAndChromeStays() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, _) = await refusedController(fx: fx) else { return }
        XCTAssertNotNil(c.requestChromeConsent())
        _ = await finish(c) { c.confirmChromeConsent(finished: $0) }
        let before = chrome.snapshot()
        let outcome = await c.remove()
        XCTAssertEqual(outcome, .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(chrome.snapshot(), before)
    }

    func testAForeignInstallJSONIsStillNeverReplacedByTheChromeInstall() async throws {
        let fx = try FakeInstallFixture()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let mine = Data("{\"version\":\"x\",\"chromiumExecutable\":\"y\"}".utf8)
        try mine.write(to: root.appendingPathComponent("install.json"))
        let installer = fx.installer(root: root, chromeChecker: chrome.checker())
        let r = await installer.install(engine: .installedChrome) { _ in }
        XCTAssertEqual(r, .failure(.other("foreign_install")))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("install.json")), mine)
    }

    func testTurningItOffGoesBackToTheDownloadedChromiumAndAFailedSwitchKeepsChrome() async throws {
        let fx = try FakeInstallFixture()
        let dl = refusingDownloader(fx)
        let installer = fx.installer(root: root, downloader: dl, chromeChecker: chrome.checker())
        let c = controller(installer)
        _ = await finish(c) { c.startInstall(finished: $0) }
        XCTAssertNotNil(c.requestChromeConsent())
        _ = await finish(c) { c.confirmChromeConsent(finished: $0) }
        XCTAssertEqual(installer.selectedEngine(), .installedChrome)
        let before = chrome.snapshot()

        // A failed switch (offline) leaves the installed-Chrome choice working.
        dl.failFirst.value = .offline
        let failed = await finish(c) { c.useDownloadedChromium(finished: $0) }
        XCTAssertEqual(failed, .failure(.offline))
        XCTAssertEqual(installer.selectedEngine(), .installedChrome)
        XCTAssertEqual(c.model.phase, .installed(updateAvailable: false))
        XCTAssertTrue(c.model.usesInstalledChrome)

        let ok = await finish(c) { c.useDownloadedChromium(finished: $0) }
        guard case .success? = ok else { return XCTFail("\(String(describing: ok))") }
        XCTAssertEqual(installer.selectedEngine(), .downloadedChromium)
        XCTAssertNil(installer.readRecord()?.systemChrome)
        XCTAssertFalse(c.model.usesInstalledChrome)
        XCTAssertTrue(fx.requested.value.contains("/chromium.zip"))
        XCTAssertEqual(chrome.snapshot(), before, "Chrome is untouched by turning it off")
        XCTAssertFalse(c.useDownloadedChromium { _, _ in }, "nothing to switch back from")
    }

    func testAnUpdateKeepsTheChosenBrowserAndDownloadsNoChromium() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, _) = await refusedController(fx: fx) else { return }
        XCTAssertNotNil(c.requestChromeConsent())
        _ = await finish(c) { c.confirmChromeConsent(finished: $0) }
        fx.requested.value = []
        // The app now carries a newer manifest.
        let newer = fx.installer(root: root, manifest: try fx.manifest(id: "mcpfixture-2"), chromeChecker: chrome.checker())
        let c2 = controller(newer)
        XCTAssertEqual(c2.model.phase, .installed(updateAvailable: true))
        let r = await finish(c2) { c2.startInstall(finished: $0) }
        guard case .success(.installed(let id, _, _))? = r else { return XCTFail("\(String(describing: r))") }
        XCTAssertEqual(id, "mcpfixture-2")
        XCTAssertEqual(newer.selectedEngine(), .installedChrome)
        XCTAssertFalse(fx.requested.value.contains("/chromium.zip"))
        XCTAssertEqual(newer.installedChromeSelection()?.appPath, chrome.app.path)
    }

    // MARK: every start

    func testTheLauncherReChecksChromeWhenTheIdentityChangesAndNeverDowngradesTheCheck() async throws {
        let fx = try FakeInstallFixture()
        let v = StubChromeVerifier()
        guard let (c, installer) = await refusedController(fx: fx, verifier: v) else { return }
        XCTAssertNotNil(c.requestChromeConsent())
        _ = await finish(c) { c.confirmChromeConsent(finished: $0) }
        XCTAssertEqual(installer.selectedEngine(), .installedChrome)

        let loc = ManagedPlaywrightLocator(root: root, chrome: chrome.checker(v))
        let base = v.calls.value
        guard case .success(let spec) = loc.locate() else { return XCTFail() }
        XCTAssertEqual(v.calls.value, base + 1, "a call that starts no child checks in full and remembers nothing")
        XCTAssertNil(loc.checkAtLaunch(.before, chromeAppPath: spec.chromeAppPath)); _ = loc.checkAtLaunch(.succeeded, chromeAppPath: spec.chromeAppPath)
        _ = loc.locate()
        XCTAssertEqual(v.calls.value, base + 1, "the launch took over the check; afterwards an unchanged identity is not checked again")
        XCTAssertTrue(spec.arguments.contains(chrome.executable.path))

        // Signature no longer valid: the browser tools stop until it passes again. There is no fall back to unchecked use.
        v.result.value = false
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: chrome.executable.path)
        guard case .failure(let e) = loc.locate() else { return XCTFail() }
        XCTAssertEqual(e.errorClass, "chrome_invalid_signature")
        v.result.value = true
        XCTAssertNotNil(try? loc.locate().get())

        // A Chrome update: the new version is picked up and shown, the check ran again.
        try chrome.write(version: "158.0.9")
        XCTAssertEqual(loc.systemChromeSummary(), .systemChrome(version: "158.0.9"))
        let b2 = v.calls.value
        XCTAssertNotNil(try? loc.locate().get())
        XCTAssertEqual(v.calls.value, b2 + 1)

        // Too old, and gone.
        try chrome.write(version: "100.0.1")
        guard case .failure(let old) = loc.locate() else { return XCTFail() }
        XCTAssertEqual(old.errorClass, "chrome_too_old")
        try FileManager.default.removeItem(at: chrome.app)
        guard case .failure(let gone) = loc.locate() else { return XCTFail() }
        XCTAssertEqual(gone.errorClass, "chrome_missing")
    }

    func testTheManagedChildReceivesTheChromeExecutableAndTheAppsOwnProfileNeverChromes() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, _) = await refusedController(fx: fx) else { return }
        XCTAssertNotNil(c.requestChromeConsent())
        _ = await finish(c) { c.confirmChromeConsent(finished: $0) }

        let loc = ManagedPlaywrightLocator(root: root, chrome: chrome.checker())
        guard case .success(let spec) = loc.locate() else { return XCTFail() }
        let a = spec.arguments
        XCTAssertEqual(a[a.firstIndex(of: "--executable-path")! + 1], chrome.executable.path)
        XCTAssertEqual(a[a.firstIndex(of: "--browser")! + 1], "chromium")
        let profile = a[a.firstIndex(of: "--user-data-dir")! + 1]
        XCTAssertEqual(URL(fileURLWithPath: profile).standardizedFileURL.path, root.appendingPathComponent("profile").standardizedFileURL.path)
        for arg in a + Array(spec.environment.values) {
            XCTAssertFalse(arg.contains("Google/Chrome"), "the user's Chrome profile never reaches the child: \(arg)")
            XCTAssertFalse(arg.contains("Application Support/Google"), arg)
        }
        for banned in ["--port", "--host", "--allowed-hosts"] { XCTAssertFalse(a.contains(banned)) }
        XCTAssertFalse(a.contains("--headless"))
        // The same launch vector is built for the downloaded Chromium: only the executable differs.
        XCTAssertEqual(Array(a.dropFirst()).filter { $0.hasPrefix("--") },
                       ["--user-data-dir", "--output-dir", "--idle-timeout", "--browser", "--executable-path", "--shared-browser-context", "--caps"])
    }

    func testAHandEditedRecordCannotPointTheAppAtAnotherProgram() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, _) = await refusedController(fx: fx) else { return }
        XCTAssertNotNil(c.requestChromeConsent())
        _ = await finish(c) { c.confirmChromeConsent(finished: $0) }
        let url = root.appendingPathComponent("install.json")
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        obj["systemChrome"] = ["appPath": "/tmp/evil.app", "versionAtConsent": "1"]
        try JSONSerialization.data(withJSONObject: obj).write(to: url)
        let v = StubChromeVerifier()
        guard case .failure(let e) = ManagedPlaywrightLocator(root: root, chrome: chrome.checker(v)).locate() else { return XCTFail() }
        XCTAssertEqual(e.errorClass, "chrome_not_google")
        XCTAssertEqual(v.calls.value, 0)
    }

    // MARK: status

    func testTheBackendAndTheReportSayChromeSystemWithTheBundleVersion() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, _) = await refusedController(fx: fx) else { return }
        XCTAssertNotNil(c.requestChromeConsent())
        _ = await finish(c) { c.confirmChromeConsent(finished: $0) }
        let backend = PlaywrightBackend(managed: ManagedPlaywrightLocator(root: root, chrome: chrome.checker()))
        let summary = await backend.engineSummary
        XCTAssertEqual(summary?.text, "chrome: system 157.0.8103.79")
        let st = await backend.status()
        XCTAssertEqual(st, .ready)
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore(), log: { _ in })
        let report = await router.report()
        XCTAssertEqual(report.backends.first?.engine, "chrome: system 157.0.8103.79")
        XCTAssertTrue(report.line.contains("chrome: system 157.0.8103.79"), report.line)
        XCTAssertEqual(report.json["backends"]?.arrayValue?.first?["engine"]?.stringValue, "chrome: system 157.0.8103.79")
        let text = NetworkBrowser(report: report).playwrightText
        XCTAssertTrue(text?.contains("chrome: system 157.0.8103.79") == true, text ?? "")
        await backend.shutdown()
    }

    func testTheReportOmitsTheChromeVersionWhenTheCheckFails() async throws {
        let fx = try FakeInstallFixture()
        guard let (c, _) = await refusedController(fx: fx) else { return }
        XCTAssertNotNil(c.requestChromeConsent())
        _ = await finish(c) { c.confirmChromeConsent(finished: $0) }
        let v = StubChromeVerifier()
        v.result.value = false
        let backend = PlaywrightBackend(managed: ManagedPlaywrightLocator(root: root, chrome: chrome.checker(v)))
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore(), log: { _ in })
        let report = await router.report()
        XCTAssertEqual(report.backends.first?.state, "needs_setup")
        XCTAssertEqual(report.backends.first?.errorClass, "chrome_invalid_signature")
        XCTAssertEqual(report.backends.first?.engine, "chrome: system")
        XCTAssertFalse(report.line.contains("157.0.8103.79"), report.line)
        XCTAssertTrue(report.line.contains("chrome: system"), report.line)
        XCTAssertTrue(report.line.contains("chrome_invalid_signature"), report.line)
        XCTAssertEqual(report.json["backends"]?.arrayValue?.first?["engine"]?.stringValue, "chrome: system")
        XCTAssertEqual(NetworkBrowser(report: report).playwrightText, "Playwright cannot use your Chrome (chrome_invalid_signature)")
        await backend.shutdown()
    }

    func testTheDownloadedChromiumReportsNoEngineAndAFailingChromeSaysSo() async throws {
        let fx = try FakeInstallFixture()
        let installer = fx.installer(root: root)
        _ = await installOK(installer)
        let backend = PlaywrightBackend(managed: ManagedPlaywrightLocator(root: root, chrome: chrome.checker()))
        let none = await backend.engineSummary
        XCTAssertNil(none)
        let r = BrowserReport(preference: .auto, active: nil, backends: [.init(id: .playwright, state: "needs_setup", errorClass: "chrome_too_old", mode: "managed", ownerSummary: nil)])
        XCTAssertEqual(NetworkBrowser(report: r).playwrightText, "Playwright cannot use your Chrome (chrome_too_old)")
    }

    func testTheMenuOffersChromeOnlyAfterARefusalAndTheWayBackWhileItIsInUse() {
        let p = PlaywrightInstallPlan(manifest: .embedded, arch: .arm64, root: URL(fileURLWithPath: "/Users/someone/x/playwright"))
        func kinds(_ s: PlaywrightInstallState, offered: Bool = false, engine: BrowserEngine? = nil) -> [PlaywrightMenuItem.Kind] {
            MenuModel.playwrightMenu(state: s, plan: p, installing: nil, lastFailed: true, chromeOffered: offered, engine: engine, chromeVersion: "157.0.1").map(\.kind)
        }
        XCTAssertEqual(kinds(.notInstalled), [.setUp, .line, .install])
        XCTAssertEqual(kinds(.notInstalled, offered: true), [.setUp, .line, .install, .useChrome])
        let installed = PlaywrightInstallState.installed(id: "a", updateAvailable: false, stale: false)
        XCTAssertEqual(kinds(installed), [.setUp, .signIn, .remove])
        XCTAssertEqual(kinds(installed, engine: .installedChrome), [.setUp, .line, .useDownloaded, .signIn, .remove])
        let items = MenuModel.playwrightMenu(state: installed, plan: p, installing: nil, lastFailed: false, engine: .installedChrome, chromeVersion: "157.0.1")
        XCTAssertEqual(items.first { $0.kind == .line }?.title, "Browser: your installed Google Chrome 157.0.1 (not pinned, no digest checked)")
        XCTAssertEqual(items.first { $0.kind == .useDownloaded }?.title, "Use the downloaded Chromium instead…")
    }
}
