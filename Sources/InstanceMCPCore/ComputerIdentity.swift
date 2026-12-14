import CryptoKit
import Foundation
import IOKit

/// Stable, collision-free computer identity (`computer_id`) for multi-computer
/// reverse-attach (`openab-computer#384`, `openab-pty#123`).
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
///   and app reinstalls), falling back to a persisted UUID in Application Support,
///   then `ProcessInfo.processInfo.hostName`.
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
        let cleanMachine = machineId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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

    /// Sanitizes an arbitrary string into a valid `ComputerId` (`[a-zA-Z0-9_-]{1,64}`, no `__`).
    public static func sanitize(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(min(raw.count, maxLength))
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let allowed = (v >= 0x61 && v <= 0x7A)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x30 && v <= 0x39)
                || v == 0x5F
                || v == 0x2D
            if allowed {
                if v == 0x5F, out.unicodeScalars.last?.value == 0x5F {
                    continue
                }
                out.unicodeScalars.append(scalar)
            } else if out.unicodeScalars.last?.value != 0x2D {
                out.append("-")
            }
            if out.count >= maxLength { break }
        }
        while out.hasPrefix("-") { out.removeFirst() }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "default" : out
    }

    static func sanitizeHostLabel(_ raw: String) -> String {
        // Strip common Bonjour `.local` suffix before sanitizing.
        let stripped: String
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
    private static func readOrCreatePersistedMachineId() -> String? {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/oab-computer")
        let file = dir.appendingPathComponent("computer-id")
        if let existing = try? String(contentsOf: file, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty {
            return existing
        }
        let generated = UUID().uuidString.lowercased()
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try generated.write(to: file, atomically: true, encoding: .utf8)
            return generated
        } catch {
            return nil
        }
    }
}
