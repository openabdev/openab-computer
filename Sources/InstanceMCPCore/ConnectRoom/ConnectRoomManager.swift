import Foundation

public struct ConnectRoomStatus: Equatable, Sendable, Codable {
    public var session: String
    public var room: String
    public var client: String
    public var kind: String
    public var entryName: String
    public var from: [String]?
    /// Proves the credential and the room are reachable from this host. It does not prove the agent has loaded the tools.
    public var verified: Bool
    public var verifiedAt: String
    public var note: String?

    public init(session: String, room: String, client: String, kind: String, entryName: String,
                from: [String]? = nil, verified: Bool, verifiedAt: String, note: String? = nil) {
        self.session = session
        self.room = room
        self.client = client
        self.kind = kind
        self.entryName = entryName
        self.from = from
        self.verified = verified
        self.verifiedAt = verifiedAt
        self.note = note
    }
}

public enum ConnectRoomError: Error, Equatable, CustomStringConvertible {
    case badRequest(String)
    case unsupportedKind(String)
    case roomNotConfigured(String)
    case egressUnreachable(String)
    case tokenFile(String)
    case credentialRefused
    case verificationFailed(String)
    case agentConfig(String)
    case notConnected(String)

    public var code: String {
        switch self {
        case .badRequest: return "BAD_REQUEST"
        case .unsupportedKind: return "UNSUPPORTED_KIND"
        case .roomNotConfigured: return "ROOM_NOT_CONFIGURED"
        case .egressUnreachable: return "EGRESS_UNREACHABLE"
        case .tokenFile: return "TOKEN_FILE"
        case .credentialRefused: return "CREDENTIAL_REFUSED"
        case .verificationFailed: return "VERIFICATION_FAILED"
        case .agentConfig: return "AGENT_CONFIG_WRITE_FAILED"
        case .notConnected: return "NOT_CONNECTED"
        }
    }

    public var httpStatus: Int {
        switch self {
        case .badRequest, .unsupportedKind: return 400
        case .roomNotConfigured: return 403
        case .notConnected: return 404
        case .egressUnreachable, .credentialRefused, .verificationFailed: return 502
        case .tokenFile, .agentConfig: return 500
        }
    }

    public var description: String {
        switch self {
        case .badRequest(let m), .egressUnreachable(let m), .tokenFile(let m), .verificationFailed(let m),
             .agentConfig(let m), .notConnected(let m): return m
        case .unsupportedKind(let m): return m
        case .roomNotConfigured(let r): return "room '\(r)' has no pre-provisioned client in this daemon's connect-room config"
        case .credentialRefused: return "the switchboard refused the session client's credential"
        }
    }
}

