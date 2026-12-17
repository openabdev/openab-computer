import Foundation
import Darwin

/// What the child's stderr said, as an app-defined class. The text itself is never kept past the
/// in-memory ring, never logged and never returned (R7.4).
public enum StderrClass: String, Sendable, Equatable {
    case profileLocked = "profile_locked"
    case executableNotFound = "executable_not_found"
    case moduleNotFound = "module_not_found"
    case launchRefused = "launch_refused"
}

/// A 64 KiB in-memory ring of the newest stderr bytes. There is no accessor that returns the
/// text: the only way out is `classify()`, which yields a fixed class.
public final class StderrRing: @unchecked Sendable {
    public static let capacity = 64 * 1024
    private let lock = NSLock()
    private var data = Data()

    public init() {}

    public func append(_ chunk: Data) {
        lock.withLock {
            data.append(chunk)
            if data.count > Self.capacity { data = Data(data.suffix(Self.capacity)) }
        }
    }

    /// The signature that occurs last in the buffer wins, so a stale message does not mask a new one.
    public func classify() -> StderrClass? {
        let text = lock.withLock { String(decoding: data, as: UTF8.self) }.lowercased()
        let table: [(String, StderrClass)] = [
            ("singleton lock", .profileLocked), ("processsingleton", .profileLocked),
            ("executable doesn't exist", .executableNotFound), ("cannot find module", .moduleNotFound),
            ("eacces", .launchRefused), ("operation not permitted", .launchRefused),
        ]
        var best: (Int, StderrClass)?
        for (sig, cls) in table {
            if let r = text.range(of: sig, options: .backwards) {
                let at = text.distance(from: text.startIndex, to: r.lowerBound)
                if best == nil || at > best!.0 { best = (at, cls) }
            }
        }
        return best?.1
    }

    /// Whether any of the (lower-case) needles occurs. A yes/no only: the text stays in the ring.
    func contains(anyOf needles: [String]) -> Bool {
        let text = lock.withLock { String(decoding: data, as: UTF8.self) }.lowercased()
        return needles.contains { text.contains($0) }
    }

    var byteCount: Int { lock.withLock { data.count } }
    func snapshotForTests() -> String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}

public enum ExitInfo: Equatable, Sendable {
    case exited(Int32)
    case signaled(Int32)
    var summary: String {
        switch self { case .exited(let c): return "status=\(c)"; case .signaled(let s): return "signal=\(s)" }
    }
}

/// Process groups of live managed children, in memory only. `terminateAllSync` runs while the app
/// exits, so it blocks briefly by design.
public final class ManagedChildRegistry: @unchecked Sendable {
    public static let shared = ManagedChildRegistry()
    private let lock = NSLock()
    private var groups: Set<pid_t> = []

    func add(_ g: pid_t) { lock.withLock { _ = groups.insert(g) } }
    func remove(_ g: pid_t) { lock.withLock { _ = groups.remove(g) } }
    var count: Int { lock.withLock { groups.count } }

    /// TERM, then KILL, for every registered child and every descendant of it, including the
    /// ones Playwright starts detached (Chromium leaves the child's group and session). The tree
    /// is snapshotted while the roots are alive, because a killed root re-parents its children.
    public func terminateAllSync() {
        let gs = lock.withLock { groups }
        guard !gs.isEmpty else { return }
        var tree = ProcessTree.descendantIdentities(of: gs)
        for g in gs { killpg(g, SIGTERM) }
        ProcessTree.signal(tree, SIGTERM)
        func settled() -> Bool {
            lock.withLock({ groups.isEmpty }) && !tree.contains(where: { ProcessTree.isAlive($0) })
        }
        for _ in 0..<40 {
            if settled() { return }
            let roots = lock.withLock { groups }.union(tree.filter { ProcessTree.isAlive($0) }.map(\.pid))
            tree.formUnion(ProcessTree.descendantIdentities(of: roots))
            usleep(50_000)
        }
        let live = lock.withLock { groups }
        let killRoots = live.union(tree.filter { ProcessTree.isAlive($0) }.map(\.pid))
        tree.formUnion(ProcessTree.descendantIdentities(of: killRoots))
        for g in live { killpg(g, SIGKILL) }
        ProcessTree.signal(tree, SIGKILL)
        for _ in 0..<20 {
            if settled() { return }
            usleep(50_000)
        }
    }
}

/// Process-tree helpers over libproc. Detached children (own session, own group) are found by
/// walking parent pids, because a process group cannot reach them.
enum ProcessTree {
    /// A process as it was when seen: the pid alone can be reused once the process is gone, the
    /// start time cannot match a different process.
    struct Identity: Hashable {
        let pid: pid_t
        let start: UInt64   // microseconds since the epoch, from proc_bsdinfo
    }

