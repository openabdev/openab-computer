import Foundation
import Security

/// The direct listener on the tailnet address (openabdev/openab-computer#257 step 1). The first identity starts it.
/// Later identities restart it with the new certificate. If the tailnet address is not ready yet, it retries every
/// 30 seconds. The loopback listener that `tailscale serve` uses is never touched.
public final class DirectBindListener: @unchecked Sendable {
    public static let bindRetry: TimeInterval = 30

    private let cli: String
    private let runner: FirstRunSetup.TailscaleCommandRunner
    private let port: UInt16
    private let endpoint: MCPHTTPEndpoint
    private let log: @Sendable (String) -> Void
    private let whois: @Sendable (_ peerIP: String, _ peerPort: UInt16, _ request: HTTPRequest) async -> String?
    private var server: LoopbackHTTPServer?
    private var pending: SecIdentity?

    public init(cli: String, runner: @escaping FirstRunSetup.TailscaleCommandRunner, port: UInt16,
                endpoint: MCPHTTPEndpoint, log: @escaping @Sendable (String) -> Void,
                whois: @escaping @Sendable (String, UInt16, HTTPRequest) async -> String?) {
        self.cli = cli
        self.runner = runner
        self.port = port
        self.endpoint = endpoint
        self.log = log
        self.whois = whois
    }

    /// Serves `identity`: starts the listener, or restarts it when one is already running.
    public func install(identity: SecIdentity) {
        pending = identity
        do {
            if let server {
                try server.restart(identity: identity)
                log("direct-bind: listener restarted with the renewed certificate")
                return
            }
            let ip = try DirectBindCertificate.tailnetIPv4(cli: cli, runner: runner)
            let listener = try LoopbackHTTPServer(host: ip, port: port, endpoint: endpoint, log: log,
                                                  identity: identity, whois: whois)
            listener.start()
            server = listener
            pending = nil
            log("direct-bind: listening on the tailnet address, port \(port)")
        } catch {
            log("direct-bind: not listening yet: \(error)")
            DispatchQueue.global().asyncAfter(deadline: .now() + DirectBindListener.bindRetry) { [weak self] in
                guard let self, self.server == nil, let identity = self.pending else { return }
                self.install(identity: identity)
            }
        }
    }
}
