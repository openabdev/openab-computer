import Foundation
import Security

/// Keeps the direct listener's TLS identity current (openabdev/openab-computer#257 step 1).
///
/// It issues or renews at start, then every 12 hours. The CLI returns Tailscale's cached certificate until renewal
/// is due, so most runs change nothing. After a failure it retries every 10 minutes, and a failure keeps the identity
/// already installed. `onIdentity` runs when the bundle on disk differs from the bytes last loaded, so a load that
/// failed after the bundle was written is retried on the next run.
public final class DirectBindRenewal: @unchecked Sendable {
    public static let renewEvery: TimeInterval = 12 * 60 * 60
    public static let retryEvery: TimeInterval = 10 * 60

    private let cli: String
    private let runner: FirstRunSetup.TailscaleCommandRunner
    private let directory: URL
    private let log: @Sendable (String) -> Void
    private let onIdentity: @Sendable (SecIdentity) -> Void
    private let loadIdentity: @Sendable (URL) throws -> SecIdentity
    private var task: Task<Void, Never>?

    public init(cli: String, runner: @escaping FirstRunSetup.TailscaleCommandRunner, directory: URL,
                log: @escaping @Sendable (String) -> Void, onIdentity: @escaping @Sendable (SecIdentity) -> Void,
                loadIdentity: @escaping @Sendable (URL) throws -> SecIdentity = { try DirectBindCertificate.identity(bundleURL: $0) }) {
        self.cli = cli
        self.runner = runner
        self.directory = directory
        self.log = log
        self.onIdentity = onIdentity
        self.loadIdentity = loadIdentity
    }

    public func start() {
        task = Task.detached { [self] in await run() }
    }

    public func stop() { task?.cancel() }

    /// One issuance step: returns the wait before the next one. `loaded` holds the bundle bytes last installed.
    /// Exposed for tests; `run` loops on it.
    public func step(fqdn: inout String?, loaded: inout Data?) -> TimeInterval {
        do {
            let name: String
            if let known = fqdn { name = known } else {
                name = try DirectBindCertificate.fqdn(cli: cli, runner: runner)
                fqdn = name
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
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }
}
