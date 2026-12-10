import Foundation

/// Host and Origin checks for every route on the HTTP/TLS listener, `/mcp` and `/attach` alike.
/// A browser that reaches the listener through DNS rebinding sends the attacker's name in Host, and any
/// browser request carries Origin. Both are refused before the endpoint sees the request. Applied at the
/// transport layer only (`LoopbackHTTPServer`), so direct `handle` callers (conformance vectors) are not affected.
public enum MCPRequestGuard {
    public static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost"]

    public static func rejection(for req: HTTPRequest, allowedHosts: Set<String>,
                                 tailnetPort: String = "8443", allowLoopback: Bool = true) -> HTTPResponse? {
        if req.header("origin") != nil {
            return .text(403, "origin not allowed\n")
        }
        guard let host = req.header("host"), !host.isEmpty else {
            return .text(403, "missing Host\n")
        }
        guard hostAllowed(host, allowedHosts: allowedHosts, tailnetPort: tailnetPort, allowLoopback: allowLoopback) else {
            return .text(403, "host not allowed\n")
        }
        return nil
    }

    /// Loopback names pass on any port when `allowLoopback` is true. A name in `allowedHosts`
    /// (this machine's tailnet name) passes only with no port or on `tailnetPort`.
    static func hostAllowed(_ header: String, allowedHosts: Set<String>,
                            tailnetPort: String = "8443", allowLoopback: Bool = true) -> Bool {
        let (name, port) = splitHost(header)
        if allowLoopback && loopbackHosts.contains(name) { return true }
        return allowedHosts.contains(name) && (port == nil || port == tailnetPort)
    }

    /// The bare name and the port of a Host value. The name is lowercased with one trailing dot removed. The port
    /// is nil when the value has none.
    static func splitHost(_ header: String) -> (name: String, port: String?) {
        var h = header.trimmingCharacters(in: .whitespaces).lowercased()
        var port: String? = nil
        if h.hasPrefix("[") {
            if let close = h.firstIndex(of: "]") {
                let after = h[h.index(after: close)...]
                if after.hasPrefix(":") { port = String(after.dropFirst()) }
                h = String(h[h.index(after: h.startIndex)..<close])
            }
        } else if let colon = h.firstIndex(of: ":") {
            port = String(h[h.index(after: colon)...])
            h = String(h[..<colon])
        }
        if h.hasSuffix(".") { h.removeLast() }
        return (h, port)
    }
}
