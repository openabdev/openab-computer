import Foundation

/// The `--state-dir` option (openabdev/openab-computer, direct-bind). Without it every path is the one the installed
/// agent has always used. With it, the audit file, the direct-bind directory, and the reverse-attach grants file move
/// under the given directory. The Playwright install and the Tailscale CLI staging do not move.
public enum StatePaths {
    /// The value of `--state-dir`: an absolute path without trailing slashes. Nil for a relative path, an empty path,
    /// the root, or a path with a `.` or `..` component.
    public static func parseStateDirectory(_ raw: String) -> String? {
        guard raw.hasPrefix("/") else { return nil }
        guard !raw.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        var path = raw
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return path.count > 1 ? path : nil
    }

    /// The audit file: `<state>/audit.jsonl`, or the default `~/Library/Application Support/oab-computer/audit.jsonl`.
    public static func auditURL(stateDirectory: String?) -> URL {
        guard let stateDirectory else { return FileAuditLog.defaultURL }
        return URL(fileURLWithPath: stateDirectory).appendingPathComponent("audit.jsonl")
    }

    /// The direct-bind directory: `<state>/direct-bind`, or the default `~/.config/oab-computer/direct-bind`.
    public static func directBindDirectory(stateDirectory: String?, home: String = NSHomeDirectory()) -> URL {
        guard let stateDirectory else { return DirectBindCertificate.directory(home: home) }
        return URL(fileURLWithPath: stateDirectory).appendingPathComponent("direct-bind")
    }

    /// The reverse-attach grants file: `<state>/grants.json`, or the default (`FirstRunSetup.grantsURL` for a
    /// no-flag launch, otherwise `FileGrantStore.defaultURL`).
    public static func grantsURL(stateDirectory: String?, home: String? = nil) -> URL {
        if let stateDirectory {
            return URL(fileURLWithPath: stateDirectory).appendingPathComponent("grants.json")
        }
        return home.map { FirstRunSetup.grantsURL(home: $0) } ?? FileGrantStore.defaultURL
    }

    /// The connect-room config (`#330`): `<state>/connect-room.json`, or the default under Application Support.
    public static func connectRoomConfigURL(stateDirectory: String?,
                                            home: String = FirstRunSetup.homeDirectory()) -> URL {
        base(stateDirectory: stateDirectory, home: home).appendingPathComponent("connect-room.json")
    }

    /// Where connect-room remembers live connections so a restart can still tear them down.
    public static func connectRoomStateURL(stateDirectory: String?,
                                           home: String = FirstRunSetup.homeDirectory()) -> URL {
        base(stateDirectory: stateDirectory, home: home).appendingPathComponent("connect-room-state.json")
    }

    private static func base(stateDirectory: String?, home: String) -> URL {
        if let stateDirectory { return URL(fileURLWithPath: stateDirectory) }
        return URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/oab-computer")
    }

    /// The installer migration notes file (`#285`): `<state>/migration-notes.json`, or the default
    /// `~/Library/Application Support/oab-computer/migration-notes.json` (respecting `HOME` for isolated tests).
    public static func migrationNotesURL(stateDirectory: String?,
                                         home: String = FirstRunSetup.homeDirectory()) -> URL {
        if let stateDirectory {
            return URL(fileURLWithPath: stateDirectory).appendingPathComponent("migration-notes.json")
        }
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/oab-computer/migration-notes.json")
    }
}
