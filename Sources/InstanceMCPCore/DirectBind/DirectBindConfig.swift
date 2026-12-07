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
        // Every component must parse. `compactMap` would drop a bad one and keep the other three.
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, let a = UInt8(parts[0]), let b = UInt8(parts[1]), UInt8(parts[2]) != nil, UInt8(parts[3]) != nil else {
            return false
        }
        return a == 100 && (b & 0xC0) == 64
    }

    /// The tailnet address from `tailscale ip -4` output: its first line, when that is a tailnet IPv4 address.
    public static func tailnetIPv4(fromCLIOutput output: Data) -> String? {
        guard let text = String(data: output, encoding: .utf8),
              let first = text.split(whereSeparator: \.isNewline).first else { return nil }
        let candidate = first.trimmingCharacters(in: .whitespaces)
        return isTailnetIPv4(candidate) ? candidate : nil
    }
}
