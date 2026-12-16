import CryptoKit
import Foundation
import IOKit

/// Stable `computer_id` routing label for multi-computer reverse-attach
/// (`openab-computer#384`, `openab-computer#389`, `openab-pty#123`).
///
/// Threat model (`#389`):
/// - `computer_id` is a **routing label, not an identity claim** or authentication boundary.
/// - It is derived from controllable inputs (hostname + machine id) and exposed in attach URLs,
///   grant JSON, mint responses, runtime audit records (`computer={computer}`), and tool-name
///   prefixes (`<computer>__<tool>`). Anyone who can read those surfaces learns the label, and a
///   caller holding the admin credential can mint a secret for another computer's slot (the runtime
///   verifies `(session, computer_id)` + secret hash, not cryptographic possession of the machine).
/// - Verifiable computer identity, if ever needed, requires its own design (keypair signing or
///   runtime-registered certificates); a longer hash does not provide it.
///
/// Format contract (shared with `openab-pty` `ToolsHub` and `poc/reverse-attach-linux`):
/// - Matches `[a-zA-Z0-9_-]{1,64}`
/// - Must NOT contain `__` (double underscore)
///
/// Derivation rule:
/// - `{sanitized_host_label}-{sha256(machine_id)[0..<12]}`
/// - `sanitized_host_label` lowercases ASCII, keeps `[a-z0-9]`, collapses any other
///   run to `-`, trims leading/trailing `-`, truncates to 51 chars (trimming trailing `-`),
///   and falls back to `"computer"` if empty.
/// - `machine_id` on macOS is `IOPlatformUUID` (hardware UUID, stable across restarts
///   and app reinstalls), falling back to a persisted lowercase UUID in Application Support,
///   then `ProcessInfo.processInfo.hostName`. (Linux fallback generates 32 lowercase hex chars;
///   both are SHA-256 hashed in `derive(hostname:machineId:)`, keeping final `computer_id` parity.)
public enum ComputerIdentity {
    public static let maxLength = 64
    private static let maxLabelLength = 51
    private static let hashHexLength = 12

    private static let cachedLock = NSLock()
    private static var cachedId: String?

    /// Returns the stable `computer_id` for this Mac, cached for the process lifetime.
    public static func current() -> String {
        cachedLock.lock()
        if let cached = cachedId {
            cachedLock.unlock()
            return cached
        }
        cachedLock.unlock()

        let hostname = ProcessInfo.processInfo.hostName
        let machineId = readPlatformUUID() ?? readOrCreatePersistedMachineId() ?? hostname
        let derived = derive(hostname: hostname, machineId: machineId)

        cachedLock.lock()
        if let cached = cachedId {
            cachedLock.unlock()
            return cached
        }
        cachedId = derived
        cachedLock.unlock()
        return derived
    }

