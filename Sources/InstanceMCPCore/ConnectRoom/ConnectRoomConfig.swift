import Foundation

/// The pre-provisioned clients the daemon may hand to a session agent (#330, MVP).
///
/// ```json
/// { "switchboard": "https://sb.example.ts.net",
///   "clients": [ { "room": "agy-muse", "client": "agy-muse", "tokenFile": "/abs/path/agy-muse.token" } ] }
/// ```
/// The file holds paths only. A token file must be a regular file with no group or world permission bits;
/// the room secret is never read, written or logged anywhere in this feature.
public struct ConnectRoomConfig: Equatable, Sendable, Codable {
    public struct Client: Equatable, Sendable, Codable {
        public var room: String
        public var client: String
        public var tokenFile: String
        public init(room: String, client: String, tokenFile: String) {
            self.room = room; self.client = client; self.tokenFile = tokenFile
        }
    }

    public var switchboard: String
    public var clients: [Client]

    public init(switchboard: String, clients: [Client]) {
        self.switchboard = switchboard; self.clients = clients
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case unreadable(String)
        case invalid(String)
        case tokenFile(String)

        public var description: String {
            switch self {
            case .unreadable(let m), .invalid(let m), .tokenFile(let m): return m
            }
        }
    }

    public static func load(from url: URL) throws -> ConnectRoomConfig {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw Failure.unreadable("cannot read \(url.path)") }
        let cfg: ConnectRoomConfig
        do { cfg = try JSONDecoder().decode(ConnectRoomConfig.self, from: data) } catch {
            throw Failure.invalid("\(url.lastPathComponent) is not valid connect-room config JSON")
        }
        try cfg.validate()
        return cfg
    }

    public func validate() throws {
        guard let u = URL(string: switchboard), let scheme = u.scheme?.lowercased(),
              scheme == "https" || scheme == "http", u.host != nil else {
            throw Failure.invalid("switchboard must be an http(s) URL")
        }
        var seen = Set<String>()
        for c in clients {
            guard !c.room.isEmpty, !c.client.isEmpty, c.tokenFile.hasPrefix("/") else {
                throw Failure.invalid("each client needs room, client and an absolute tokenFile path")
            }
            guard seen.insert(c.room).inserted else { throw Failure.invalid("room '\(c.room)' is listed twice") }
        }
    }

    public var switchboardURL: URL { URL(string: switchboard)! }

    public func client(forRoom room: String) -> Client? { clients.first { $0.room == room } }

    /// Reads a token file. Refuses anything but a regular file readable by its owner alone.
    public static func readToken(atPath path: String) throws -> String {
        var st = stat()
        guard lstat(path, &st) == 0 else { throw Failure.tokenFile("token file is missing") }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw Failure.tokenFile("token file must be a regular file") }
        guard (st.st_mode & 0o077) == 0 else {
            throw Failure.tokenFile("token file is readable by group or others; run chmod 600 on it")
        }
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else {
            throw Failure.tokenFile("token file cannot be read")
        }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw Failure.tokenFile("token file is empty") }
        return token
    }
}
