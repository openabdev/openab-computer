import Foundation
import Network
import Security

/// The direct listener on the tailnet address (openabdev/openab-computer#257 step 1).
///
/// Each identity gets its own listener on the tailnet address and port. A replacement needs the port, and two
/// listeners cannot bind the same address and port here (measured on macOS), so the working listener is stopped
/// before the replacement binds. If the replacement fails to bind, the working identity is bound again at once, and
/// the replacement is retried every 30 seconds. A bind that fails at first start is retried the same way. The
/// loopback listener that `tailscale serve` uses is never touched.
///
/// All state changes run on one serial queue, so the listener state needs no lock.
public final class DirectBindListener: @unchecked Sendable {
    public static let bindRetry: TimeInterval = 30

    private let address: @Sendable () throws -> String
    private let port: UInt16
    private let endpoint: MCPHTTPEndpoint
    private let log: @Sendable (String) -> Void
    private let whois: @Sendable (_ peerIP: String, _ peerPort: UInt16, _ request: HTTPRequest) async -> String?
    private let retryDelay: TimeInterval
    private let queue = DispatchQueue(label: "oab-computer.direct-bind")
    private var version = 0
    private var pending: (version: Int, identity: SecIdentity)?
    private var serving: (version: Int, identity: SecIdentity, ip: String, server: LoopbackHTTPServer)?
    private var candidate: (version: Int, identity: SecIdentity, ip: String, server: LoopbackHTTPServer,
                            replacing: Bool, rollback: Bool)?
    /// The listener a replacement stopped, kept for a rollback if the replacement cannot bind.
    private var previous: (version: Int, identity: SecIdentity, ip: String)?
    private var retryScheduled = false

    /// `address` returns the tailnet IPv4 address to bind. It is called for every bind. When it fails, the working
    /// listener keeps running.
    public init(address: @escaping @Sendable () throws -> String, port: UInt16, endpoint: MCPHTTPEndpoint,
                log: @escaping @Sendable (String) -> Void,
                whois: @escaping @Sendable (String, UInt16, HTTPRequest) async -> String?,
                retryDelay: TimeInterval = DirectBindListener.bindRetry) {
        self.address = address
        self.port = port
        self.endpoint = endpoint
        self.log = log
        self.whois = whois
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

    /// Runs on `queue`. Starts a listener for the newest identity, unless that identity is already serving or a
    /// listener for it is still starting.
    private func attempt() {
        guard let target = pending, candidate == nil, serving?.version != target.version else { return }
        do {
            let ip = try address()
            try start(version: target.version, identity: target.identity, ip: ip, rollback: false)
        } catch {
            log("direct-bind: not listening yet: \(error)")
            scheduleRetry()
        }
    }

    /// Runs on `queue`. A replacement stops the working listener first. A rollback does not.
    private func start(version: Int, identity: SecIdentity, ip: String, rollback: Bool) throws {
        let replacing = serving != nil && !rollback
        if !rollback, let old = serving {
            old.server.stop()
            serving = nil
            previous = (old.version, old.identity, old.ip)
        }
        let server = try LoopbackHTTPServer(host: ip, port: port, endpoint: endpoint, log: log,
                                            identity: identity, whois: whois)
        candidate = (version, identity, ip, server, replacing, rollback)
        server.start { [weak self] state in
            self?.queue.async { self?.stateChanged(server, state) }
        }
    }

    /// Runs on `queue`.
    private func stateChanged(_ server: LoopbackHTTPServer, _ state: NWListener.State) {
        if let candidate, candidate.server === server {
            switch state {
            case .ready:
                self.candidate = nil
                if !candidate.rollback, pending?.version != candidate.version {
                    // A newer identity arrived while this one was starting.
                    server.stop()
                    attempt()
                    return
                }
                serving = (candidate.version, candidate.identity, candidate.ip, server)
                if candidate.rollback {
                    log("direct-bind: failed replacement; the working certificate is serving again")
                    scheduleRetry()
                } else {
                    previous = nil
                    log(candidate.replacing
                        ? "direct-bind: renewed certificate is serving on the tailnet address, port \(port)"
                        : "direct-bind: listening on the tailnet address, port \(port)")
                }
            case .failed(let error), .waiting(let error):
                // `.waiting` means the address is not usable (for example, not up yet): treat it as a failed bind,
                // and stop the candidate so it cannot come up later outside the tracked state.
                self.candidate = nil
                server.stop()
                log("direct-bind: bind failed: \(error)")
                if candidate.replacing, let old = previous {
                    previous = nil
                    do {
                        try start(version: old.version, identity: old.identity, ip: old.ip, rollback: true)
                    } catch {
                        log("direct-bind: rollback failed: \(error)")
                    }
                }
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
