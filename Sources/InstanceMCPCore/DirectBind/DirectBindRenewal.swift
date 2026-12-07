import Foundation
import Security

/// Keeps the direct listener's TLS identity current (openabdev/openab-computer#257 step 1).
///
/// It issues or renews at start, then every 12 hours. The CLI returns Tailscale's cached certificate until renewal
/// is due, so most runs change nothing. After a failure it retries every 10 minutes, and a failure keeps the identity
/// already installed. `onIdentity` runs when the bytes changed or when the first identity is ready.
public final class DirectBindRenewal: @unchecked Sendable {
    public static let renewEvery: TimeInterval = 12 * 60 * 60
    public static let retryEvery: TimeInterval = 10 * 60

    private let cli: String
    private let runner: FirstRunSetup.TailscaleCommandRunner
    private let directory: URL
    private let log: @Sendable (String) -> Void
    private let onIdentity: @Sendable (SecIdentity) -> Void
    private var task: Task<Void, Never>?

    public init(cli: String, runner: @escaping FirstRunSetup.TailscaleCommandRunner, directory: URL,
                log: @escaping @Sendable (String) -> Void, onIdentity: @escaping @Sendable (SecIdentity) -> Void) {
        self.cli = cli
        self.runner = runner
        self.directory = directory
        self.log = log
        self.onIdentity = onIdentity
    }

    public func start() {
        task = Task.detached { [self] in await run() }
    }

    public func stop() { task?.cancel() }

    /// One issuance step: `(installed, nextWait)`. Exposed for tests; `run` loops on it.
    public func step(fqdn: inout String?, installed: inout Bool) -> TimeInterval {
        do {
            let name: String
            if let known = fqdn { name = known } else {
                name = try DirectBindCertificate.fqdn(cli: cli, runner: runner)
                fqdn = name
            }
            let changed = try DirectBindCertificate.issueOrRenew(cli: cli, runner: runner, directory: directory, fqdn: name)
            if changed || !installed {
                let identity = try DirectBindCertificate.identity(certURL: directory.appendingPathComponent("\(name).crt"),
                                                                  keyURL: directory.appendingPathComponent("\(name).key"))
                onIdentity(identity)
                installed = true
                log("direct-bind: certificate \(changed ? "issued or renewed" : "loaded"); TLS identity ready")
            }
            return DirectBindRenewal.renewEvery
        } catch {
            log("direct-bind: certificate not updated: \(error)")
            return DirectBindRenewal.retryEvery
        }
    }

    private func run() async {
        var fqdn: String?
        var installed = false
        while !Task.isCancelled {
            let wait = step(fqdn: &fqdn, installed: &installed)
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }
}
