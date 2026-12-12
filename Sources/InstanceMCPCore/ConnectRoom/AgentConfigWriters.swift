import Foundation

/// The agent kinds `connect-room` can write an MCP entry for (#330 MVP). `devin` is recognised but refused:
/// its config location is not verified, so it is never guessed.
public enum AgentKind: String, Sendable, CaseIterable {
    case agy, opencode, kiro, devin
}

public struct AgentConfigError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Writes and removes exactly one namespaced MCP entry in a session agent's own configuration.
public protocol AgentConfigWriter: Sendable {
    /// The file this writer edits (for reporting and tests; never contains a secret).
    var path: URL { get }
    func install(entryName: String, url: URL, token: String) throws
    func remove(entryName: String) throws
}

public enum AgentConfigWriters {
    /// nil for `devin` (and anything else not in the table).
    public static func writer(for kind: AgentKind, home: String) -> (any AgentConfigWriter)? {
        let h = URL(fileURLWithPath: home)
        switch kind {
        case .agy: return AgyConfigWriter(path: h.appendingPathComponent(".gemini/config/mcp_config.json"))
        case .kiro: return KiroConfigWriter(path: h.appendingPathComponent(".kiro/settings/mcp.json"))
        case .opencode: return OpenCodeConfigWriter(path: h.appendingPathComponent(".config/opencode/opencode.json"))
        case .devin: return nil
        }
    }

    /// What the next session of this kind needs to know, shown in connect and status.
    public static func note(for kind: AgentKind) -> String? {
        switch kind {
        case .agy: return "agy loads MCP servers when a session starts: the room tools appear in the next agy session."
        default: return nil
        }
    }
}

// MARK: - JSON writers (agy, kiro)

/// Plain-JSON `{"mcpServers": {...}}` files. The file is parsed, one key is changed, and the file is written back
/// atomically with mode 0600. An existing file that is not a JSON object is refused, never overwritten.
struct JSONMCPServersFile {
    let path: URL

    func load() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: path.path) else { return [:] }
        let data = (try? Data(contentsOf: path)) ?? Data()
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return [:] }   // empty or truncated file
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AgentConfigError("\(path.lastPathComponent) is not a JSON object; refusing to overwrite it")
        }
        return obj
    }

    func save(_ obj: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        do {
            try AtomicFile.backupOnce(path)
            try AtomicFile.write(data + Data("\n".utf8), to: path)
        } catch { throw AgentConfigError("\(error)") }
    }

    func set(entryName: String, value: [String: Any]) throws {
        var obj = try load()
        var servers = obj["mcpServers"] as? [String: Any] ?? [:]
        servers[entryName] = value
        obj["mcpServers"] = servers
        try save(obj)
    }

    func removeEntry(_ entryName: String) throws {
        guard FileManager.default.fileExists(atPath: path.path) else { return }
        var obj = try load()
        guard var servers = obj["mcpServers"] as? [String: Any], servers[entryName] != nil else { return }
        servers.removeValue(forKey: entryName)
        obj["mcpServers"] = servers
        try save(obj)
    }
}

/// Antigravity's HTTP MCP schema takes only a `url`, so a bearer token goes through the documented stdio bridge
/// (`mcp-remote --header`), see docs/agy.md. The host needs `npx`.
struct AgyConfigWriter: AgentConfigWriter {
    let path: URL
    func install(entryName: String, url: URL, token: String) throws {
        try JSONMCPServersFile(path: path).set(entryName: entryName, value: [
            "command": "npx",
            "args": ["-y", "mcp-remote", url.absoluteString, "--header", "Authorization: Bearer \(token)"],
        ])
    }
    func remove(entryName: String) throws { try JSONMCPServersFile(path: path).removeEntry(entryName) }
}

struct KiroConfigWriter: AgentConfigWriter {
    let path: URL
    func install(entryName: String, url: URL, token: String) throws {
        try JSONMCPServersFile(path: path).set(entryName: entryName, value: [
            "url": url.absoluteString,
            "headers": ["Authorization": "Bearer \(token)"],
        ])
    }
    func remove(entryName: String) throws { try JSONMCPServersFile(path: path).removeEntry(entryName) }
}

// MARK: - opencode (JSONC, comments preserved)

/// `opencode.json` may carry `//` and `/* */` comments, so it is edited as text: only the bytes of the one
/// `mcp.<entry>` member are inserted or removed, and everything else (comments, ordering, formatting) is untouched.
struct OpenCodeConfigWriter: AgentConfigWriter {
    let path: URL

