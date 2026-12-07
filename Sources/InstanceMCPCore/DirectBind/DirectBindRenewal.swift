import Foundation
import Security

/// Keeps the direct listener's TLS identity current (openabdev/openab-computer#257 step 1).
///
/// It reads the node name and issues or renews at start, then every 12 hours. The CLI returns Tailscale's cached
/// certificate until renewal is due, so most runs change nothing. After a failure it retries every 10 minutes, and a
/// failure keeps the identity already installed. `onIdentity` runs when the bundle on disk differs from the bytes
/// last loaded, so a load that failed after the bundle was written is retried on the next run. `onTick` runs after
/// every step, so the listener can follow a changed tailnet address on the same schedule.
public final class DirectBindRenewal: @unchecked Sendable {
    public static let renewEvery: TimeInterval = 12 * 60 * 60
    public static let retryEvery: TimeInterval = 10 * 60

    private let cli: String
    private let runner: FirstRunSetup.TailscaleCommandRunner
    private let directory: URL
    private let log: @Sendable (String) -> Void
    private let onIdentity: @Sendable (SecIdentity) -> Void
    private let onTick: @Sendable () -> Void
    private let loadIdentity: @Sendable (URL) throws -> SecIdentity
    private var task: Task<Void, Never>?

    public init(cli: String, runner: @escaping FirstRunSetup.TailscaleCommandRunner, directory: URL,
                log: @escaping @Sendable (String) -> Void, onIdentity: @escaping @Sendable (SecIdentity) -> Void,
                onTick: @escaping @Sendable () -> Void = {},
                loadIdentity: @escaping @Sendable (URL) throws -> SecIdentity = { try DirectBindCertificate.identity(bundleURL: $0) }) {
        self.cli = cli
        self.runner = runner
        self.directory = directory
        self.log = log
        self.onIdentity = onIdentity
        self.onTick = onTick
        self.loadIdentity = loadIdentity
    }

    /// Removes leftovers of a run that was killed between export and import, then starts the loop.
    public func start() {
        DirectBindCertificate.sweepStaging(directory: directory)
        task = Task.detached { [self] in await run() }
    }

    public func stop() { task?.cancel() }

    /// One issuance step: returns the wait before the next one. `loaded` holds the bundle bytes last installed.
    /// The node name is read on every step. `fqdn` holds the name the previous step saw, so a change is logged.
    /// Exposed for tests; `run` loops on it.
    public func step(fqdn: inout String?, loaded: inout Data?) -> TimeInterval {
        do {
            let name = try DirectBindCertificate.fqdn(cli: cli, runner: runner)
            if let old = fqdn, old != name {
                log("direct-bind: certificate name changed \(old) -> \(name)")
            }
            let changed = try DirectBindCertificate.issueOrRenew(cli: cli, runner: runner, directory: directory, fqdn: name)
            let bundleURL = DirectBindCertificate.bundleURL(directory: directory, fqdn: name)
            let bytes = try Data(contentsOf: bundleURL)
            if bytes != loaded {
                let identity = try loadIdentity(bundleURL)
                onIdentity(identity)
                loaded = bytes
                log("direct-bind: certificate \(changed ? "issued or renewed" : "loaded"); TLS identity ready")
            }
            // The listener holds the new identity in memory, so the bundle of the retired name can go. The name is
            // recorded only after the new identity loaded, so a failed load is retried with the same comparison.
            if let old = fqdn, old != name {
                try? FileManager.default.removeItem(at: DirectBindCertificate.bundleURL(directory: directory, fqdn: old))
            }
            fqdn = name
            return DirectBindRenewal.renewEvery
        } catch {
            log("direct-bind: certificate not updated: \(error)")
            return DirectBindRenewal.retryEvery
        }
    }

    private func run() async {
        var fqdn: String?
        var loaded: Data?
        while !Task.isCancelled {
            let wait = step(fqdn: &fqdn, loaded: &loaded)
            onTick()
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }
}