    /// Pure derivation of `computer_id` from `hostname` and `machineId`.
    /// Shared with `conformance/reverse_attach_vectors.json` and Rust `computer_id::derive`.
    public static func derive(hostname: String, machineId: String) -> String {
        let label = sanitizeHostLabel(hostname)
        let cleanMachine = asciiLowercased(machineId.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !cleanMachine.isEmpty else {
            return label
        }
        let digest = SHA256.hash(data: Data(cleanMachine.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let shortHash = String(hex.prefix(hashHexLength))
        return "\(label)-\(shortHash)"
    }

    /// Returns true iff `id` satisfies `openab-pty`'s `ComputerId` contract:
    /// `[a-zA-Z0-9_-]{1,64}` without `__`.
    public static func isValid(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= maxLength, !id.contains("__") else {
            return false
        }
        return id.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x61 && v <= 0x7A) // a-z
                || (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x30 && v <= 0x39) // 0-9
                || v == 0x5F                // _
                || v == 0x2D                // -
        }
    }

    private static func asciiLowercased(_ raw: String) -> String {
        var out = ""
        out.unicodeScalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            if scalar.value >= 0x41 && scalar.value <= 0x5A,
               let lower = UnicodeScalar(scalar.value + 0x20) {
                out.unicodeScalars.append(lower)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    static func sanitizeHostLabel(_ raw: String) -> String {
        // Strip common Bonjour `.local` suffix before sanitizing.
        let stripped: String
        let lower = asciiLowercased(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        if lower.hasSuffix(".local") {
            stripped = String(lower.dropLast(".local".count))
        } else {
            stripped = lower
        }
        var out = ""
        out.reserveCapacity(min(stripped.count, maxLabelLength))
        var lastWasHyphen = false
        for scalar in stripped.unicodeScalars {
            let v = scalar.value
            if (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) {
                out.unicodeScalars.append(scalar)
                lastWasHyphen = false
            } else if !out.isEmpty && !lastWasHyphen {
                out.append("-")
                lastWasHyphen = true
            }
            if out.count >= maxLabelLength { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "computer" : out
    }

    /// Reads the Mac's hardware `IOPlatformUUID` via IOKit.
    private static func readPlatformUUID() -> String? {
        let service = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("IOPlatformExpertDevice")
        )
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "IOPlatformUUID" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() as? String else {
            return nil
        }
        let trimmed = prop.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Fallback persistent ID in `~/Library/Application Support/oab-computer/computer-id`
    /// if IOKit is ever unavailable.
    ///
    /// Hardened (#389):
    /// - Created directory uses mode `0700` and created file uses mode `0600`; existing
    ///   directory/file is accepted iff it is a non-symlink owned by `geteuid()` with no
    ///   group/other bits (`(mode & 0o077) == 0`, e.g. `0700`/`0500` dir or `0600`/`0400` file).
    /// - Legacy fallback dirs/files with group/other bits (e.g. `0755`/`0644`) are intentionally
    ///   rejected (fail-closed) rather than silently `chmod`-migrated.
    /// - An existing blank file is rejected rather than silently overwritten.
    /// - New files are published with `renamex_np(..., RENAME_EXCL)` so concurrent creators
    ///   never overwrite each other; a creator that loses with `EEXIST` unlinks its temp file
    ///   and re-reads the winner's validated file.
    static func readOrCreatePersistedMachineId(
        at file: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/oab-computer/computer-id"),
        expectedUid: uid_t = geteuid(),
        beforePublish: (@Sendable () -> Void)? = nil
    ) -> String? {
        let dir = file.deletingLastPathComponent()
        guard ensurePrivateDirectory(dir, expectedUid: expectedUid) else { return nil }

        switch readValidatedPersistedMachineId(at: file, expectedUid: expectedUid) {
        case .ok(let existing):
            return existing
        case .invalid:
            return nil
        case .notFound:
            break
        }

        let generated = UUID().uuidString.lowercased()
        let tmp = dir.appendingPathComponent("computer-id.tmp.\(UUID().uuidString)")
        let tmpFd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard tmpFd >= 0 else { return nil }

        let bytes = Array(generated.utf8)
        let written = bytes.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return write(tmpFd, base, bytes.count)
        }
        let chmodOk = fchmod(tmpFd, 0o600) == 0
        close(tmpFd)

        guard written == bytes.count, chmodOk else {
            unlink(tmp.path)
            return nil
        }

        beforePublish?()

        if renamex_np(tmp.path, file.path, UInt32(RENAME_EXCL)) == 0 {
            return generated
        }
        let publishErr = errno
        unlink(tmp.path)
        if publishErr == EEXIST {
            if case .ok(let winner) = readValidatedPersistedMachineId(at: file, expectedUid: expectedUid) {
                return winner
            }
        }
        return nil
    }

    private enum PersistedReadResult {
        case ok(String)
        case notFound
        case invalid
    }

    private static func readValidatedPersistedMachineId(
        at file: URL,
        expectedUid: uid_t
    ) -> PersistedReadResult {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            return errno == ENOENT ? .notFound : .invalid
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == expectedUid,
              (st.st_mode & 0o077) == 0 else {
            return .invalid
        }
        var buf = [UInt8](repeating: 0, count: 256)
        let n = read(fd, &buf, buf.count)
        guard n > 0, let raw = String(bytes: buf[0..<n], encoding: .utf8) else {
            return .invalid
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? .invalid : .ok(trimmed)
    }

    private static func ensurePrivateDirectory(_ dir: URL, expectedUid: uid_t) -> Bool {
        var st = stat()
        if lstat(dir.path, &st) == 0 {
            return (st.st_mode & S_IFMT) == S_IFDIR
                && st.st_uid == expectedUid
                && (st.st_mode & 0o077) == 0
        }
        guard errno == ENOENT else { return false }
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return false
        }
        chmod(dir.path, 0o700)
        guard lstat(dir.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
            && st.st_uid == expectedUid
            && (st.st_mode & 0o077) == 0
    }
}