    func install(entryName: String, url: URL, token: String) throws {
        let value: [String: Any] = ["type": "remote", "url": url.absoluteString,
                                    "headers": ["Authorization": "Bearer \(token)"]]
        var text = ""
        if FileManager.default.fileExists(atPath: path.path) {
            guard let t = try? String(contentsOf: path, encoding: .utf8) else {
                throw AgentConfigError("\(path.lastPathComponent) is not readable as UTF-8; refusing to overwrite it")
            }
            text = t
        }
        let edited = try JSONCEditor.setMember(in: text, parent: "mcp", name: entryName, value: value)
        do {
            try AtomicFile.backupOnce(path)
            try AtomicFile.write(Data(edited.utf8), to: path)
        } catch { throw AgentConfigError("\(error)") }
    }

    func remove(entryName: String) throws {
        guard FileManager.default.fileExists(atPath: path.path) else { return }
        guard let text = try? String(contentsOf: path, encoding: .utf8) else {
            throw AgentConfigError("\(path.lastPathComponent) is not readable as UTF-8")
        }
        guard let edited = try JSONCEditor.removeMember(in: text, parent: "mcp", name: entryName), edited != text else { return }
        do { try AtomicFile.write(Data(edited.utf8), to: path) } catch { throw AgentConfigError("\(error)") }
    }
}

/// A small scanner for JSON with comments: enough to find the byte ranges of members of the top-level object and of
/// one nested object, and to edit just those ranges.
enum JSONCEditor {
    struct Member {
        let name: String
        let start: Int        // first byte of the key's opening quote
        let valueStart: Int
        let valueEnd: Int     // one past the last byte of the value
    }

    struct ObjectRange {
        let open: Int         // index of "{"
        let close: Int        // index of "}"
        let members: [Member]
    }

