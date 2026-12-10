import Foundation

/// One installer migration note written during an upgrade (`#285`, `#283`) and surfaced in the GUI app.
public struct MigrationNote: Codable, Equatable, Sendable {
    public enum Severity: String, Codable, Equatable, Sendable {
        case info
        case warning
    }

    public let id: String
    public let severity: Severity
    public let title: String
    public let detail: String

    public init(id: String, severity: Severity, title: String, detail: String) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
    }
}

/// Persisted bundle of migration notes produced by `install-prebuilt.sh` for the GUI app to show once on launch.
public struct MigrationNotesBundle: Codable, Equatable, Sendable {
    public let version: String
    public let previousVersion: String?
    public let generatedAt: String
    public var pending: Bool
    public let notes: [MigrationNote]

    public init(version: String, previousVersion: String?, generatedAt: String, pending: Bool, notes: [MigrationNote]) {
        self.version = version
        self.previousVersion = previousVersion
        self.generatedAt = generatedAt
        self.pending = pending
        self.notes = notes
    }
}

/// Pure presentation helpers for upgrade migration notes (testable without AppKit).
public enum MigrationNotesPresentation {
    public static let windowTitle = "OpenAB Computer — Upgrade Notes"
    public static let headerTitle = "Upgrade Migration Notes"
    public static let menuTitle = "Upgrade Migration Notes…"
    public static let pendingMenuTitle = "Upgrade Migration Notes… (new)"

    public static func headerSubtitle(for bundle: MigrationNotesBundle) -> String {
        if let prev = bundle.previousVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !prev.isEmpty {
            return "Upgraded from \(prev) to \(bundle.version)"
        }
        return "Installed \(bundle.version)"
    }

    /// Returns the menu bar item title when notes exist, or `nil` when there is nothing to show.
    public static func menuItemTitle(bundle: MigrationNotesBundle?) -> String? {
        guard let bundle, !bundle.notes.isEmpty else { return nil }
        return bundle.pending ? pendingMenuTitle : menuTitle
    }

    /// Plain-text rendering for clipboard copy.
    public static func formattedText(for bundle: MigrationNotesBundle) -> String {
        var lines = [
            "OpenAB Computer — \(headerSubtitle(for: bundle))",
            "Generated: \(bundle.generatedAt)",
            "",
        ]
        for note in bundle.notes {
            let tag = note.severity == .warning ? "[WARNING]" : "[INFO]"
            lines.append("\(tag) \(note.title)")
            lines.append(note.detail)
            lines.append("")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }
}

/// Reads and acknowledges `migration-notes.json` under `~/Library/Application Support/oab-computer/`.
public final class MigrationNotesStore: @unchecked Sendable {
    public let url: URL
    private let log: @Sendable (String) -> Void
    private let lock = NSLock()

    public init(url: URL = StatePaths.migrationNotesURL(stateDirectory: nil),
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.url = url
        self.log = log
    }

    /// Loads the stored bundle when it exists, decodes cleanly, and contains at least one note.
    public func load() -> MigrationNotesBundle? {
        lock.lock(); defer { lock.unlock() }
        return readLocked()
    }

    /// Loads the bundle only if it has unacknowledged (`pending == true`) notes.
    public func pendingBundle() -> MigrationNotesBundle? {
        guard let bundle = load(), bundle.pending, !bundle.notes.isEmpty else { return nil }
        return bundle
    }

    public func hasPendingNotes() -> Bool {
        pendingBundle() != nil
    }

    public func hasNotes() -> Bool {
        load() != nil
    }

    /// Marks any pending notes bundle as acknowledged (`pending = false`) so future GUI launches do not auto-open it.
    public func markDismissed() {
        lock.lock(); defer { lock.unlock() }
        guard var bundle = readLocked(), bundle.pending else { return }
        bundle.pending = false
        do {
            try writeLocked(bundle)
        } catch {
            log("migration notes: could not mark dismissed at \(url.path): \(error)")
        }
    }

    public func save(_ bundle: MigrationNotesBundle) throws {
        lock.lock(); defer { lock.unlock() }
        try writeLocked(bundle)
    }

    private func readLocked() -> MigrationNotesBundle? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let bundle = try JSONCoding.decoder.decode(MigrationNotesBundle.self, from: data)
            return bundle.notes.isEmpty ? nil : bundle
        } catch {
            log("migration notes: could not read \(url.path): \(error)")
            return nil
        }
    }

    private func writeLocked(_ bundle: MigrationNotesBundle) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONCoding.encoder.encode(bundle) + Data([0x0A])
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            _ = try fm.replaceItemAt(url, withItemAt: tmp)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }
}
