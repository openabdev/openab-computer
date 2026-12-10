import Foundation

/// Which runtimes an owner grant may dial. An owner grant hands the runtime a
/// shell-equivalent tool set, so its URL must be `wss://` and point at this machine or at the tailnet's
/// CGNAT range. Observe grants are not checked. The shared vectors are `conformance/owner_runtime_vectors.json`.
public enum OwnerRuntimePolicy {
    public static let refusalMessage =
        "owner grants need a wss:// runtime on localhost, 127.0.0.0/8, ::1 or 100.64.0.0/10"

    public static func allowed(_ runtime: URL) -> Bool {
        allowedString(runtime.absoluteString)
    }

    /// The rule on the raw string. It mirrors `owner_runtime_allowed` in `poc/reverse-attach-linux`, so both
    /// parsers split the URL the same way: query and fragment are refused anywhere, the authority is `host[:port]`
    /// or `[host][:port]`, and the port is 1-5 ASCII digits that fit a UInt16 (or empty).
    static func allowedString(_ runtime: String) -> Bool {
        if runtime.contains(where: { $0 == "?" || $0 == "#" }) { return false }
        guard let sep = runtime.range(of: "://") else { return false }
        guard runtime[..<sep.lowerBound].lowercased() == "wss" else { return false }
        let authority = runtime[sep.upperBound...].prefix { $0 != "/" }
        if authority.contains("@") { return false }
        guard let parts = splitAuthority(authority) else { return false }
        if !parts.port.isEmpty {
            guard parts.port.count <= 5, parts.port.allSatisfy({ $0.isASCII && $0.isNumber }),
                  UInt16(parts.port) != nil else { return false }
        }
        if parts.bracketed { return parts.host == "::1" }
        let host = parts.host.lowercased()
        if host == "localhost" { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        var values: [Int] = []
        for o in octets {
            guard !o.isEmpty, o.count <= 3, o.allSatisfy({ $0.isASCII && $0.isNumber }),
                  !(o.count > 1 && o.first == "0"), let v = Int(o), v <= 255 else { return false }
            values.append(v)
        }
        if values[0] == 127 { return true }
        return values[0] == 100 && (64...127).contains(values[1])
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