/// The `connect-room` action (#330 MVP): egress check, pre-provisioned credential, agent MCP entry, daemon-side
/// verification, and teardown. Only the session client's own token is ever written; the room secret is not touched.
public actor ConnectRoomManager {
    public typealias HTTP = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private struct Stored: Codable {
        var status: ConnectRoomStatus
        var configPath: String
    }

    private let config: ConnectRoomConfig
    private let home: String
    private let stateURL: URL
    private let http: HTTP
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private var connections: [String: Stored] = [:]
    private var inProgress: Set<String> = []

    public static let defaultHTTP: HTTP = { request in
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    public init(config: ConnectRoomConfig, home: String = NSHomeDirectory(), stateURL: URL,
                http: @escaping HTTP = ConnectRoomManager.defaultHTTP,
                now: @escaping @Sendable () -> Date = { Date() },
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.config = config; self.home = home; self.stateURL = stateURL
        self.http = http; self.now = now; self.log = log
        if let data = try? Data(contentsOf: stateURL),
           let stored = try? JSONDecoder().decode([String: Stored].self, from: data) {
            self.connections = stored
        }
    }

    static func validSession(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && s.unicodeScalars.allSatisfy {
            ($0 >= "a" && $0 <= "z") || ($0 >= "0" && $0 <= "9") || $0 == "-" || $0 == "_"
        }
    }

    public func status() -> [ConnectRoomStatus] {
        connections.values.map(\.status).sorted { $0.session < $1.session }
    }

    /// Aligned with `openab-sb` `MAX_LABEL_CHARS` (64).
    static let maxFromEntryLength = 64
    static let maxFromCount = 32

    /// Trims, validates, and deduplicates an optional sender allowlist preserving order.
    /// Empty or nil normalizes to nil (unfiltered).
    static func normalizeFrom(_ raw: [String]?) throws -> [String]? {
        guard let raw else { return nil }
        guard raw.count <= maxFromCount else {
            throw ConnectRoomError.badRequest("from may contain at most \(maxFromCount) entries")
        }
        var seen = Set<String>()
        var out: [String] = []
        for entry in raw {
            guard !entry.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw ConnectRoomError.badRequest("from entries must not contain control characters")
            }
            guard !entry.contains(",") else {
                throw ConnectRoomError.badRequest("from entries must not contain commas")
            }
            // Use .whitespacesAndNewlines (Unicode White_Space, including U+2028/U+2029) to match
            // openab-sb's Rust `str::trim()` and prevent whitespace-only entries from emptying out on the switchboard.
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw ConnectRoomError.badRequest("from entries must be non-empty strings")
            }
            guard trimmed.count <= maxFromEntryLength else {
                throw ConnectRoomError.badRequest("from entries must be at most \(maxFromEntryLength) characters")
            }
            if seen.insert(trimmed).inserted { out.append(trimmed) }
        }
        return out.isEmpty ? nil : out
    }

    /// Appends `from=<comma-separated>` to the switchboard MCP URL when a non-empty allowlist is configured.
    /// Preserves any existing query items and leaves the URL unchanged when `from` is nil or empty.
    static func mcpURL(base: URL, from: [String]?) -> URL {
        guard let from, !from.isEmpty,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        // Encode `from` separately so `+` -> `%2B` only rewrites the added item, not pre-existing base query items.
        var fromComponents = URLComponents()
        fromComponents.queryItems = [URLQueryItem(name: "from", value: from.joined(separator: ","))]
        // URLQueryItem leaves `+` unencoded, while openab-sb form-decodes `+` as space; encode `+` as `%2B`.
        guard let encodedFrom = fromComponents.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") else {
            return base
        }
        if let existing = components.percentEncodedQuery, !existing.isEmpty {
            components.percentEncodedQuery = "\(existing)&\(encodedFrom)"
        } else {
            components.percentEncodedQuery = encodedFrom
        }
        return components.url ?? base
    }

    public func connect(session: String, room: String, kind rawKind: String,
                        from rawFrom: [String]? = nil) async throws -> ConnectRoomStatus {
        guard Self.validSession(session) else {
            throw ConnectRoomError.badRequest("session must be 1-64 characters of [a-z0-9_-]")
        }
        let from = try Self.normalizeFrom(rawFrom)
        guard let kind = AgentKind(rawValue: rawKind) else {
            throw ConnectRoomError.unsupportedKind("unknown agent kind '\(rawKind)'; supported: agy, opencode, kiro")
        }
        guard let writer = AgentConfigWriters.writer(for: kind, home: home) else {
            throw ConnectRoomError.unsupportedKind("agent kind '\(rawKind)' is not supported yet: its MCP config location is not verified")
        }
        guard let client = config.client(forRoom: room) else { throw ConnectRoomError.roomNotConfigured(room) }
        guard inProgress.insert(session).inserted else {
            throw ConnectRoomError.badRequest("a connect for session '\(session)' is already in progress")
        }
        defer { inProgress.remove(session) }

        if let existing = connections[session] {
            if existing.status.room == room, existing.status.kind == kind.rawValue,
               existing.status.from == from { return existing.status }
            try disconnectLocked(session: session)        // switch = disconnect + connect (MVP)
        }

        // 1. Egress: reach the switchboard before touching anything.
        try await checkEgress()
        // 2. Credential: the pre-provisioned client's own token (path only in config).
        let token: String
        do { token = try ConnectRoomConfig.readToken(atPath: client.tokenFile) } catch {
            throw ConnectRoomError.tokenFile("\(error)")
        }
        // 3. Agent MCP entry (with `?from=...` default when configured, per openab-sb#59).
        let entry = "oab-room-\(room)"
        let baseMCPURL = config.switchboardURL.appendingPathComponent("mcp")
        let installedMCPURL = Self.mcpURL(base: baseMCPURL, from: from)
        do { try writer.install(entryName: entry, url: installedMCPURL, token: token) } catch {
            try? writer.remove(entryName: entry)
            throw ConnectRoomError.agentConfig("\(error)")
        }
        // 4. Verification from this host with the new credential (unfiltered probe); roll back on failure.
        do { try await verify(room: room, token: token, mcpURL: baseMCPURL) } catch {
            do { try writer.remove(entryName: entry) } catch {
                log("connect-room: rollback of \(writer.path.lastPathComponent) failed for session \(session)")
            }
            throw error
        }

        let st = ConnectRoomStatus(session: session, room: room, client: client.client, kind: kind.rawValue,
                                   entryName: entry, from: from, verified: true,
                                   verifiedAt: ISO8601DateFormatter().string(from: now()),
                                   note: AgentConfigWriters.note(for: kind))
        connections[session] = Stored(status: st, configPath: writer.path.path)
        try persist()
        let filterSuffix = from.map { " [from: \($0.joined(separator: ","))]" } ?? ""
        log("connect-room: session \(session) connected to room \(room) as client \(client.client) (\(kind.rawValue))\(filterSuffix)")
        return st
    }

    public func disconnect(session: String) throws {
        try disconnectLocked(session: session)
    }

    private func disconnectLocked(session: String) throws {
        guard let stored = connections[session] else {
            throw ConnectRoomError.notConnected("session '\(session)' is not connected to a room")
        }
        let kind = AgentKind(rawValue: stored.status.kind)
        if let kind, let writer = AgentConfigWriters.writer(for: kind, home: home) {
            do { try writer.remove(entryName: stored.status.entryName) } catch {
                throw ConnectRoomError.agentConfig("could not remove the agent MCP entry: \(error)")
            }
        }
        connections[session] = nil
        try persist()
        log("connect-room: session \(session) disconnected from room \(stored.status.room); the pre-provisioned client '\(stored.status.client)' remains for operator cleanup")
    }

    private func persist() throws {
        let data = try JSONEncoder().encode(connections)
        do { try AtomicFile.write(data, to: stateURL) } catch {
            throw ConnectRoomError.agentConfig("could not save connect-room state: \(error)")
        }
    }

    private func checkEgress() async throws {
        var req = URLRequest(url: config.switchboardURL.appendingPathComponent("healthz"))
        req.timeoutInterval = 5
        do {
            let (_, resp) = try await http(req)
            guard (200..<300).contains(resp.statusCode) else {
                throw ConnectRoomError.egressUnreachable("the switchboard answered HTTP \(resp.statusCode) on /healthz")
            }
        } catch let e as ConnectRoomError { throw e } catch {
            throw ConnectRoomError.egressUnreachable("cannot reach the switchboard at \(config.switchboardURL.host ?? "?"): \(error.localizedDescription)")
        }
    }

    /// `initialize`, then an unfiltered `room_fetch` with `limit: 1` (reachability/membership probe only).
    /// Note: `room_fetch` moves that client's own read cursor by up to one message.
    private func verify(room: String, token: String, mcpURL: URL) async throws {
        func rpc(_ body: [String: Any], session: String?) async throws -> (JSONValue, String?) {
            var req = URLRequest(url: mcpURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 15
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let session { req.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await http(req)
            if resp.statusCode == 401 || resp.statusCode == 403 { throw ConnectRoomError.credentialRefused }
            guard (200..<300).contains(resp.statusCode) else {
                throw ConnectRoomError.verificationFailed("the switchboard answered HTTP \(resp.statusCode)")
            }
            let json = (try? JSONCoding.decoder.decode(JSONValue.self, from: data)) ?? .null
            return (json, resp.value(forHTTPHeaderField: "Mcp-Session-Id"))
        }
        do {
            let (_, sid) = try await rpc(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                          "params": ["protocolVersion": "2024-11-05", "capabilities": [String: Any](),
                                                     "clientInfo": ["name": "oab-computer-connect-room", "version": "1"]]],
                                         session: nil)
            let (result, _) = try await rpc(["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                                             "params": ["name": "room_fetch", "arguments": ["room": room, "limit": 1]]],
                                            session: sid)
            if result["error"] != nil || result["result"]?["isError"]?.boolValue == true {
                let why = result["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue
                    ?? result["error"]?["message"]?.stringValue ?? "room_fetch failed"
                throw ConnectRoomError.verificationFailed("room_fetch on '\(room)' failed: \(why)")
            }
        } catch let e as ConnectRoomError { throw e } catch {
            throw ConnectRoomError.verificationFailed("verification request failed: \(error.localizedDescription)")
        }
    }
}
