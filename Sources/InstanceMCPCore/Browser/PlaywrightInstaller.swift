import Foundation
import Darwin

/// Downloads, verifies, installs, updates and removes the managed Playwright (R7.1 to R7.7).
///
/// Everything it downloads is checked against the manifest built into the signed app before it is
/// used or extracted. It never adds or removes `com.apple.quarantine`. A first install and an
/// update are the same flow; an update never starts unless the caller asks for it. The managed
/// tier reads `install.json` on every call, so nothing here needs a restart.
public final class PlaywrightInstaller: @unchecked Sendable {
    // MARK: configuration

    let root: URL
    let manifest: PlaywrightManifest
    let archProvider: any ArchProvider
    let downloader: any ArtifactDownloader
    let verifier: any NodeSignatureVerifying
    let packageJSON: String
    let lockfileJSON: String
    let allowLoopbackHTTP: Bool
    let freeDisk: @Sendable (URL) -> Int64
    let now: @Sendable () -> Date
    let lockTries: Int
    let lockInterval: UInt64
    let npmTimeout: TimeInterval
    let healthTimeout: TimeInterval
    private let stopManaged: @Sendable () async -> Void
    private let invalidateLaunch: @Sendable () async -> Void
    private let endRemoval: @Sendable () -> Void
    private let verifyServing: @Sendable () async -> Bool
    private let onRemoved: @Sendable () -> Void
    private let log: @Sendable (String) -> Void
    let chromeChecker: any InstalledChromeChecking

    private let stateLock = NSLock()
    private var current: Task<Result<PlaywrightInstallState, PlaywrightInstallFailure>, Never>?

    /// The production installer: the embedded manifest, the real downloader and the Security
    /// framework signature check.
    public static func standard(root: URL,
                                stopManaged: @escaping @Sendable () async -> Void,
                                invalidateLaunch: @escaping @Sendable () async -> Void,
                                endRemoval: @escaping @Sendable () -> Void,
                                verifyServing: @escaping @Sendable () async -> Bool,
                                onRemoved: @escaping @Sendable () -> Void,
                                log: @escaping @Sendable (String) -> Void,
                                chromeChecker: any InstalledChromeChecking = InstalledChromeChecker()) -> PlaywrightInstaller {
        let m = PlaywrightManifest.embedded
        return PlaywrightInstaller(root: root, manifest: m, archProvider: SystemArchProvider(),
                                   downloader: URLSessionArtifactDownloader(policy: .production(manifest: m)),
                                   verifier: SecurityFrameworkNodeVerifier(),
                                   packageJSON: PlaywrightPins.packageJSON, lockfileJSON: PlaywrightPins.lockfileJSON,
                                   allowLoopbackHTTP: false, freeDisk: { PlaywrightInstaller.systemFreeDisk($0) }, now: { Date() },
                                   lockTries: 50, lockInterval: 100_000_000, npmTimeout: 600, healthTimeout: 60,
                                   stopManaged: stopManaged, invalidateLaunch: invalidateLaunch, endRemoval: endRemoval,
                                   verifyServing: verifyServing, onRemoved: onRemoved, log: log,
                                   chromeChecker: chromeChecker)
    }

    init(root: URL, manifest: PlaywrightManifest, archProvider: any ArchProvider, downloader: any ArtifactDownloader,
         verifier: any NodeSignatureVerifying, packageJSON: String, lockfileJSON: String, allowLoopbackHTTP: Bool,
         freeDisk: @escaping @Sendable (URL) -> Int64, now: @escaping @Sendable () -> Date,
         lockTries: Int, lockInterval: UInt64, npmTimeout: TimeInterval, healthTimeout: TimeInterval,
         stopManaged: @escaping @Sendable () async -> Void,
         invalidateLaunch: @escaping @Sendable () async -> Void,
         endRemoval: @escaping @Sendable () -> Void,
         verifyServing: @escaping @Sendable () async -> Bool,
         onRemoved: @escaping @Sendable () -> Void, log: @escaping @Sendable (String) -> Void,
         chromeChecker: any InstalledChromeChecking = InstalledChromeChecker()) {
        self.chromeChecker = chromeChecker
        self.root = root; self.manifest = manifest; self.archProvider = archProvider; self.downloader = downloader
        self.verifier = verifier; self.packageJSON = packageJSON; self.lockfileJSON = lockfileJSON
        self.allowLoopbackHTTP = allowLoopbackHTTP; self.freeDisk = freeDisk; self.now = now
        self.lockTries = lockTries; self.lockInterval = lockInterval; self.npmTimeout = npmTimeout
        self.healthTimeout = healthTimeout; self.stopManaged = stopManaged; self.invalidateLaunch = invalidateLaunch; self.endRemoval = endRemoval
        self.verifyServing = verifyServing
        self.onRemoved = onRemoved; self.log = log
    }

    static func systemFreeDisk(_ url: URL) -> Int64 {
        var s = statfs()
        guard statfs(url.path, &s) == 0 else { return 0 }
        return Int64(s.f_bavail) * Int64(s.f_bsize)
    }

    private func emit(_ e: InstallLogEvent) { log(e.line) }

    // MARK: public API

