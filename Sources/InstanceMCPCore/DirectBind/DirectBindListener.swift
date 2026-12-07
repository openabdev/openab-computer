import Foundation
import Network
import Security

/// The direct listener on the tailnet address (openabdev/openab-computer#257 step 1).
///
/// The listener is stop, bind, retry. A renewed identity or a changed tailnet address stops the serving listener
/// first, then binds the new one. Two listeners cannot bind the same address and port here (measured on macOS), so
/// the old one has to be gone before the new one starts. The cost is a gap of a few milliseconds while the new bind
/// runs. If the bind fails, the port stays closed until the retry, which runs every `bindRetry` seconds. The
/// requirement this meets: the direct listener is opt-in, and a renewal must not leave the port bound to an old
/// identity. It does not promise zero-downtime rotation. The loopback listener that `tailscale serve` uses is never
/// touched.
///
/// All state changes run on one serial queue, so the listener state needs no lock.
public final class DirectBindListener: @unchecked Sendable {
    public static let bindRetry: TimeInterval = 30
    /// Direct connections that may be open at once. Past this, a connection is closed before TLS.
    public static let connectionLimit = 64

    private let address: @Sendable () throws -> String
    private let port: UInt16
    private let endpoint: MCPHTTPEndpoint
    private let log: @Sendable (String) -> Void
    private let whois: @Sendable (_ peerIP: String, _ peerPort: UInt16, _ request: HTTPRequest, _ served: String) async -> String?
    private let onAuditDrop: (@Sendable (Int) -> Void)?
    private let retryDelay: TimeInterval
    private let queue = DispatchQueue(label: "oab-computer.direct-bind")
    /// Bumped for each identity from `install`. A bind for an older identity is abandoned.
    private var version = 0
    /// The identity to serve. Set by `install`, cleared when a listener for it is serving.
    private var pending: (version: Int, identity: SecIdentity)?
    /// The listener that is serving now.
    private var serving: (version: Int, identity: SecIdentity, ip: String, server: LoopbackHTTPServer)?
    /// The listener that is binding now. At most one.
    private var starting: (version: Int, identity: SecIdentity, ip: String, server: LoopbackHTTPServer)?
    private var retryScheduled = false

    /// `address` returns the tailnet IPv4 address to bind. It is called on every bind and on every `tick`. When it
    /// throws, the listener keeps its current state and the retry runs later.
    public init(address: @escaping @Sendable () throws -> String, port: UInt16, endpoint: MCPHTTPEndpoint,
                log: @escaping @Sendable (String) -> Void,
                whois: @escaping @Sendable (String, UInt16, HTTPRequest, String) async -> String?,
                onAuditDrop: (@Sendable (Int) -> Void)? = nil,
                retryDelay: TimeInterval = DirectBindListener.bindRetry) {
        self.address = address
        self.port = port
        self.endpoint = endpoint
        self.log = log
        self.whois = whois
        self.onAuditDrop = onAuditDrop
        self.retryDelay = retryDelay
    }

    /// Serves `identity`: starts a listener for it, replacing the serving one.
    public func install(identity: SecIdentity) {
        queue.async {
            self.version += 1
            self.pending = (self.version, identity)
            self.attempt()
        }
    }

    /// Called after each renewal step. Re-reads the tailnet address: when it differs from the one served, the
    /// listener is rebound to the new address. When nothing is serving, it tries again now.
    public func tick() {
        queue.async {
            let ip: String
            do {
                ip = try self.address()
            } catch {
                self.log("direct-bind: not listening yet: \(error)")
                return
            }
            if let serving = self.serving, serving.ip != ip {
                self.log("direct-bind: tailnet address changed \(serving.ip) -> \(ip); rebinding")
            }
            self.attempt()
        }
    }

    /// Runs on `queue`. Starts a listener for the newest identity at the current address, unless that listener is
    /// already serving or a bind is in progress. Stops a serving listener only when it has to be replaced.
    private func attempt() {
        guard let target = pending, starting == nil else { return }
        let ip: String
        do {
            ip = try address()
        } catch {
            log("direct-bind: not listening yet: \(error)")
            scheduleRetry()
            return
        }
        if let serving, serving.version == target.version, serving.ip == ip { return }
        serving?.server.stop()
        serving = nil
        do {
            let server = try LoopbackHTTPServer(host: ip, port: port, endpoint: endpoint, log: log,
                                                identity: target.identity, whois: whois, onAuditDrop: onAuditDrop,
                                                connectionLimit: DirectBindListener.connectionLimit)
            starting = (target.version, target.identity, ip, server)
            server.start { [weak self] state in
                self?.queue.async { self?.stateChanged(server, state) }
            }
        } catch {
            log("direct-bind: bind failed: \(error)")
            scheduleRetry()
        }
    }

    /// Runs on `queue`.
    private func stateChanged(_ server: LoopbackHTTPServer, _ state: NWListener.State) {
        if let starting, starting.server === server {
            switch state {
            case .ready:
                self.starting = nil
                serving = (starting.version, starting.identity, starting.ip, server)
                log("direct-bind: listening on the tailnet address, port \(port)")
                if let pending, pending.version != starting.version {
                    // A newer identity arrived while this one was binding.
                    attempt()
                }
            case .failed(let error), .waiting(let error):
                // `.waiting` means the address is not usable yet, so treat it as a failed bind.
                self.starting = nil
                server.stop()
                log("direct-bind: bind failed: \(error)")
                scheduleRetry()
            default:
                break
            }
            return
        }
        if case .failed(let error) = state, serving?.server === server {
            serving = nil
            log("direct-bind: listener failed: \(error)")
            scheduleRetry()
        }
    }

    /// Runs on `queue`. One retry is pending at a time.
    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + retryDelay) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            self.attempt()
        }
    }
}
