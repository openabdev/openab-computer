import Foundation

/// The `--state-dir` option (openabdev/openab-computer, direct-bind). Without it every path is the one the installed
/// agent has always used. With it, the audit file and the direct-bind directory move under the given directory. The
/// grant record, the Playwright install and the Tailscale CLI staging do not move.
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
}