    /// For the consent text: every number comes from the manifest.
    public func plan() -> PlaywrightInstallPlan {
        PlaywrightInstallPlan(manifest: manifest, arch: archProvider.arch, root: root)
    }

    /// Reads `install.json` and checks the files exist. No network and no child process.
    public func state() -> PlaywrightInstallState {
        guard let rec = readRecord() else {
            return FileManager.default.fileExists(atPath: root.appendingPathComponent("install.json").path) ? .invalid : .notInstalled
        }
        guard Self.safeVersion(rec.version) else { return .invalid }
        let base = root.appendingPathComponent(rec.version, isDirectory: true)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: base.path, isDirectory: &isDir), isDir.boolValue,
              fm.isExecutableFile(atPath: base.appendingPathComponent("node/bin/node").path),
              fm.fileExists(atPath: base.appendingPathComponent("pkg/node_modules/@playwright/mcp/cli.js").path),
              rec.systemChrome != nil || fm.isExecutableFile(atPath: base.appendingPathComponent(rec.chromiumExecutable).path) else { return .invalid }
        var stale = false
        if let installed = rec.chromiumReleasedAt.flatMap(PlaywrightManifest.parseDay),
           let latest = PlaywrightManifest.parseDay(manifest.chromium.releasedAt) {
            stale = latest.timeIntervalSince(installed) > Double(manifest.staleAfterDays) * 86400
        }
        return .installed(id: rec.version, updateAvailable: rec.version != manifest.id, stale: stale)
    }

    /// Which browser the installed record drives, or nil when nothing usable is installed.
    public func selectedEngine() -> BrowserEngine? {
        guard case .installed = state(), let r = readRecord() else { return nil }
        return r.systemChrome != nil ? .installedChrome : .downloadedChromium
    }

    /// The installed-Chrome choice stored in the record: the path and the version at consent (not the live version).
    public func installedChromeSelection() -> (appPath: String, versionAtConsent: String)? {
        guard case .installed = state(), let c = readRecord()?.systemChrome else { return nil }
        return (c.appPath, c.versionAtConsent)
    }

    /// A Google Chrome.app exists in /Applications or ~/Applications (no signature check).
    public func installedChromeDetected() -> Bool { chromeChecker.isInstalled() }

    /// The full check the install and each launch of the browser run (a launch may reuse the check made just before it): location, bundle identity, Google LLC signature, minimum version.
    public func checkInstalledChrome() -> Result<InstalledChrome, InstalledChromeProblem> { chromeChecker.check() }

    /// The version in the Chrome bundle now (no signature check), for a status line.
    public func installedChromeLiveVersion() -> String? {
        installedChromeSelection().flatMap { chromeChecker.displayVersion(appPath: $0.appPath) }
    }

    /// One flow for a first install and for an update. With `.installedChrome` the Chromium is not downloaded: the
    /// Node.js and the MCP server are installed and checked as usual, and the health check drives the user's Chrome.
    public func install(engine: BrowserEngine = .downloadedChromium,
                        progress: @escaping @Sendable (PlaywrightInstallProgress) -> Void)
        async -> Result<PlaywrightInstallState, PlaywrightInstallFailure> {
        // One install at a time in this process, so `cancel()` always reaches the running one.
        let started: Task<Result<PlaywrightInstallState, PlaywrightInstallFailure>, Never>? = stateLock.withLock {
            if current != nil { return nil }
            let t = Task { await self.runInstall(engine, progress) }
            current = t
            return t
        }
        guard let task = started else { return .failure(.lockHeld) }
        let r = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        stateLock.withLock { if current == task { current = nil } }
        return r
    }

    /// Stops a running install, kills its children and removes its staging directory.
    public func cancel() async {
        let t = stateLock.withLock { current }
        t?.cancel()
        _ = await t?.value
    }

    /// Deletes what the installer created under the root, including the browser profile. Idempotent.
    public func remove() async -> Result<Void, PlaywrightInstallFailure> {
        let fm = FileManager.default
        switch rootIsPlainDirectory() {
        case .none: onRemoved(); emit(.removed); return .success(())
        case .some(false): emit(.installFailed("root_not_directory")); return .failure(.other("root_not_directory"))
        case .some(true): break
        }
        let lockFD: Int32
        do { lockFD = try await acquireLock() }
        catch let f as PlaywrightInstallFailure { return .failure(f) }
        catch { return .failure(.other("lock")) }
        // Only what this installer wrote: a record it wrote (`manifestId`) owns install.json, profile
        // and output; a version directory must carry the ownership marker.
        // An unreadable install.json proves nothing about ownership, so it, the profile and the output
        // stay; marked version directories are still removed.
        let ownsRoot = recordIsOurs(readRecord())
        // install.json goes first so a concurrent locate() cannot mint a post-invalidation spec against a
        // still-present manifest or respawn the child from a directory being deleted (#208).
        // Abort if unlinking an owned manifest fails (other than already absent) so we never delete dirs behind a live manifest.
        if ownsRoot {
            do { try fm.removeItem(at: root.appendingPathComponent("install.json")) }
            catch let err as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileNoSuchFileError {}
            catch {
                releaseLock(lockFD)
                emit(.installFailed("remove_failed"))
                return .failure(.other("remove_failed"))
            }
        }
        // Mark removal in progress (so locate() fails closed even when ownsRoot == false leaves install.json on disk),
        // bump the launch-gate generation (invalidating any spec that already read install.json), and drain any
        // in-flight `.before` -> `launcher.launch` critical sections BEFORE stopping children or deleting dirs (#208).
        await invalidateLaunch()
        defer { endRemoval() }
        await stopManaged()
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        for n in names where n != ".install.lock" && isOurs(n, ownsRoot: ownsRoot) {
            let url = root.appendingPathComponent(n)
            if n.hasPrefix(Self.registryInitPrefix) {
                guard let id = orphanRegistryInitIdentity(n), Self.sameDirectory(url, id) else { continue }
            }
            do { try fm.removeItem(at: url) }
            catch { releaseLock(lockFD); emit(.installFailed("remove_failed")); return .failure(.other("remove_failed")) }
        }
        releaseLock(lockFD)
        // Only an empty directory is removed: anything the installer did not create stays.
        rmdir(root.path)
        onRemoved()
        emit(.removed)
        return .success(())
    }

    /// At launch: removes staging directories and orphaned version directories left by a crash,
    /// Does nothing while another install holds the lock.
    public func sweepStaging() {
        let fm = FileManager.default
        guard rootIsPlainDirectory() == true else { return }
        // One non-waiting attempt at the same lock an install holds: a live holder means no sweep.
        guard let lockFD = try? tryLock() else { return }
        defer { releaseLock(lockFD) }
        let keep = readRecord()?.version
        var n = 0
        for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let url = root.appendingPathComponent(name)
            let isStaging = hasStagingMarker(name)
            let isOrphan = name != keep && hasOwnershipMarker(name)
            if isStaging || isOrphan {
                if (try? fm.removeItem(at: url)) != nil { n += 1 }
            } else if let id = orphanRegistryInitIdentity(name), Self.sameDirectory(url, id) {
                if (try? fm.removeItem(at: url)) != nil { n += 1 }
            }
        }
        if n > 0 { emit(.swept(n)) }
    }

    // MARK: names

    static func safeVersion(_ v: String) -> Bool {
        !v.isEmpty && !v.contains("/") && v != "." && v != ".." && !v.hasPrefix(".")
    }

    static let ownershipMarker = ".oab-owned"
    /// Marks the profile and output directories this installer created (kept apart from the version marker,
    /// so the orphan sweep never mistakes them for version directories).
    static let dataMarker = ".oab-owned-data"
    static let dataMarkerContent = Data("oab-computer playwright install\n".utf8)
    static let registryInitPrefix = ".registry-init-"

    func hasDataMarker(_ name: String) -> Bool {
        var st = stat()
        let dir = root.appendingPathComponent(name)
        guard lstat(dir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        return lstat(dir.appendingPathComponent(Self.dataMarker).path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    /// A `profile` or `output` that exists must be a real directory this installer created (it carries the
    /// data marker). Anything else is the user's: the install stops and leaves it untouched, because the
    /// browser would write into it.
    func checkDataDir(_ name: String) throws {
        var st = stat()
        guard lstat(root.appendingPathComponent(name).path, &st) == 0 else { return }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw PlaywrightInstallFailure.other("commit_collision") }
        guard hasDataMarker(name) else { throw PlaywrightInstallFailure.other("foreign_data") }
    }

    /// Written into every staging directory right after it is created: a UUID-shaped name alone proves nothing.
    static let stagingMarker = ".oab-staging"

    func hasStagingMarker(_ name: String) -> Bool {
        guard Self.hasUUIDSuffix(name, prefix: ".staging-") else { return false }
        var st = stat()
        let dir = root.appendingPathComponent(name)
        guard lstat(dir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        return lstat(dir.appendingPathComponent(Self.stagingMarker).path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    /// An orphaned `.registry-init-<UUID>` temp directory left by a crash before atomic `renamex_np`
    /// publish of `registry/`. Matches only the exact producer shape: canonical uppercase UUID suffix,
    /// plain directory owned by `geteuid()` with mode `0700`, whose contents are either empty or solely
    /// a regular `.oab-owned-data` marker file with the exact expected size and bytes.
    /// Returns the verified `(st_dev, st_ino)` so callers can re-verify immediately before deletion.
    func orphanRegistryInitIdentity(_ name: String) -> (dev_t, ino_t)? {
        guard name.hasPrefix(Self.registryInitPrefix) else { return nil }
        let suffix = String(name.dropFirst(Self.registryInitPrefix.count))
        guard UUID(uuidString: suffix)?.uuidString == suffix else { return nil }
        var st = stat()
        let dir = root.appendingPathComponent(name)
        guard lstat(dir.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == geteuid(),
              (st.st_mode & 0o7777) == 0o700 else { return nil }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return nil }
        if entries.isEmpty { return (st.st_dev, st.st_ino) }
        guard entries == [Self.dataMarker] else { return nil }
        let markerURL = dir.appendingPathComponent(Self.dataMarker)
        var markerSt = stat()
        guard lstat(markerURL.path, &markerSt) == 0,
              (markerSt.st_mode & S_IFMT) == S_IFREG,
              markerSt.st_size == off_t(Self.dataMarkerContent.count),
              let data = try? Data(contentsOf: markerURL),
              data == Self.dataMarkerContent else { return nil }
        return (st.st_dev, st.st_ino)
    }

    func isOrphanRegistryInit(_ name: String) -> Bool {
        orphanRegistryInitIdentity(name) != nil
    }

    private static func sameDirectory(_ url: URL, _ id: (dev_t, ino_t)) -> Bool {
        var s = stat()
        return lstat(url.path, &s) == 0 && (s.st_mode & S_IFMT) == S_IFDIR && s.st_dev == id.0 && s.st_ino == id.1
    }

    /// A leftover temp file is ours only if it is a regular file holding a record this installer would write.
    func isOwnTempRecord(_ name: String) -> Bool {
        guard Self.hasUUIDSuffix(name, prefix: "install.json.tmp-") else { return false }
        var st = stat()
        let p = root.appendingPathComponent(name).path
        guard lstat(p, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size < 65536,
              let d = try? Data(contentsOf: URL(fileURLWithPath: p)),
              let r = try? JSONDecoder().decode(Record.self, from: d) else { return false }
        return r.manifestId != nil
    }

    static func hasUUIDSuffix(_ name: String, prefix: String) -> Bool {
        name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
    }

    /// A version directory this installer created carries a regular marker file written before the rename.
    static func hasOwnershipMarker(root: URL, name: String) -> Bool {
        guard PlaywrightManifest.isSafeID(name) else { return false }
        var st = stat()
        let dir = root.appendingPathComponent(name)
        guard lstat(dir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        return lstat(dir.appendingPathComponent(ownershipMarker).path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    func hasOwnershipMarker(_ name: String) -> Bool {
        Self.hasOwnershipMarker(root: root, name: name)
    }

    /// Entries the installer creates; `remove` deletes only these.
    func isOurs(_ name: String, ownsRoot: Bool) -> Bool {
        if hasStagingMarker(name) || isOwnTempRecord(name) || isOrphanRegistryInit(name) { return true }
        if ownsRoot, name == "install.json" { return true }
        // profile, output and registry are ours only if this installer created them (they carry its marker).
        if ownsRoot, ["profile", "output", "registry"].contains(name), hasDataMarker(name) { return true }
        return hasOwnershipMarker(name)
    }

    // MARK: install.json

    struct Digests: Codable { let node: String; let chromium: String?; let lockfile: String }
    struct Record: Codable {
        var version: String
        var chromiumExecutable: String
        var manifestId: String?
        var arch: String?
        var chromiumRevision: String?
        var chromiumReleasedAt: String?
        var installedAt: String?
        var previous: String?
        var digests: Digests?
        /// Set only after the user agreed to drive their installed Google Chrome. Not pinned, no digest.
        var systemChrome: SystemChromeRecord?
    }

    /// A record is the installer's own only if `manifestId` names its version AND that version directory
    /// carries the ownership marker the installer wrote. Hand-written JSON cannot fake the marker check.
    func recordIsOurs(_ r: Record?) -> Bool {
        guard let r, let id = r.manifestId, id == r.version, Self.safeVersion(r.version) else { return false }
        return hasOwnershipMarker(r.version)
    }

    func readRecord() -> Record? {
        guard let d = try? Data(contentsOf: root.appendingPathComponent("install.json")) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: d)
    }

    /// Writes `data` to a temp file and renames it over `url`, but only if `url` still holds `replacing`
    /// (nil: it must not exist). A file changed by someone else meanwhile is never overwritten.
    func writeAtomically(_ data: Data, to url: URL, replacing: Data?) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent("install.json.tmp-\(UUID().uuidString)")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PlaywrightInstallFailure.other("write_install_json") }
        var off = 0
        let ok: Bool = data.withUnsafeBytes { raw in
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + off, raw.count - off)
                if n > 0 { off += n } else if n < 0 && errno == EINTR { continue } else { return false }
            }
            return true
        }
        fsync(fd)
        Darwin.close(fd)
        guard ok else { unlink(tmp.path); throw PlaywrightInstallFailure.other("write_install_json") }
        guard let expected = replacing else {
            // Nothing to replace: the rename must not clobber a file that appears now.
            guard renamex_np(tmp.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
                let exists = errno == EEXIST
                unlink(tmp.path)
                throw PlaywrightInstallFailure.other(exists ? "foreign_install" : "write_install_json")
            }
            return
        }
        // Compare and swap without a window: take the current file by renaming it away (atomic), check what
        // was taken, then install ours only if nothing has appeared at the name since.
        let grab = url.deletingLastPathComponent().appendingPathComponent("install.json.grab-\(UUID().uuidString)")
        guard rename(url.path, grab.path) == 0 else { unlink(tmp.path); throw PlaywrightInstallFailure.other("foreign_install") }
        guard (try? Data(contentsOf: grab)) == expected else {
            // Not what this installer expected: put it back untouched (if the name is taken, the newer file
            // wins and the taken one stays under its grab name; nothing is deleted).
            _ = renamex_np(grab.path, url.path, UInt32(RENAME_EXCL))
            unlink(tmp.path)
            throw PlaywrightInstallFailure.other("foreign_install")
        }
        guard renamex_np(tmp.path, url.path, UInt32(RENAME_EXCL)) == 0 else {
            // Someone created the config in the gap: theirs stays, ours is dropped.
            let exists = errno == EEXIST
            unlink(tmp.path)
            if exists {
                unlink(grab.path)   // a newer config took the name; the grabbed one is the stale copy
            } else {
                // The old selection must survive a failed write: put it back (never delete it).
                _ = renamex_np(grab.path, url.path, UInt32(RENAME_EXCL))
            }
            throw PlaywrightInstallFailure.other(exists ? "foreign_install" : "write_install_json")
        }
        unlink(grab.path)
    }

    // MARK: lock

    private var lockURL: URL { root.appendingPathComponent(".install.lock") }

    /// `nil` when the root does not exist, `true` for a real directory, `false` for a symlink or any
    /// other kind of file: a root that is not a plain directory is never used, created in or cleaned.
    func rootIsPlainDirectory() -> Bool? {
        var st = stat()
        if lstat(root.path, &st) != 0 { return errno == ENOENT ? nil : false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    /// One non-waiting attempt at the kernel lock: `flock(2)` on a regular file, held through the open
    /// descriptor. The kernel drops it when the process exits, so there is no stale owner to judge.
    /// Returns the descriptor, or nil if another holder has it.
    static func tryLock(root: URL) throws -> Int32? {
        let lockPath = root.appendingPathComponent(".install.lock").path
        let fd = open(lockPath, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PlaywrightInstallFailure.other("lock") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            close(fd)
            if busy { return nil }
            throw PlaywrightInstallFailure.other("lock")
        }
        // The previous holder unlinks the file on release: a lock taken on an unlinked inode is no lock.
        var a = stat(), b = stat()
        guard fstat(fd, &a) == 0, lstat(lockPath, &b) == 0, a.st_ino == b.st_ino, a.st_dev == b.st_dev,
              (b.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            return nil
        }
        return fd
    }

    private func tryLock() throws -> Int32? {
        try Self.tryLock(root: root)
    }

    /// Unlinks while still holding the lock, then closes: a waiter that opened the old file sees the
    /// mismatch in `tryLock` and starts over.
    static func releaseLock(_ fd: Int32, root: URL) {
        unlink(root.appendingPathComponent(".install.lock").path)
        close(fd)
    }

    private func acquireLock() async throws -> Int32 {
        switch rootIsPlainDirectory() {
        case .some(false): throw PlaywrightInstallFailure.other("root_not_directory")
        case .none:
            do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            catch { throw PlaywrightInstallFailure.other("lock") }
            guard rootIsPlainDirectory() == true else { throw PlaywrightInstallFailure.other("root_not_directory") }
        case .some(true): break
        }
        for _ in 0..<lockTries {
            if let fd = try tryLock() { return fd }
            do { try await Task.sleep(nanoseconds: lockInterval) } catch { throw PlaywrightInstallFailure.cancelled }
        }
        throw PlaywrightInstallFailure.lockHeld
    }

    private func releaseLock(_ fd: Int32) { Self.releaseLock(fd, root: root) }

    // MARK: the flow

    private func runInstall(_ engine: BrowserEngine, _ progress: @escaping @Sendable (PlaywrightInstallProgress) -> Void)
        async -> Result<PlaywrightInstallState, PlaywrightInstallFailure> {
        emit(.installStart(id: manifest.id))
        if engine == .installedChrome { emit(.chromeInstall) }
        do {
            let s = try await doInstall(engine, progress)
            emit(.installOK(id: manifest.id))
            return .success(s)
        } catch let f as PlaywrightInstallFailure {
            emit(.installFailed(f.errorClass))
            return .failure(f)
        } catch is CancellationError {
            emit(.installFailed("cancelled"))
            return .failure(.cancelled)
        } catch {
            emit(.installFailed("internal"))
            return .failure(.other("internal"))
        }
    }

    private func step(_ s: PlaywrightInstallStep, _ f: Double? = nil, _ progress: @Sendable (PlaywrightInstallProgress) -> Void) throws {
        if Task.isCancelled { throw PlaywrightInstallFailure.cancelled }
        emit(.step(s))
        progress(PlaywrightInstallProgress(step: s, fraction: f))
    }

    /// Runs `body` off the cooperative pool: extraction and hashing block for seconds.
    private func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
            DispatchQueue.global(qos: .userInitiated).async { c.resume(with: Result { try body() }) }
        }
    }

    private func doInstall(_ engine: BrowserEngine, _ progress: @escaping @Sendable (PlaywrightInstallProgress) -> Void) async throws -> PlaywrightInstallState {
        guard manifest.validate(allowLoopbackHTTP: allowLoopbackHTTP).isEmpty,
              manifest.validateEmbeddedFiles(packageJSON: packageJSON, lockfileJSON: lockfileJSON).isEmpty else {
            throw PlaywrightInstallFailure.other("manifest_invalid")
        }
        let arch = archProvider.arch
        guard let nodeArt = manifest.nodeArtifact(arch), let crArt = manifest.chromiumArtifact(arch),
              let crExec = crArt.executable else { throw PlaywrightInstallFailure.other("manifest_invalid") }
        try step(.preflight, nil, progress)
        // The user's Chrome is checked before anything is downloaded: location, identity, signature, version.
        var chrome: InstalledChrome?
        if engine == .installedChrome {
            switch chromeChecker.check() {
            case .success(let c): chrome = c
            case .failure(let p): throw PlaywrightInstallFailure.other(p.errorClass)
            }
        }
        let lockFD = try await acquireLock()
        defer { releaseLock(lockFD) }
        // Before any download: foreign profile/output/registry data stops the install now.
        for d in ["profile", "output", "registry"] { try checkDataDir(d) }

        // An install.json this installer did not write (no `manifestId`, or unreadable) is the user's
        // configuration: it is never replaced, and nothing it points at is touched.
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("install.json").path),
           !recordIsOurs(readRecord()) {
            throw PlaywrightInstallFailure.other("foreign_install")
        }
        // The install.json as it was when the install began: the commit replaces exactly this, or nothing.
        let initialBytes = try? Data(contentsOf: root.appendingPathComponent("install.json"))
        let before = state()
        // Already installed with the same browser: nothing to do. A different browser is a change of choice.
        let beforeRecord = readRecord()
        let sameEngine: Bool = {
            switch engine {
            case .downloadedChromium: return beforeRecord?.systemChrome == nil
            case .installedChrome: return beforeRecord?.systemChrome?.appPath == chrome?.appPath
            }
        }()
        if case .installed(let id, _, _) = before, id == manifest.id, sameEngine { return before }

        // Preflight: free disk at least three times the download (or what the install may use).
        let withChromium = engine == .downloadedChromium
        let needed = withChromium ? max(Int64(manifest.freeDiskFactor) * manifest.downloadBytes(arch), manifest.diskBytes(arch))
            : max(Int64(manifest.freeDiskFactor) * manifest.downloadBytesWithoutChromium(arch), manifest.diskBytesWithoutChromium(arch))
        let available = freeDisk(root)
        if available < needed { throw PlaywrightInstallFailure.notEnoughDisk(needed: needed, available: available) }

        // Staging: fresh, 0700, and checked to be a real directory of ours.
        let fm = FileManager.default
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(staging.path, 0o700) == 0 else { throw PlaywrightInstallFailure.other("staging") }
        defer { try? fm.removeItem(at: staging) }
        do { try Data("oab-computer playwright staging\n".utf8).write(to: staging.appendingPathComponent(Self.stagingMarker)) }
        catch { throw PlaywrightInstallFailure.other("staging") }
        var st = stat()
        guard lstat(staging.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == geteuid() else {
            throw PlaywrightInstallFailure.other("staging")
        }
        let dl = staging.appendingPathComponent("dl", isDirectory: true)
        try fm.createDirectory(at: dl, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        // Download and verify, size then digest, into staging.
        let nodeFile = dl.appendingPathComponent("node.tar.gz")
        let crFile = dl.appendingPathComponent("chromium.zip")
        let downloads = [(PlaywrightInstallStep.downloadNode, nodeArt, nodeFile), (.downloadChromium, crArt, crFile)]
        for (s, art, file) in withChromium ? downloads : Array(downloads.prefix(1)) {
            try step(s, 0, progress)
            guard let url = URL(string: art.url) else { throw PlaywrightInstallFailure.other("manifest_invalid") }
            let total = Double(art.size)
            try await downloader.download(from: url, to: file.path, expectedSize: art.size, expectedSHA256: art.sha256) { got in
                progress(PlaywrightInstallProgress(step: s, fraction: min(1, Double(got) / total)))
            }
        }

        // Package files from the embedded constants (digests were checked above).
        let pkg = staging.appendingPathComponent("pkg", isDirectory: true)
        try fm.createDirectory(at: pkg, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try Data(packageJSON.utf8).write(to: pkg.appendingPathComponent("package.json"))
        try Data(lockfileJSON.utf8).write(to: pkg.appendingPathComponent("package-lock.json"))

        // Validate, then extract, with the app's own extractor.
        try step(.extract, nil, progress)
        let nodeDir = staging.appendingPathComponent("node", isDirectory: true)
        let crDir = staging.appendingPathComponent("chromium", isDirectory: true)
        try await blocking {
            let all = [(nodeFile, nodeArt, nodeDir, ArchiveFormat.tarGz), (crFile, crArt, crDir, .zip)]
            for (file, art, dir, format) in withChromium ? all : Array(all.prefix(1)) {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                let plan = try SafeArchiveExtractor.validate(file: file, format: format, limits: ArchiveLimits(art))
                try SafeArchiveExtractor.extract(plan, from: file, into: dir)
            }
        } mapError: { e in
            if let a = e as? SafeArchiveError { return a.reason == .io ? PlaywrightInstallFailure.other("extract_io") : .archiveRejected }
            return e
        }
        try? fm.removeItem(at: dl)

        // Node's signature, before it ever runs.
        try step(.signature, nil, progress)
        let nodeBin = nodeDir.appendingPathComponent("bin/node")
        guard Self.isRegularExecutable(nodeBin.path),
              verifier.verify(executable: nodeBin, teamIdentifier: manifest.node.teamIdentifier) else {
            throw PlaywrightInstallFailure.nodeSignature
        }

        // Packages.
        try step(.packages, nil, progress)
        try NpmRunner.prepare(staging: staging)
        switch await NpmRunner.run(staging: staging, timeout: npmTimeout) {
        case .ok: break
        case .offline: throw PlaywrightInstallFailure.offline
        case .integrity: throw PlaywrightInstallFailure.digestMismatch
        case .cancelled: throw PlaywrightInstallFailure.cancelled
        case .timedOut: throw PlaywrightInstallFailure.interrupted
        case .failed: throw PlaywrightInstallFailure.other("packages_failed")
        }
        let cli = pkg.appendingPathComponent("node_modules/@playwright/mcp/cli.js")
        let chromiumBin = chrome.map { URL(fileURLWithPath: $0.executablePath) } ?? crDir.appendingPathComponent(crExec)
        guard fm.fileExists(atPath: cli.path), Self.isRegularExecutable(chromiumBin.path) else {
            throw PlaywrightInstallFailure.healthCheckFailed
        }

        // Health check from staging, headless.
        try step(.healthCheck, nil, progress)
        // The installed Chrome is checked again right before it is launched: the earlier check ran before
        // the downloads, and the app may have been updated or replaced since. The executable this second
        // check returns is the one launched.
        var launchBin = chromiumBin
        if engine == .installedChrome {
            switch chromeChecker.check() {
            case .success(let c): launchBin = URL(fileURLWithPath: c.executablePath); chrome = c
            case .failure(let p): throw PlaywrightInstallFailure.other(p.errorClass)
            }
            guard Self.isRegularExecutable(launchBin.path) else { throw PlaywrightInstallFailure.healthCheckFailed }
        }
        try await healthCheck(staging: staging, node: nodeBin.path, cli: cli.path, chromium: launchBin.path)
        for n in ["hc-profile", "hc-output", "registry", "npm-cache", "home", "tmp", "user.npmrc", "global.npmrc"] {
            try? fm.removeItem(at: staging.appendingPathComponent(n))
        }

        // Commit: mark the directory as ours, rename staging to <root>/<id>, then write install.json by write then rename.
        try step(.commit, nil, progress)
        var createdDirs: [String] = []
        for d in ["profile", "output", "registry"] {
            let u = root.appendingPathComponent(d)
            var dst = stat()
            if lstat(u.path, &dst) == 0 {
                try checkDataDir(d)
                continue
            }
            createdDirs.append(d)
            try fm.createDirectory(at: u, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            do { try Self.dataMarkerContent.write(to: u.appendingPathComponent(Self.dataMarker)) }
            catch { throw PlaywrightInstallFailure.other("commit") }
        }
        let target = root.appendingPathComponent(manifest.id, isDirectory: true)
        // Only a directory this installer marked may be replaced; anything else at that name stays.
        var tst = stat()
        if lstat(target.path, &tst) == 0 {
            guard hasOwnershipMarker(manifest.id) else { throw PlaywrightInstallFailure.other("commit_collision") }
        }
        let oldBytes = initialBytes
        guard (try? Data(contentsOf: root.appendingPathComponent("install.json"))) == initialBytes else {
            throw PlaywrightInstallFailure.other("foreign_install")
        }
        let old = readRecord()
        let hadInstall = old != nil
        unlink(staging.appendingPathComponent(Self.stagingMarker).path)
        do { try Data("oab-computer playwright install\n".utf8).write(to: staging.appendingPathComponent(Self.ownershipMarker)) }
        catch { throw PlaywrightInstallFailure.other("commit") }
        // A directory of ours already at the name (a same-version engine switch, or a leftover) is moved
        // beside the new one, not deleted: it is only removed after the new install served, and put back
        // if anything fails before that.
        var backup: URL?
        var backupID: (dev_t, ino_t)?
        if lstat(target.path, &tst) == 0 {
            let b = root.appendingPathComponent("\(manifest.id).prev-\(UUID().uuidString)", isDirectory: true)
            backupID = (tst.st_dev, tst.st_ino)
            guard rename(target.path, b.path) == 0 else { throw PlaywrightInstallFailure.other("commit") }
            backup = b
        }
        // The installer deletes a directory only if it is still the very object it created or moved:
        // same device and inode, a plain directory. A replacement put there meanwhile is left alone.
        func sameDirectory(_ u: URL, _ id: (dev_t, ino_t)?) -> Bool {
            guard let id else { return false }
            var s = stat()
            return lstat(u.path, &s) == 0 && (s.st_mode & S_IFMT) == S_IFDIR && s.st_dev == id.0 && s.st_ino == id.1
        }
        var committedID: (dev_t, ino_t)?
        var sst = stat()
        if lstat(staging.path, &sst) == 0 { committedID = (sst.st_dev, sst.st_ino) }
        func restoreBackup() {
            let targetIsOurs = sameDirectory(target, committedID)
            if targetIsOurs { try? fm.removeItem(at: target) }
            // Put the old install back only into an empty slot, and only if it is still the one we moved.
            if let b = backup, sameDirectory(b, backupID) {
                var t = stat()
                if lstat(target.path, &t) != 0 { _ = rename(b.path, target.path) }
            }
        }
        guard rename(staging.path, target.path) == 0 else { restoreBackup(); throw PlaywrightInstallFailure.other("commit") }
        let rec = Record(version: manifest.id, chromiumExecutable: withChromium ? "chromium/" + crExec : "", manifestId: manifest.id,
                         arch: arch.rawValue, chromiumRevision: withChromium ? manifest.chromium.revision : nil,
                         chromiumReleasedAt: withChromium ? manifest.chromium.releasedAt : nil,
                         installedAt: ISO8601DateFormatter().string(from: now()),
                         previous: old.map(\.version).flatMap { $0 == manifest.id ? nil : $0 },
                         digests: Digests(node: nodeArt.sha256, chromium: withChromium ? crArt.sha256 : nil, lockfile: manifest.mcp.lockfileSHA256),
                         systemChrome: chrome.map { SystemChromeRecord(appPath: $0.appPath, versionAtConsent: $0.version,
                                                                       consentedAt: ISO8601DateFormatter().string(from: now())) })
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let recData = try enc.encode(rec)

        // Switch: the old process stops first, so two children never share one profile.
        try step(.switchOver, nil, progress)
        if hadInstall { await stopManaged() }
        do { try writeAtomically(recData, to: root.appendingPathComponent("install.json"), replacing: oldBytes) }
        catch {
            restoreBackup()
            if !hadInstall { for d in createdDirs { try? fm.removeItem(at: root.appendingPathComponent(d)) } }
            throw error
        }
        let serving = await verifyServing()
        guard serving else {
            // Roll back: the old install.json (or none), the old child, no new directory.
            await stopManaged()
            let ij = root.appendingPathComponent("install.json")
            if (try? Data(contentsOf: ij)) == recData {   // only our own record is rolled back
                if let oldBytes { try? writeAtomically(oldBytes, to: ij, replacing: recData) }
                else { try? fm.removeItem(at: ij) }
            }
            restoreBackup()
            if hadInstall { _ = await verifyServing() }   // bring the old version's child back
            else { for d in createdDirs { try? fm.removeItem(at: root.appendingPathComponent(d)) } }
            emit(.updateRolledBack)
            throw PlaywrightInstallFailure.healthCheckFailed
        }
        // The new version served once: the previous directory can go.
        if let b = backup, sameDirectory(b, backupID) { try? fm.removeItem(at: b) }
        for n in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where n != manifest.id && hasOwnershipMarker(n) {
            try? fm.removeItem(at: root.appendingPathComponent(n))
        }
        if let o = old, recordIsOurs(o), o.version != manifest.id, Self.safeVersion(o.version), hasOwnershipMarker(o.version) {
            let prev = o.version
            try? fm.removeItem(at: root.appendingPathComponent(prev))
        }
        return state()
    }

    static func isRegularExecutable(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && access(path, X_OK) == 0
    }

    // MARK: health check

    private func healthCheck(staging: URL, node: String, cli: String, chromium: String) async throws {
        let spec = ManagedPlaywrightLocator.launchSpec(
            node: node, cli: cli, chromium: chromium,
            profile: staging.appendingPathComponent("hc-profile").path, output: staging.appendingPathComponent("hc-output").path,
            workingDirectory: staging.path, headless: true)
        for d in ["hc-profile", "hc-output", "registry"] {
            try FileManager.default.createDirectory(at: staging.appendingPathComponent(d), withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let child: ManagedProcess
        do {
            child = try ManagedProcess.spawn(executable: spec.executable, arguments: spec.arguments,
                                             environment: spec.environment, workingDirectory: spec.workingDirectory)
        } catch { throw PlaywrightInstallFailure.healthCheckFailed }
        let client = StdioMCPClient(channel: child)
        let timeout = healthTimeout
        var failure: PlaywrightInstallFailure?
        do {
            try await withTaskCancellationHandler {
                let info = try await client.initialize(timeout: timeout)
                // The pinned package identifies itself as Playwright; anything else is not what was pinned.
                guard info["serverInfo"]?["name"]?.stringValue?.lowercased().contains("playwright") == true else {
                    throw PlaywrightInstallFailure.healthCheckFailed
                }
                let tools = try await client.listTools(timeout: timeout)
                let names = Set(tools.compactMap { $0["name"]?.stringValue })
                guard Set(BrowserToolCatalog.allNames).isSubset(of: names) else { throw PlaywrightInstallFailure.healthCheckFailed }
                // `initialize` and `tools/list` never start Chromium. One navigation does, so a
                // browser macOS refuses to run is found here and not at the first agent call.
                let r = try await client.callTool("browser_navigate", arguments: ["url": "about:blank"], timeout: timeout)
                if r["isError"]?.boolValue == true { throw PlaywrightInstallFailure.healthCheckFailed }
                _ = try? await client.callTool("browser_close", arguments: [:], timeout: 15)
            } onCancel: { Task { await client.close() } }
        } catch let f as PlaywrightInstallFailure {
            failure = f
        } catch {
            failure = .healthCheckFailed
        }
        if failure != nil, child.stderrClass == .launchRefused { failure = .launchRefused }
        if Task.isCancelled { failure = .cancelled }
        await client.close()
        await child.terminate()
        if let failure { throw failure }
    }
}

private extension PlaywrightInstaller {
    func blocking<T: Sendable>(_ body: @escaping @Sendable () throws -> T, mapError: @escaping @Sendable (Error) -> Error) async throws -> T {
        do { return try await blocking(body) } catch { throw mapError(error) }
    }
}