    static func setMember(in text: String, parent: String, name: String, value: [String: Any]) throws -> String {
        let b = Array(text.utf8)
        if b.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) {
            let obj = try render([parent: [name: value]], indent: "")
            return obj + "\n"
        }
        guard let top = try parseObject(b, from: try skipTrivia(b, 0)) else {
            throw AgentConfigError("the config file is not a JSON object; refusing to edit it")
        }
        if let pm = top.members.first(where: { $0.name == parent }) {
            guard b[pm.valueStart] == UInt8(ascii: "{"), let inner = try parseObject(b, from: pm.valueStart) else {
                throw AgentConfigError("\"\(parent)\" exists but is not an object; refusing to edit it")
            }
            let entryIndent = memberIndent(b, in: inner, fallbackParentOpen: inner.open)
            let rendered = try renderMember(name: name, value: value, indent: entryIndent)
            if let existing = inner.members.first(where: { $0.name == name }) {
                return replace(b, existing.valueStart, existing.valueEnd, with: try render(value, indent: entryIndent))
            }
            return insertMember(b, into: inner, rendered: rendered, indent: entryIndent)
        }
        let indent = memberIndent(b, in: top, fallbackParentOpen: top.open)
        let rendered = try renderMember(name: parent, value: [name: value], indent: indent)
        return insertMember(b, into: top, rendered: rendered, indent: indent)
    }

    /// nil when there is no such member. Removing a member that was added by `setMember` restores the original bytes.
    static func removeMember(in text: String, parent: String, name: String) throws -> String? {
        let b = Array(text.utf8)
        guard let top = try parseObject(b, from: try skipTrivia(b, 0)),
              let pm = top.members.first(where: { $0.name == parent }),
              b[pm.valueStart] == UInt8(ascii: "{"),
              let inner = try parseObject(b, from: pm.valueStart),
              let idx = inner.members.firstIndex(where: { $0.name == name }) else { return nil }
        let m = inner.members[idx]
        var from = m.start
        var to = m.valueEnd
        if idx > 0 {
            // Take the separator and whitespace before this member (from the previous value's end).
            from = inner.members[idx - 1].valueEnd
        } else if idx + 1 < inner.members.count {
            to = inner.members[idx + 1].start
        } else {
            // Only member: collapse to an empty object body.
            from = inner.open + 1
            to = inner.close
        }
        return String(decoding: Array(b[..<from]) + Array(b[to...]), as: UTF8.self)
    }

    // MARK: rendering

    private static func render(_ value: Any, indent: String) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        // JSONSerialization indents by 2 spaces; shift every line after the first by `indent`.
        for i in 1..<max(lines.count, 1) { lines[i] = indent + lines[i] }
        return lines.joined(separator: "\n")
    }

    private static func renderMember(name: String, value: Any, indent: String) throws -> String {
        let key = String(decoding: try JSONSerialization.data(withJSONObject: name, options: [.fragmentsAllowed]), as: UTF8.self)
        return key + ": " + (try render(value, indent: indent))
    }

    private static func memberIndent(_ b: [UInt8], in obj: ObjectRange, fallbackParentOpen: Int) -> String {
        if let first = obj.members.first { return lineIndent(b, at: first.start) }
        return lineIndent(b, at: obj.open) + "  "
    }

    private static func lineIndent(_ b: [UInt8], at index: Int) -> String {
        var i = index
        while i > 0 && b[i - 1] != 0x0A { i -= 1 }
        var j = i
        while j < b.count && (b[j] == 0x20 || b[j] == 0x09) { j += 1 }
        return String(decoding: b[i..<j], as: UTF8.self)
    }

    private static func insertMember(_ b: [UInt8], into obj: ObjectRange, rendered: String, indent: String) -> String {
        if let last = obj.members.last {
            let ins = ",\n" + indent + rendered
            return replace(b, last.valueEnd, last.valueEnd, with: ins)
        }
        let closeIndent = lineIndent(b, at: obj.open)
        let ins = "\n" + indent + rendered + "\n" + closeIndent
        return replace(b, obj.open + 1, obj.close, with: ins)
    }

    private static func replace(_ b: [UInt8], _ from: Int, _ to: Int, with s: String) -> String {
        String(decoding: Array(b[..<from]) + Array(s.utf8) + Array(b[to...]), as: UTF8.self)
    }

    // MARK: scanning

    private static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09 }

    /// Index of the next byte that is not whitespace or a comment.
    static func skipTrivia(_ b: [UInt8], _ from: Int) throws -> Int {
        var i = from
        while i < b.count {
            if isSpace(b[i]) { i += 1; continue }
            if b[i] == UInt8(ascii: "/"), i + 1 < b.count {
                if b[i + 1] == UInt8(ascii: "/") {
                    i += 2
                    while i < b.count && b[i] != 0x0A { i += 1 }
                    continue
                }
                if b[i + 1] == UInt8(ascii: "*") {
                    i += 2
                    while i + 1 < b.count && !(b[i] == UInt8(ascii: "*") && b[i + 1] == UInt8(ascii: "/")) { i += 1 }
                    guard i + 1 < b.count else { throw AgentConfigError("unterminated comment in the config file") }
                    i += 2
                    continue
                }
            }
            break
        }
        return i
    }

    private static func skipString(_ b: [UInt8], _ from: Int) throws -> Int {
        var i = from + 1
        while i < b.count {
            if b[i] == UInt8(ascii: "\\") { i += 2; continue }
            if b[i] == UInt8(ascii: "\"") { return i + 1 }
            i += 1
        }
        throw AgentConfigError("unterminated string in the config file")
    }

    private static func skipValue(_ b: [UInt8], _ from: Int) throws -> Int {
        guard from < b.count else { throw AgentConfigError("unexpected end of the config file") }
        switch b[from] {
        case UInt8(ascii: "\""): return try skipString(b, from)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            let closer: UInt8 = b[from] == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
            var i = from + 1
            while true {
                i = try skipTrivia(b, i)
                guard i < b.count else { throw AgentConfigError("unbalanced brackets in the config file") }
                if b[i] == closer { return i + 1 }
                if b[i] == UInt8(ascii: ",") || b[i] == UInt8(ascii: ":") { i += 1; continue }
                i = try skipValue(b, i)
            }
        default:
            var i = from
            while i < b.count, !isSpace(b[i]), b[i] != UInt8(ascii: ","), b[i] != UInt8(ascii: "}"),
                  b[i] != UInt8(ascii: "]"), b[i] != UInt8(ascii: ":"), b[i] != UInt8(ascii: "/") { i += 1 }
            return i
        }
    }

    /// Members of the object whose "{" is at `from`. nil if `from` is not a "{".
    static func parseObject(_ b: [UInt8], from: Int) throws -> ObjectRange? {
        guard from < b.count, b[from] == UInt8(ascii: "{") else { return nil }
        var members: [Member] = []
        var i = from + 1
        while true {
            i = try skipTrivia(b, i)
            guard i < b.count else { throw AgentConfigError("unbalanced braces in the config file") }
            if b[i] == UInt8(ascii: "}") { return ObjectRange(open: from, close: i, members: members) }
            if b[i] == UInt8(ascii: ",") { i += 1; continue }
            guard b[i] == UInt8(ascii: "\"") else { throw AgentConfigError("unexpected content in the config file") }
            let keyStart = i
            let keyEnd = try skipString(b, i)
            let name = String(decoding: b[(keyStart + 1)..<(keyEnd - 1)], as: UTF8.self)
            i = try skipTrivia(b, keyEnd)
            guard i < b.count, b[i] == UInt8(ascii: ":") else { throw AgentConfigError("expected ':' in the config file") }
            i = try skipTrivia(b, i + 1)
            let valueStart = i
            let valueEnd = try skipValue(b, valueStart)
            members.append(Member(name: name, start: keyStart, valueStart: valueStart, valueEnd: valueEnd))
            i = valueEnd
        }
    }
}
