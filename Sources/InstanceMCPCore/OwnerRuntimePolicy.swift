import Foundation

/// Which runtimes an owner grant may dial. An owner grant hands the runtime a
/// shell-equivalent tool set, so its URL must be `wss://` and either point at this
/// machine / the tailnet's CGNAT range (`100.64.0.0/10`) or resolve to a verified
/// tailnet peer (e.g. a MagicDNS host in this tailnet). Observe grants are not checked.
/// The shared vectors are `conformance/owner_runtime_vectors.json`.
public enum OwnerRuntimePolicy {
    public static let refusalMessage =
        "owner grants need a wss:// runtime on localhost, 127.0.0.0/8, ::1, 100.64.0.0/10, or a verified tailnet peer"

    public static func allowed(_ runtime: URL, tailnetHostVerified: Bool = false) -> Bool {
        guard let parsed = parseWSSRuntime(runtime.absoluteString) else { return false }
        return parsed.isLiteralAllowed || tailnetHostVerified
    }

    /// URL-literal check only (used by the shared conformance table and Rust parity).
    static func allowedString(_ runtime: String) -> Bool {
        parseWSSRuntime(runtime)?.isLiteralAllowed == true
    }

    /// Parses `runtime` for the structural `wss://` rules (no query/fragment, no userinfo,
    /// valid optional port). Returns `(host, isLiteralAllowed)` where `isLiteralAllowed` is
    /// true for `localhost`, `127.0.0.0/8`, `[::1]`, or `100.64.0.0/10`.
    static func parseWSSRuntime(_ runtime: String) -> (host: String, isLiteralAllowed: Bool)? {
        if runtime.contains(where: { $0 == "?" || $0 == "#" }) { return nil }
        guard let sep = runtime.range(of: "://") else { return nil }
        guard runtime[..<sep.lowerBound].lowercased() == "wss" else { return nil }
        let authority = runtime[sep.upperBound...].prefix { $0 != "/" }
        if authority.contains("@") { return nil }
        guard let parts = splitAuthority(authority), !parts.host.isEmpty else { return nil }
        if !parts.port.isEmpty {
            guard parts.port.count <= 5, parts.port.allSatisfy({ $0.isASCII && $0.isNumber }),
                  UInt16(parts.port) != nil else { return nil }
        }
        if parts.bracketed {
            return (String(parts.host), parts.host == "::1")
        }
        let host = parts.host.lowercased()
        if host == "localhost" { return (host, true) }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return (host, false) }
        var values: [Int] = []
        for o in octets {
            guard !o.isEmpty, o.count <= 3, o.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(o.count > 1 && o.first == "0"), let v = Int(o), v <= 255 else {
                return (host, false)
            }
            values.append(v)
        }
        let literal = values[0] == 127 || (values[0] == 100 && (64...127).contains(values[1]))
        return (host, literal)
    }

    /// Split `host[:port]` or `[host][:port]`. `bracketed` is true for the bracketed form.
    private static func splitAuthority(_ authority: Substring) -> (host: Substring, port: Substring, bracketed: Bool)? {
        if authority.hasPrefix("[") {
            let rest = authority.dropFirst()
            guard let close = rest.firstIndex(of: "]") else { return nil }
            let host = rest[..<close]
            let after = rest[rest.index(after: close)...]
            if after.isEmpty { return (host, "", true) }
            guard after.hasPrefix(":") else { return nil }
            return (host, after.dropFirst(), true)
        }
        if let colon = authority.firstIndex(of: ":") {
            return (authority[..<colon], authority[authority.index(after: colon)...], false)
        }
        return (authority, "", false)
    }
}
