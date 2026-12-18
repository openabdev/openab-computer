import Foundation
import XCTest
@testable import InstanceMCPCore

final class StderrRingTests: XCTestCase {
    func testRingKeepsNewestAndClassifiesOnlyWhatIsKept() {
        let r = StderrRing()
        r.append(Data("ProcessSingleton: old\n".utf8))
        r.append(Data(String(repeating: "x", count: 70_000).utf8))
        XCTAssertLessThanOrEqual(r.byteCount, StderrRing.capacity)
        XCTAssertNil(r.classify(), "the evicted signature must not be classified")
        r.append(Data("\nError: Cannot find module 'x'\n".utf8))
        XCTAssertEqual(r.classify(), .moduleNotFound)
        r.append(Data("\nSingleton lock held\n".utf8))
        XCTAssertEqual(r.classify(), .profileLocked, "the newest signature wins")
    }
}

final class ManagedProcessTests: XCTestCase {
    private func spawn(_ mode: String, _ extra: [String] = [], env: [String: String] = [:]) throws -> ManagedProcess {
        try ManagedProcess.spawn(executable: fakeServerPath(), arguments: [mode] + extra, environment: env,
                                 workingDirectory: NSTemporaryDirectory())
    }
    private func read(_ p: ManagedProcess) async -> String {
        var out = Data()
        for await c in p.incoming { out.append(c) }
        return String(decoding: out, as: UTF8.self)
    }

    func testSpawnRoundTripThroughTheClient() async throws {
        let p = try spawn("normal")
        let c = StdioMCPClient(channel: p)
        try await c.initialize(timeout: 5)
        let tools = try await c.listTools(timeout: 5)
        XCTAssertEqual(tools.compactMap { $0["name"]?.stringValue }, ["browser_navigate", "browser_snapshot"])
        let r = try await c.callTool("browser_navigate", arguments: [:], timeout: 5)
        XCTAssertEqual(r["content"]?.arrayValue?.first?["text"]?.stringValue, "fake did browser_navigate")
        XCTAssertEqual(getpgid(p.pid), p.pid, "the child leads its own group")
        await p.terminate()
        XCTAssertTrue(p.hasExited)
    }

    func testChunkyAndNoisyOutputStillWorks() async throws {
        for mode in ["chunky", "noise"] {
            let p = try spawn(mode)
            let c = StdioMCPClient(channel: p)
            try await c.initialize(timeout: 5)
            _ = try await c.listTools(timeout: 5)
            await p.terminate()
        }
    }

    func testEnvironmentIsExactlyTheAllowList() async throws {
        let p = try spawn("env", env: ["HOME": "/tmp", "LANG": "C", "PATH": "/usr/bin:/bin", "TMPDIR": "/tmp/"])
        let out = await read(p)
        // Foundation in the child adds __CF_USER_TEXT_ENCODING itself; everything else is ours.
        let keys = out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").map(String.init)
            .filter { $0 != "__CF_USER_TEXT_ENCODING" }
        XCTAssertEqual(keys, ["HOME", "LANG", "PATH", "TMPDIR"])
    }

    func testStdinEOFEndsTheChildGracefully() async throws {
        let p = try spawn("normal")
        let c = StdioMCPClient(channel: p)
        try await c.initialize(timeout: 5)
        let t0 = Date()
        await p.terminate()
        XCTAssertLessThan(Date().timeIntervalSince(t0), 1.5)
        XCTAssertEqual(p.exitInfo, .exited(0))
    }

