import Foundation

extension MCPHTTPEndpoint {
    /// `POST /connect-room` connect or switch · `GET /connect-room` status · `DELETE /connect-room/{session}` disconnect.
    /// Same `AuthPolicy` as `/attach`: the human's credential, never the agent's. Bodies and errors carry no secret.
    func connectRoomRoute(_ req: HTTPRequest, manager: ConnectRoomManager, principal: String) async -> HTTPResponse {
        let sub = req.path.dropFirst("/connect-room".count)
        switch (req.method, sub.isEmpty) {
        case ("GET", true):
            let list = await manager.status()
            return .json(200, ["connections": list])
        case ("POST", true):
            guard req.header("content-type")?.lowercased().hasPrefix("application/json") == true,
                  let body = try? JSONCoding.decoder.decode(JSONValue.self, from: req.body),
                  let session = body["session"]?.stringValue, let room = body["room"]?.stringValue,
                  let kind = body["kind"]?.stringValue else {
                return Self.connectRoomError(.badRequest("body must be JSON with string fields session, room and kind"))
            }
            let from: [String]?
            if let rawFrom = body["from"], !rawFrom.isNull {
                guard let items = rawFrom.arrayValue else {
                    return Self.connectRoomError(.badRequest("from must be an array of non-empty sender strings"))
                }
                var parsed: [String] = []
                for item in items {
                    guard let s = item.stringValue else {
                        return Self.connectRoomError(.badRequest("from must be an array of non-empty sender strings"))
                    }
                    parsed.append(s)
                }
                from = parsed
            } else {
                from = nil
            }
            do {
                let st = try await manager.connect(session: session, room: room, kind: kind, from: from)
                return .json(200, st)
            } catch let e as ConnectRoomError {
                return Self.connectRoomError(e)
            } catch {
                return Self.connectRoomError(.agentConfig("\(error)"))
            }
        case ("DELETE", false):
            guard sub.hasPrefix("/"), !sub.dropFirst().contains("/") else { return .text(404, "not found\n") }
            let session = String(sub.dropFirst())
            do {
                try await manager.disconnect(session: session)
                return .json(200, JSONValue.object([
                    "disconnected": true,
                    "note": "The agent-side MCP entry was removed. The pre-provisioned client remains for operator cleanup.",
                ]))
            } catch let e as ConnectRoomError {
                return Self.connectRoomError(e)
            } catch {
                return Self.connectRoomError(.agentConfig("\(error)"))
            }
        default:
            return .text(405, "method not allowed\n")
        }
    }

    private static func connectRoomError(_ e: ConnectRoomError) -> HTTPResponse {
        .json(e.httpStatus, JSONValue.object(["error": .string(e.description), "code": .string(e.code)]))
    }
}
