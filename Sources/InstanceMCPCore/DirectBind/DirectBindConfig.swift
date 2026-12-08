import Foundation

/// Direct-bind mode (openabdev/openab-computer#257, steps 1 and 2). Off unless `--direct-bind` is given.
/// With it on, the daemon also listens on the node's tailnet IPv4 address and terminates TLS itself. The loopback
/// listener that `tailscale serve` uses is unchanged.
public struct DirectBindConfig: Equatable, Sendable {
    public var enabled: Bool
    public var port: UInt16

    public init(enabled: Bool = false, port: UInt16 = 8443) {
        self.enabled = enabled
        self.port = port
    }

    /// Identity headers that `tailscale serve` sets on the loopback path. A caller on the direct listener is not
    /// behind `tailscale serve`, so these are its own claims. They are removed before the policy and the audit see
    /// the request.
    public static let identityHeaders: Set<String> = [
        "tailscale-user-login", "tailscale-user-name", "tailscale-app-capabilities", "x-forwarded-for",
    ]

    /// The request with the identity headers removed.
    public static func withoutIdentityHeaders(_ request: HTTPRequest) -> HTTPRequest {
        var stripped = request
        stripped.headers = request.headers.filter { !identityHeaders.contains($0.key) }
        return stripped
    }

    /// True for an IPv4 address in `100.64.0.0/10`, the range Tailscale gives nodes. Anything else (loopback, LAN,
    /// wildcard, text that is not an address) is refused, so the direct listener never binds outside the tailnet.
    public static func isTailnetIPv4(_ text: String) -> Bool {
        // Each component is canonical decimal: 1 to 3 ASCII digits, no sign, no leading zero, and a value up to 255.
        // `UInt8(_:)` alone accepts `+100` and `064`, which the Rust build (`Ipv4Addr`) refuses. Every component must
        // pass, so a bad one is never dropped.
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [UInt8] = []
        for part in parts {
            guard (1...3).contains(part.count), part.allSatisfy({ ("0"..."9").contains($0) }),
                  part.count == 1 || part.first != "0", let octet = UInt8(part) else {
                return false
            }
            octets.append(octet)
        }
        return octets[0] == 100 && (octets[1] & 0xC0) == 64
    }

    /// The tailnet address from `tailscale ip -4` output: its first line, when that is a tailnet IPv4 address.
    public static func tailnetIPv4(fromCLIOutput output: Data) -> String? {
        guard let text = String(data: output, encoding: .utf8),
              let first = text.split(whereSeparator: \.isNewline).first else { return nil }
        let candidate = first.trimmingCharacters(in: .whitespaces)
        return isTailnetIPv4(candidate) ? candidate : nil
    }
}