    func testChildThatIgnoresTermIsKilled() async throws {
        let p = try spawn("ignore-term")
        try await Task.sleep(nanoseconds: 200_000_000)
        let t0 = Date()
        await p.terminate()
        XCTAssertTrue(p.hasExited)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 7)
        XCTAssertEqual(p.exitInfo, .signaled(SIGKILL))
    }

    func testGrandchildInTheGroupIsKilled() async throws {
        let p = try spawn("grandchild")
        var line = ""
        for await c in p.incoming { line += String(decoding: c, as: UTF8.self); if line.contains("\n") { break } }
        let gc = try XCTUnwrap(Int32(line.split(separator: " ").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""))
        XCTAssertEqual(kill(gc, 0), 0)
        XCTAssertEqual(getpgid(gc), p.pid)
        await p.terminate()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(kill(gc, 0), -1)
        XCTAssertEqual(errno, ESRCH)
    }

    private func grandchildPid(_ p: ManagedProcess) async throws -> pid_t {
        var line = ""
        for await c in p.incoming { line += String(decoding: c, as: UTF8.self); if line.contains("\n") { break } }
        return try XCTUnwrap(Int32(line.split(separator: " ").last.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""))
    }
    private func waitGone(_ pid: pid_t, seconds: Double = 5) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if !ProcessTree.isAlive(pid) { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    /// Playwright starts Chromium detached: a new session and group, outside killpg and outside the
    /// child's exit. `terminate()` must still end it.
    func testDetachedGrandchildIsKilledByTerminate() async throws {
        let p = try spawn("detached-grandchild")
        let gc = try await grandchildPid(p)
        XCTAssertTrue(ProcessTree.isAlive(gc))
        XCTAssertNotEqual(getpgid(gc), p.pid, "the grandchild is outside the child's group")
        XCTAssertTrue(ProcessTree.descendants(of: [p.pid]).contains(gc))
        await p.terminate()
        let gone = await waitGone(gc)
        if !gone { kill(gc, SIGKILL) }
        XCTAssertTrue(gone, "the detached grandchild survived terminate()")
    }

    func testDetachedGrandchildIsKilledByTheQuitTimeSweep() async throws {
        let p = try spawn("detached-grandchild", ["hold"])
        let gc = try await grandchildPid(p)
        XCTAssertTrue(ProcessTree.isAlive(gc))
        ManagedChildRegistry.shared.terminateAllSync()
        XCTAssertTrue(p.hasExited)
        let gone = await waitGone(gc)
        if !gone { kill(gc, SIGKILL) }
        XCTAssertTrue(gone, "the detached grandchild survived terminateAllSync()")
    }

    func testRegistryTerminatesRegisteredChildren() async throws {
        let p = try spawn("ignore-term")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertGreaterThan(ManagedChildRegistry.shared.count, 0)
        ManagedChildRegistry.shared.terminateAllSync()
        XCTAssertTrue(p.hasExited)
        XCTAssertEqual(ManagedChildRegistry.shared.count, 0)
    }

    func testStderrNeverLeavesTheRing() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("oab-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let p = try ManagedProcess.spawn(executable: fakeServerPath(), arguments: ["stderr-signature"],
                                         environment: ["HOME": home.path], workingDirectory: home.path)
        _ = await read(p)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertLessThanOrEqual(p.stderrRing.byteCount, StderrRing.capacity)
        XCTAssertEqual(p.stderrRing.classify(), .profileLocked)
        XCTAssertFalse(p.stderrRing.snapshotForTests().contains("CANARY"), "the oldest text was evicted")
        XCTAssertEqual(p.exitInfo, .exited(3))
        let files = FileManager.default.enumerator(atPath: home.path)?.allObjects ?? []
        XCTAssertTrue(files.isEmpty, "nothing was written under HOME: \(files)")
    }

    /// A captured descendant whose pid was reused by another process must not be signalled.
    func testReusedPidIsNotSignalled() async throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep"); sleeper.arguments = ["60"]
        try sleeper.run()
        defer { if sleeper.isRunning { sleeper.terminate() } }
        let real = try XCTUnwrap(ProcessTree.identity(of: sleeper.processIdentifier))
        let stale = ProcessTree.Identity(pid: real.pid, start: real.start + 1)
        ProcessTree.signal([stale], SIGKILL)
        await ProcessTree.sweep([stale])
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(sleeper.isRunning, "a pid with a different start time was signalled")
        ProcessTree.signal([real], SIGKILL)
        sleeper.waitUntilExit()
        XCTAssertFalse(sleeper.isRunning)
    }

    func testParentPipeFdHasCloexecSet() async throws {
        let p = try spawn("normal")
        let fd = p.stdinFDForTests
        XCTAssertGreaterThanOrEqual(fd, 0)
        let flags = fcntl(fd, F_GETFD)
        XCTAssertNotEqual(flags, -1)
        XCTAssertNotEqual(flags & FD_CLOEXEC, 0, "parent-side pipe fd must have FD_CLOEXEC")
        await p.terminate()

        // Verify all 6 pipe FDs across 3 pipes (stdin/stdout/stderr) have FD_CLOEXEC set.
        var allFds: [Int32] = []
        defer { for f in allFds { Darwin.close(f) } }
        for _ in 0..<3 {
            let pair = try XCTUnwrap(ManagedProcess.makeCloexecPipe())
            allFds.append(contentsOf: pair)
        }
        XCTAssertEqual(allFds.count, 6)
        for f in allFds {
            let fl = fcntl(f, F_GETFD)
            XCTAssertNotEqual(fl, -1)
            XCTAssertNotEqual(fl & FD_CLOEXEC, 0, "all 6 pipe FDs must have FD_CLOEXEC")
        }

        // Fault-injection: makeCloexecPipe must fail closed and close both ends if fcntl fails.
        var seenFds: [Int32] = []
        let failed = ManagedProcess.makeCloexecPipe { f in
            seenFds.append(f)
            return false
        }
        XCTAssertNil(failed, "makeCloexecPipe must return nil when FD_CLOEXEC cannot be set")
        XCTAssertEqual(seenFds.count, 1)
        XCTAssertEqual(fcntl(seenFds[0], F_GETFD), -1)
        XCTAssertEqual(errno, EBADF, "both pipe FDs must be closed on fcntl failure")
    }

    /// If a child dies on its own after its detached grandchild was snapshotted, terminate() still sweeps the grandchild.
    func testDeadChildWithSnapshottedDetachedGrandchildSweepsIt() async throws {
        let p = try spawn("detached-grandchild", ["hold"])
        let gc = try await grandchildPid(p)
        XCTAssertTrue(ProcessTree.isAlive(gc))
        p.refreshDescendants()
        kill(p.pid, SIGKILL)
        let deadline = Date().addingTimeInterval(3)
        while !p.hasExited && Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(p.hasExited)
        XCTAssertTrue(ProcessTree.isAlive(gc), "detached grandchild survives child SIGKILL until swept")
        await p.terminate()
        let gone = await waitGone(gc)
        if !gone { kill(gc, SIGKILL) }
        XCTAssertTrue(gone, "snapshotted detached grandchild must be swept when dead child is terminated")
    }

    /// A helper forked by a surviving descendant after the root died is swept via production terminate()/collectDescendants() and terminateAllSync().
    func testDescendantForkedAfterRootDiedIsSwept() async throws {
        // 1. Production ManagedProcess.terminate() -> collectDescendants(into:) -> ProcessTree.sweep
        let p = try ManagedProcess.spawn(
            executable: "/bin/sh",
            arguments: ["-c", "sh -c 'trap \"\" TERM; /bin/sleep 300 & echo $!; wait' & wait"],
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectory: NSTemporaryDirectory()
        )
        var out = Data()
        for await chunk in p.incoming {
            out.append(chunk)
            if out.contains(UInt8(ascii: "\n")) { break }
        }
        let line = String(decoding: out, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? ""
        let helperPid = try XCTUnwrap(Int32(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertTrue(ProcessTree.isAlive(helperPid))
        await p.terminate()
        let gone1 = await waitGone(helperPid)
        if !gone1 { kill(helperPid, SIGKILL) }
        XCTAssertTrue(gone1, "helper forked by surviving descendant must be swept by ManagedProcess.terminate()")

        // 2. Production ManagedChildRegistry.shared.terminateAllSync()
        let p2 = try ManagedProcess.spawn(
            executable: "/bin/sh",
            arguments: ["-c", "sh -c 'trap \"\" TERM; /bin/sleep 300 & echo $!; wait' & wait"],
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectory: NSTemporaryDirectory()
        )
        var out2 = Data()
        for await chunk in p2.incoming {
            out2.append(chunk)
            if out2.contains(UInt8(ascii: "\n")) { break }
        }
        let line2 = String(decoding: out2, as: UTF8.self).split(separator: "\n").first.map(String.init) ?? ""
        let helperPid2 = try XCTUnwrap(Int32(line2.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertTrue(ProcessTree.isAlive(helperPid2))
        ManagedChildRegistry.shared.terminateAllSync()
        let gone2 = await waitGone(helperPid2)
        if !gone2 { kill(helperPid2, SIGKILL) }
        XCTAssertTrue(gone2, "helper forked by surviving descendant must be swept by ManagedChildRegistry.terminateAllSync()")
    }

    private struct DrainWriteQueueTimeoutError: Error, CustomStringConvertible {
        let timeoutSeconds: TimeInterval
        var description: String {
            "drainWriteQueue() did not complete within \(timeoutSeconds)s"
        }
    }

    private func drainWithTimeout(
        timeoutSeconds: TimeInterval = 5.0,
        operation: @escaping @Sendable () async -> Void
    ) async throws {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }
        let once = Once()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let timerTask = Task {
                do {
                    try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                } catch {
                    return
                }
                if once.claim() {
                    cont.resume(throwing: DrainWriteQueueTimeoutError(timeoutSeconds: timeoutSeconds))
                }
            }
            Task {
                await operation()
                if once.claim() {
                    timerTask.cancel()
                    cont.resume()
                }
            }
        }
    }

    func testDrainWithTimeoutFailsPromptlyWhenUndrained() async {
        let start = Date()
        do {
            try await drainWithTimeout(timeoutSeconds: 0.2) {
                // Bounded stand-in well past the 0.2s timeout to simulate a wedged writeQueue
                // without leaking an unresumed CheckedContinuation.
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
            XCTFail("Expected drainWithTimeout to fail when operation never drains")
        } catch {
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertTrue(error is DrainWriteQueueTimeoutError, "unexpected error: \(error)")
            XCTAssertLessThan(elapsed, 2.0, "timeout should fail promptly, not hang")
        }
    }

    func testDrainWithTimeoutDoesNotFalseTimeoutUnderRepeatedShortOperations() async {
        var timeoutErrors = 0
        for _ in 0..<200 {
            do {
                try await drainWithTimeout(timeoutSeconds: 0.5) {
                    await Task.yield()
                }
            } catch {
                timeoutErrors += 1
            }
        }
        XCTAssertEqual(timeoutErrors, 0, "short operations must not trigger false timeouts")
    }

    func testSendToChildThatNeverReadsStdinIsBoundedAndDoesNotBlockTerminate() async throws {
        // Child sleeps and never reads stdin; flooding past the pipe buffer must time out / trip
        // the queued-bytes cap and drain writeQueue + closeStdin() within a tight bound.
        // On the pre-fix blocking write(2) loop, drainWriteQueue() hangs indefinitely.
        let p = try ManagedProcess.spawn(
            executable: "/bin/sleep",
            arguments: ["60"],
            environment: [:],
            workingDirectory: NSTemporaryDirectory(),
            writeTimeoutSeconds: 0.25,
            maxQueuedWriteBytes: 128 * 1024
        )
        defer {
            if !p.hasExited { kill(p.pid, SIGKILL) }
        }
        let chunk = Data(repeating: 0x41, count: 64 * 1024)
        for _ in 0..<8 {
            p.send(chunk)
        }
        let start = Date()
        p.closeStdin()
        try await drainWithTimeout { await p.drainWriteQueue() }
        let writeElapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(p.isStdinClosed)
        XCTAssertEqual(p.queuedWriteBytes, 0)
        XCTAssertLessThan(writeElapsed, 2.0, "writeQueue / closeStdin() wedged behind a full stdin pipe")

        await p.terminate()
        XCTAssertTrue(p.hasExited)
    }

    func testSendQueueCapDropsExcessAndCompletesCloseStdinWithinBound() async throws {
        let p = try ManagedProcess.spawn(
            executable: "/bin/sleep",
            arguments: ["60"],
            environment: [:],
            workingDirectory: NSTemporaryDirectory(),
            writeTimeoutSeconds: 0.2,
            maxQueuedWriteBytes: 128 * 1024
        )
        defer {
            if !p.hasExited { kill(p.pid, SIGKILL) }
        }
        let chunk = Data(repeating: 0x42, count: 64 * 1024)
        for _ in 0..<16 {
            p.send(chunk)
            XCTAssertLessThanOrEqual(p.queuedWriteBytes, 128 * 1024)
        }
        let start = Date()
        p.closeStdin()
        try await drainWithTimeout { await p.drainWriteQueue() }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(p.isStdinClosed)
        XCTAssertEqual(p.queuedWriteBytes, 0)
        XCTAssertLessThan(elapsed, 2.0)

        await p.terminate()
        XCTAssertTrue(p.hasExited)
    }
}

final class ShutdownSignalsTests: XCTestCase {
    func testDefaultsCoverTermIntHup() {
        XCTAssertEqual(Set(ShutdownSignals.defaults), [SIGTERM, SIGINT, SIGHUP])
    }

    /// SIGUSR1 and SIGUSR2 stand in for the real ones, which would end the test process on a
    /// failure. The handler must run on the given queue, not inside the signal handler.
    func testHandlerRunsOnTheQueueForEachInstalledSignal() {
        let q = DispatchQueue(label: "test.shutdown")
        final class Seen: @unchecked Sendable { let lock = NSLock(); var sigs: [Int32] = []; var onQueue = true }
        let box = Seen()
        let both = expectation(description: "both signals handled")
        both.expectedFulfillmentCount = 2
        let sources = ShutdownSignals.install([SIGUSR1, SIGUSR2], queue: q) { sig in
            box.lock.withLock { box.sigs.append(sig); box.onQueue = box.onQueue && !Thread.isMainThread }
            both.fulfill()
        }
        kill(getpid(), SIGUSR1)
        kill(getpid(), SIGUSR2)
        wait(for: [both], timeout: 5)
        XCTAssertEqual(Set(box.lock.withLock { box.sigs }), [SIGUSR1, SIGUSR2])
        XCTAssertTrue(box.lock.withLock { box.onQueue })
        sources.forEach { $0.cancel() }
        signal(SIGUSR1, SIG_DFL); signal(SIGUSR2, SIG_DFL)
    }
}