    private static func bsdInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private static func startTime(_ info: proc_bsdinfo) -> UInt64 { info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec }

    static func identity(of pid: pid_t) -> Identity? { bsdInfo(pid).map { Identity(pid: pid, start: startTime($0)) } }

    static func table() -> [pid_t: (ppid: pid_t, id: Identity)] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [:] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 64)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard got > 0 else { return [:] }
        var map: [pid_t: (ppid: pid_t, id: Identity)] = [:]
        for pid in pids.prefix(Int(got)) where pid > 0 {
            if let info = bsdInfo(pid) { map[pid] = (pid_t(info.pbi_ppid), Identity(pid: pid, start: startTime(info))) }
        }
        return map
    }

    /// Every transitive child of `roots`, not the roots themselves, with the start time seen now.
    static func descendantIdentities(of roots: Set<pid_t>) -> Set<Identity> {
        let t = table()
        var children: [pid_t: [pid_t]] = [:]
        for (pid, e) in t { children[e.ppid, default: []].append(pid) }
        var out = Set<pid_t>(), queue = Array(roots)
        while let p = queue.popLast() {
            for c in children[p] ?? [] where !out.contains(c) && !roots.contains(c) { out.insert(c); queue.append(c) }
        }
        return Set(out.compactMap { t[$0]?.id })
    }

    /// Every transitive child of `roots`, not the roots themselves.
    static func descendants(of roots: Set<pid_t>) -> Set<pid_t> { Set(descendantIdentities(of: roots).map(\.pid)) }

    /// Alive and not a zombie.
    static func isAlive(_ pid: pid_t) -> Bool {
        guard let info = bsdInfo(pid) else { return false }
        return info.pbi_status != 5   // SZOMB
    }

    /// Alive, not a zombie, and still the process that was seen.
    static func isAlive(_ id: Identity) -> Bool {
        guard let info = bsdInfo(id.pid) else { return false }
        return info.pbi_status != 5 && startTime(info) == id.start
    }

    static func signal(_ ids: Set<Identity>, _ sig: Int32) {
        let me = getpid()
        // The start time is read again right before the signal: a pid that now belongs to another process is skipped.
        for i in ids where i.pid > 1 && i.pid != me && isAlive(i) { kill(i.pid, sig) }
    }

    /// TERM the survivors, wait up to 1 s, then KILL.
    static func sweep(_ ids: Set<Identity>) async {
        var live = ids.filter { isAlive($0) }
        guard !live.isEmpty else { return }
        signal(live, SIGTERM)
        for _ in 0..<50 {
            live = live.filter { isAlive($0) }
            if live.isEmpty { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        live.formUnion(descendantIdentities(of: Set(live.map(\.pid))))
        signal(live.filter { isAlive($0) }, SIGKILL)
    }
}

/// A child process that speaks MCP over stdio. It leads its own process group. Playwright starts
/// Chromium detached (own session and group), so termination also walks the child's descendants
/// by parent pid. An orphan left by a crashed app is not killed because the app cannot prove it
/// is ours (R7.4).
public final class ManagedProcess: StdioChannel, @unchecked Sendable {
    public static let defaultWriteTimeoutSeconds: TimeInterval = 5.0
    public static let defaultMaxQueuedWriteBytes: Int = 4 * 1024 * 1024

    public let pid: pid_t
    public let stderrRing = StderrRing()
    public let incoming: AsyncStream<Data>

    private let continuation: AsyncStream<Data>.Continuation
    private let lock = NSLock()
    private var stdinFD: Int32
    private var stdinAcceptingWrites = true
    private var pendingWriteBytes = 0
    private let writeTimeoutSeconds: TimeInterval
    private let maxQueuedWriteBytes: Int
    private var exitStatus: ExitInfo?
    private let writeQueue = DispatchQueue(label: "oab.managed.stdin")
    private var onExit: (@Sendable (ExitInfo) -> Void)?
    private var knownDescendants: Set<ProcessTree.Identity> = []
    private let stdoutDone = DispatchSemaphore(value: 0)

    public var exitInfo: ExitInfo? { lock.withLock { exitStatus } }
    var stdinFDForTests: Int32 { lock.withLock { stdinFD } }
    public var hasExited: Bool { exitInfo != nil }

    private init(pid: pid_t, stdinFD: Int32, stdoutFD: Int32, stderrFD: Int32,
                 writeTimeoutSeconds: TimeInterval = defaultWriteTimeoutSeconds,
                 maxQueuedWriteBytes: Int = defaultMaxQueuedWriteBytes) {
        self.pid = pid; self.stdinFD = stdinFD
        self.writeTimeoutSeconds = writeTimeoutSeconds
        self.maxQueuedWriteBytes = maxQueuedWriteBytes
        if stdinFD >= 0 {
            let flags = fcntl(stdinFD, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(stdinFD, F_SETFL, flags | O_NONBLOCK) }
        }
        var c: AsyncStream<Data>.Continuation!
        incoming = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        continuation = c
        ManagedChildRegistry.shared.add(pid)
        Self.startReader(fd: stdoutFD) { [weak self] chunk in self?.continuation.yield(chunk) } done: { [weak self] in
            self?.stdoutDone.signal()
        }
        Self.startReader(fd: stderrFD) { [weak self] chunk in self?.stderrRing.append(chunk) } done: {}
        let t = Thread { [weak self] in self?.waitForChild() }
        t.stackSize = 256 * 1024
        t.start()
    }

    static func makeCloexecPipe(
        setCloexec: (Int32) -> Bool = { fd in
            let flags = fcntl(fd, F_GETFD)
            return flags >= 0 && fcntl(fd, F_SETFD, flags | FD_CLOEXEC) != -1
        }
    ) -> [Int32]? {
        var fds = [Int32](repeating: -1, count: 2)
        guard pipe(&fds) == 0 else { return nil }
        for fd in fds {
            guard setCloexec(fd) else {
                Darwin.close(fds[0])
                Darwin.close(fds[1])
                return nil
            }
        }
        return fds
    }

    /// `environment` is used as given: nothing is inherited.
    public static func spawn(executable: String, arguments: [String], environment: [String: String],
                             workingDirectory: String,
                             writeTimeoutSeconds: TimeInterval = defaultWriteTimeoutSeconds,
                             maxQueuedWriteBytes: Int = defaultMaxQueuedWriteBytes,
                             onExit: (@Sendable (ExitInfo) -> Void)? = nil) throws -> ManagedProcess {
        guard let inP = makeCloexecPipe() else { throw PlaywrightTransportError(errorClass: "playwright_spawn_failed") }
        guard let outP = makeCloexecPipe() else {
            Darwin.close(inP[0]); Darwin.close(inP[1])
            throw PlaywrightTransportError(errorClass: "playwright_spawn_failed")
        }
        guard let errP = makeCloexecPipe() else {
            Darwin.close(inP[0]); Darwin.close(inP[1]); Darwin.close(outP[0]); Darwin.close(outP[1])
            throw PlaywrightTransportError(errorClass: "playwright_spawn_failed")
        }
        var attr: posix_spawnattr_t?; posix_spawnattr_init(&attr)
        var fa: posix_spawn_file_actions_t?; posix_spawn_file_actions_init(&fa)
        defer { posix_spawnattr_destroy(&attr); posix_spawn_file_actions_destroy(&fa) }
        posix_spawnattr_setpgroup(&attr, 0)
        var all = sigset_t(); sigfillset(&all)
        var none = sigset_t(); sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attr, &all)
        posix_spawnattr_setsigmask(&attr, &none)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF
                                              | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawn_file_actions_adddup2(&fa, inP[0], 0)
        posix_spawn_file_actions_adddup2(&fa, outP[1], 1)
        posix_spawn_file_actions_adddup2(&fa, errP[1], 2)
        posix_spawn_file_actions_addchdir_np(&fa, workingDirectory)

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &fa, &attr, argv, envp)
        Darwin.close(inP[0]); Darwin.close(outP[1]); Darwin.close(errP[1])
        guard rc == 0 else {
            Darwin.close(inP[1]); Darwin.close(outP[0]); Darwin.close(errP[0])
            throw PlaywrightTransportError(errorClass: "playwright_spawn_failed")
        }
        _ = fcntl(inP[1], F_SETNOSIGPIPE, 1)
        let p = ManagedProcess(pid: pid, stdinFD: inP[1], stdoutFD: outP[0], stderrFD: errP[0],
                               writeTimeoutSeconds: writeTimeoutSeconds,
                               maxQueuedWriteBytes: maxQueuedWriteBytes)
        p.lock.withLock { p.onExit = onExit }
        return p
    }

    private static func startReader(fd: Int32, _ chunk: @escaping @Sendable (Data) -> Void, done: @escaping @Sendable () -> Void) {
        let t = Thread {
            var buf = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let n = read(fd, &buf, buf.count)
                if n > 0 { chunk(Data(buf[0..<n])) }
                else if n < 0 && errno == EINTR { continue }
                else { break }
            }
            Darwin.close(fd)
            done()
        }
        t.stackSize = 256 * 1024
        t.start()
    }

    private func waitForChild() {
        // Wait without reaping, so the group id cannot be reused while the sweep runs.
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) != 0 && errno == EINTR {}
        killpg(pid, SIGKILL)   // leftover members of the group, such as Chromium helpers
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        let e: ExitInfo = (status & 0x7f) == 0 ? .exited((status >> 8) & 0xff) : .signaled(status & 0x7f)
        // Give trailing stdout a moment; a surviving grandchild could hold the pipe open.
        _ = stdoutDone.wait(timeout: .now() + 0.3)
        let cb = lock.withLock { () -> (@Sendable (ExitInfo) -> Void)? in exitStatus = e; return onExit }
        continuation.finish()
        ManagedChildRegistry.shared.remove(pid)
        cb?(e)
    }

    // MARK: StdioChannel

    public func send(_ data: Data) {
        guard !data.isEmpty else { return }
        enum EnqueueAction { case write, close, ignore }
        let action = lock.withLock { () -> EnqueueAction in
            guard stdinAcceptingWrites, stdinFD >= 0 else { return .ignore }
            if pendingWriteBytes + data.count > maxQueuedWriteBytes {
                stdinAcceptingWrites = false
                return .close
            }
            pendingWriteBytes += data.count
            return .write
        }
        switch action {
        case .ignore:
            return
        case .close:
            // Close only on writeQueue so Darwin.close(fd) is strictly serialized with active write/poll.
            writeQueue.async { [self] in closeStdinOnWriteQueue() }
            return
        case .write:
            break
        }
        writeQueue.async { [self] in
            defer {
                lock.withLock { pendingWriteBytes = max(0, pendingWriteBytes - data.count) }
            }
            let fd = lock.withLock { stdinFD }
            guard fd >= 0 else { return }
            let deadline = Date().addingTimeInterval(writeTimeoutSeconds)
            var off = 0
            data.withUnsafeBytes { raw in
                while off < raw.count {
                    let n = write(fd, raw.baseAddress! + off, raw.count - off)
                    if n > 0 {
                        off += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        let remainingMs = Int32(max(0, deadline.timeIntervalSinceNow * 1000.0))
                        if remainingMs <= 0 {
                            closeStdinOnWriteQueue()
                            return
                        }
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let pr = Darwin.poll(&pfd, 1, remainingMs)
                        if pr > 0 {
                            if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0,
                               (pfd.revents & Int16(POLLOUT)) == 0 {
                                closeStdinOnWriteQueue()
                                return
                            }
                            continue
                        } else if pr < 0 && errno == EINTR {
                            continue
                        } else {
                            // Timed out or poll failed: close stdin so later sends/closeStdin never wedge.
                            closeStdinOnWriteQueue()
                            return
                        }
                    } else {
                        closeStdinOnWriteQueue()
                        return
                    }
                }
            }
        }
    }

    private func closeStdinOnWriteQueue() {
        let fd = lock.withLock { () -> Int32 in
            stdinAcceptingWrites = false
            let f = stdinFD
            stdinFD = -1
            return f
        }
        if fd >= 0 { Darwin.close(fd) }
    }

    public func closeStdin() {
        lock.withLock { stdinAcceptingWrites = false }
        writeQueue.async { [self] in closeStdinOnWriteQueue() }
    }

    var isStdinClosed: Bool { lock.withLock { stdinFD < 0 || !stdinAcceptingWrites } }
    var queuedWriteBytes: Int { lock.withLock { pendingWriteBytes } }

    func drainWriteQueue() async {
        await withCheckedContinuation { cont in
            writeQueue.async { cont.resume() }
        }
    }

    public func close() { closeStdin() }

    private func waitExit(_ seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !hasExited {
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    /// Snapshots live descendants while the root is alive so a detached Chromium can still be
    /// swept if the child dies on its own and re-parents it before `terminate()` runs.
    public func refreshDescendants() {
        guard !hasExited else { return }
        let aliveKnown = lock.withLock { knownDescendants.filter { ProcessTree.isAlive($0) } }
        let roots = Set([pid]).union(aliveKnown.map(\.pid))
        let snap = ProcessTree.descendantIdentities(of: roots)
        lock.withLock {
            knownDescendants = aliveKnown.union(snap)
        }
    }

    private func collectDescendants(into tree: inout Set<ProcessTree.Identity>) {
        let roots = Set([pid]).union(tree.filter { ProcessTree.isAlive($0) }.map(\.pid))
        tree.formUnion(ProcessTree.descendantIdentities(of: roots))
    }

    /// Close stdin and wait 1 s, then SIGTERM the group and the descendants and wait 3 s, then
    /// SIGKILL. Descendants that outlive the child (a detached Chromium) are swept afterwards.
    public func terminate() async {
        var tree = lock.withLock { knownDescendants }
        collectDescendants(into: &tree)
        closeStdin()
        var done = await waitExit(1)
        if !done {
            collectDescendants(into: &tree)
            killpg(pid, SIGTERM); ProcessTree.signal(tree, SIGTERM)
            done = await waitExit(3)
        }
        if !done {
            collectDescendants(into: &tree)
            killpg(pid, SIGKILL); ProcessTree.signal(tree, SIGKILL)
            _ = await waitExit(2)
        }
        await ProcessTree.sweep(tree)
    }
}
