import Foundation
import Network
import Security

/// The direct listener on the tailnet address (openabdev/openab-computer#257, #288).
///
/// Direct-bind is the daemon's sole network listener (no loopback listener exists).
/// The listener is stop, bind, retry: a renewed identity or a changed tailnet address
/// stops the serving listener first, then binds the new one. Two listeners cannot bind
/// the same address and port here (measured on macOS), so the old one has to be gone
/// before the new one starts. The cost is a gap of a few milliseconds while the new bind
/// runs. If the bind fails, the port stays closed until the retry, which runs every
/// `bindRetry` seconds. A renewal must not leave the port bound to an old identity.
///
/// All state changes run on one serial queue, so the listener state needs no lock.
public final class DirectBindListener: @unchecked Sendable {
    public static let bindRetry: TimeInterval = 30
    /// Direct connections that may be open at once. Past this, a connection is closed before TLS.
    public static let connectionLimit = 64
    /// Seconds a direct connection may wait without input (a handshake, or the gap between requests).
    public static let idleTimeout: TimeInterval = 30

    private let address: @Sendable () throws -> String
    private let port: UInt16
    private let endpoint: MCPHTTPEndpoint
    private let log: @Sendable (String) -> Void
    private let identify: @Sendable (_ peerIP: String) async -> WhoIsIdentity?
    private let whois: @Sendable (_ peerIP: String, _ peerPort: UInt16, _ request: HTTPRequest, _ auditLabel: String, _ identity: WhoIsIdentity?) async -> String?
    private let onAuditDrop: (@Sendable (Int) -> Void)?
    private let retryDelay: TimeInterval
    private var allowedHosts: Set<String>
    private let allowLoopbackHosts: Bool
    private let queue = DispatchQueue(label: "oab-computer.direct-bind")
    private let addressQueue = DispatchQueue(label: "oab-computer.direct-bind.address")
    private var addressReadInFlight = false
    /// Bumped for each identity from `install`. A bind for an older identity is abandoned.
    private var version = 0
    /// The identity to serve, set by `install` and kept until a newer one replaces it.
    private var pending: (version: Int, identity: DirectBindCertificate.DirectBindIdentity)?
    /// The listener that is serving now.
    private var serving: (version: Int, identity: DirectBindCertificate.DirectBindIdentity, ip: String, server: LoopbackHTTPServer)?
    /// The listener that is binding now. At most one.
    private var starting: (version: Int, identity: DirectBindCertificate.DirectBindIdentity, ip: String, server: LoopbackHTTPServer)?
    private var retryScheduled = false

    /// `address` returns the tailnet IPv4 address to bind. It is called on every bind and on every `tick`. When it
    /// throws, the listener keeps its current state and the retry runs later.
    public init(address: @escaping @Sendable () throws -> String, port: UInt16, endpoint: MCPHTTPEndpoint,
                log: @escaping @Sendable (String) -> Void,
                identify: @escaping @Sendable (String) async -> WhoIsIdentity? = { _ in nil },
                whois: @escaping @Sendable (String, UInt16, HTTPRequest, String, WhoIsIdentity?) async -> String?,
                onAuditDrop: (@Sendable (Int) -> Void)? = nil,
                retryDelay: TimeInterval = DirectBindListener.bindRetry,
                allowedHosts: Set<String> = MCPRequestGuard.loopbackHosts,
                allowLoopbackHosts: Bool = true) {
        self.address = address
        self.port = port
        self.endpoint = endpoint
        self.log = log
        self.identify = identify
        self.whois = whois
        self.onAuditDrop = onAuditDrop
        self.retryDelay = retryDelay
        self.allowedHosts = allowedHosts
        self.allowLoopbackHosts = allowLoopbackHosts
    }

    /// Updates the Host allow-list for both any active listener and future rebinds.
    public func setAllowedHosts(_ hosts: Set<String>) {
        queue.async {
            self.allowedHosts = hosts
            self.serving?.server.setAllowedHosts(hosts)
            self.starting?.server.setAllowedHosts(hosts)
        }
    }

    /// Serves `identity` (and optional intermediate chain certificates): starts a listener for it, replacing the serving one.
    public func install(identity: SecIdentity, certificates: [SecCertificate] = []) {
        install(DirectBindCertificate.DirectBindIdentity(identity: identity, certificates: certificates))
    }

    /// Serves a loaded `DirectBindIdentity` (leaf + chain certificates): starts a listener for it, replacing the serving one (#328).
    public func install(_ loaded: DirectBindCertificate.DirectBindIdentity) {
        queue.async {
            self.version += 1
            self.pending = (self.version, loaded)
            self.triggerAddressRead()
        }
    }

    /// Called every `DirectBindRenewal.addressEvery` seconds. Re-reads the tailnet address: when it differs from the one
    /// served, the listener is rebound to the new address. When nothing is serving, it tries again now.
    public func tick() {
        queue.async {
            self.triggerAddressRead()
        }
    }

    /// Runs on `queue`. Coalesces address reads and runs the blocking `address()` call off `queue`.
    private func triggerAddressRead() {
        guard !addressReadInFlight else { return }
        addressReadInFlight = true
        addressQueue.async { [weak self] in
            guard let self else { return }
            let ip = self.readAddress()
            self.queue.async {
                self.addressReadInFlight = false
                if let ip {
                    self.attempt(ip: ip)
                } else if self.starting == nil {
                    self.scheduleRetry()
                }
            }
        }
    }

    /// Runs on `addressQueue`. Reads the tailnet address, or logs why it cannot and returns nil.
    private func readAddress() -> String? {
        do {
            return try address()
        } catch {
            log("direct-bind: not listening yet: \(error)")
            return nil
        }
    }

    /// Runs on `queue`. Starts a listener for the newest identity at `ip`, unless that listener is already serving or
    /// a bind is in progress. Stops a serving listener only when it has to be replaced. `ip` is read once by the
    /// caller; nil means the address is not readable, so the retry runs later.
    private func attempt(ip: String?) {
        guard let target = pending, starting == nil else { return }
        guard let ip else {
            scheduleRetry()
            return
        }
        if let serving, serving.version == target.version, serving.ip == ip { return }
        if let serving, serving.ip != ip {
            log("direct-bind: tailnet address changed \(serving.ip) -> \(ip); rebinding")
        }
        serving?.server.stop()
        serving = nil
        do {
            let server = try LoopbackHTTPServer(host: ip, port: port, endpoint: endpoint, log: log,
                                                allowedHosts: allowedHosts, tailnetPort: String(port),
                                                allowLoopbackHosts: allowLoopbackHosts,
                                                identity: target.identity.identity,
                                                certificates: target.identity.certificates,
                                                identify: identify, whois: whois,
                                                onAuditDrop: onAuditDrop,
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
                // The address or the identity may have changed while this listener was binding.
                triggerAddressRead()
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
            self.triggerAddressRead()
        }
    }
}
