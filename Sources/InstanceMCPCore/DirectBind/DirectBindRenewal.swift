import Foundation
import Security

/// Keeps the direct listener's TLS identity current (openabdev/openab-computer#257 step 1).
///
/// It reads the node name and issues or renews at start, then every 12 hours. The CLI returns Tailscale's cached
/// certificate until renewal is due, so most runs change nothing. After a failure it retries every 10 minutes, and a
/// failure keeps the identity already installed. `onIdentity` runs when the bundle on disk differs from the bytes
/// last loaded, so a load that failed after the bundle was written is retried on the next run. `onTick` runs every
/// `addressEvery` seconds on its own schedule, so the listener follows a changed tailnet address without waiting for
/// a renewal step, and a failing certificate step does not delay it.
public final class DirectBindRenewal: @unchecked Sendable {
    public static let renewEvery: TimeInterval = 12 * 60 * 60
    public static let retryEvery: TimeInterval = 10 * 60
    /// How often `onTick` runs: the tailnet address is read at this interval.
    public static let addressEvery: TimeInterval = 30

    private let cli: String
    private let runner: FirstRunSetup.TailscaleCommandRunner
    private let directory: URL
    private let cliStaging: URL
    private let log: @Sendable (String) -> Void
    private let onIdentity: @Sendable (SecIdentity) -> Void
    private let onIdentityChain: (@Sendable (DirectBindCertificate.DirectBindIdentity) -> Void)?
    private let onFQDN: @Sendable (String) -> Void
    private let onTick: @Sendable () -> Void
    private let addressEvery: TimeInterval
    private let loadIdentity: @Sendable (URL) throws -> SecIdentity
    private let loadIdentityChain: (@Sendable (URL) throws -> DirectBindCertificate.DirectBindIdentity)?
    private var task: Task<Void, Never>?

    public init(cli: String, runner: @escaping FirstRunSetup.TailscaleCommandRunner, directory: URL, cliStaging: URL,
                log: @escaping @Sendable (String) -> Void, onIdentity: @escaping @Sendable (SecIdentity) -> Void,
                onIdentityChain: (@Sendable (DirectBindCertificate.DirectBindIdentity) -> Void)? = nil,
                onFQDN: @escaping @Sendable (String) -> Void = { _ in },
                onTick: @escaping @Sendable () -> Void = {},
                addressEvery: TimeInterval = DirectBindRenewal.addressEvery,
                loadIdentity: @escaping @Sendable (URL) throws -> SecIdentity = { try DirectBindCertificate.identity(bundleURL: $0) },
                loadIdentityChain: (@Sendable (URL) throws -> DirectBindCertificate.DirectBindIdentity)? = nil) {
        self.cli = cli
        self.runner = runner
        self.directory = directory
        self.cliStaging = cliStaging
        self.log = log
        self.onIdentity = onIdentity
        self.onIdentityChain = onIdentityChain
        self.onFQDN = onFQDN
        self.onTick = onTick
        self.addressEvery = addressEvery
        self.loadIdentity = loadIdentity
        self.loadIdentityChain = loadIdentityChain
    }

    /// Removes leftovers of a run that was killed between export and import, then starts the loop.
    public func start() {
        DirectBindCertificate.sweepStaging(directory: directory)
        DirectBindCertificate.sweepCLIStaging(cliStaging: cliStaging, log: log)
        task = Task.detached { [self] in await run() }
    }

    public func stop() { task?.cancel() }

    /// One issuance step: returns the wait before the next one. `loaded` holds the bundle bytes last installed.
    /// The node name is read on every step. `fqdn` holds the name the previous step saw, so a change is logged.
    /// Exposed for tests; `run` loops on it.
    public func step(fqdn: inout String?, loaded: inout Data?) -> TimeInterval {
        do {
            let name = try DirectBindCertificate.fqdn(cli: cli, runner: runner)
            let changed = try DirectBindCertificate.issueOrRenew(cli: cli, runner: runner, directory: directory, fqdn: name,
                                                                 cliStaging: cliStaging)
            let bundleURL = DirectBindCertificate.bundleURL(directory: directory, fqdn: name)
            let bytes = try Data(contentsOf: bundleURL)
            var updated = false
            if bytes != loaded {
                if let onIdentityChain {
                    let loader = loadIdentityChain ?? { try DirectBindCertificate.identityAndChain(bundleURL: $0) }
                    let loadedChain = try loader(bundleURL)
                    if fqdn != name {
                        if let old = fqdn {
                            log("direct-bind: certificate name changed \(old) -> \(name)")
                        }
                        fqdn = name
                        onFQDN(name)
                    }
                    onIdentityChain(loadedChain)
                    updated = true
                } else {
                    let id = try loadIdentity(bundleURL)
                    if fqdn != name {
                        if let old = fqdn {
                            log("direct-bind: certificate name changed \(old) -> \(name)")
                        }
                        fqdn = name
                        onFQDN(name)
                    }
                    onIdentity(id)
                    updated = true
                }
            } else if fqdn != name {
                if let old = fqdn {
                    log("direct-bind: certificate name changed \(old) -> \(name)")
                }
                fqdn = name
                onFQDN(name)
            }
            if updated {
                loaded = bytes
                log("direct-bind: certificate \(changed ? "issued or renewed" : "loaded"); TLS identity ready")
            }
            // The listener holds the new identity in memory, so bundles of retired names can go. A restart can
            // leave a retired name's bundle behind, which the sweep also covers.
            DirectBindCertificate.sweepRetiredBundles(directory: directory,
                                                      keeping: DirectBindCertificate.bundleURL(directory: directory, fqdn: name))
            return DirectBindRenewal.renewEvery
        } catch {
            log("direct-bind: certificate not updated: \(error)")
            return DirectBindRenewal.retryEvery
        }
    }

    /// Runs the certificate steps, and beside them the address reads. The two schedules do not wait on each other.
    private func run() async {
        let addressTask = Task.detached { [self] in
            while !Task.isCancelled {
                onTick()
                try? await Task.sleep(nanoseconds: UInt64(addressEvery * 1_000_000_000))
            }
        }
        defer { addressTask.cancel() }
        var fqdn: String?
        var loaded: Data?
        while !Task.isCancelled {
            let wait = step(fqdn: &fqdn, loaded: &loaded)
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }
}
