import Darwin
import Foundation
import Network
import Security

/// The certificate for the direct listener, from the Tailscale CLI (openabdev/openab-computer#257).
///
/// Files live in `~/.config/oab-computer/direct-bind/` (or the `--state-dir` equivalent). The directory is 0700. The
/// live file is `<fqdn>.pem`, mode 0600, holding the certificate chain followed by the private key. The bundle is
/// assembled in `.staging/` and installed with a single rename, so the certificate and the key can never be out of
/// step. Nothing here is written into the repository, and no key bytes are logged.
///
/// The Tailscale CLI is sandboxed and cannot write into the directory above. It writes its certificate and key into
/// `cliStagingDirectory()` (`~/.kube/oab-computer-direct-bind/`), the one home-relative write grant in its
/// entitlements, and this code reads them from there. See `cliStagingDirectory()` for the reasoning.
public enum DirectBindCertificate {
    public static let cliTimeout: TimeInterval = 60

    public enum Failure: Error, CustomStringConvertible, Equatable {
        case cliFailed(String)
        case noSelfName
        case noTailnetAddress
        case invalidName
        case keyMismatch
        case io(String)
        case openssl(Int32)
        case importFailed
        case requiresMacOS15

        public var description: String {
            switch self {
            case .cliFailed(let why): return "tailscale cert: \(why)"
            case .noSelfName: return "tailscale status has no usable Self.DNSName"
            case .noTailnetAddress: return "tailscale ip -4 gave no tailnet address"
            case .invalidName: return "invalid certificate name"
            case .keyMismatch: return "the certificate and the key do not match"
            case .io(let why): return "file operation failed: \(why)"
            case .openssl(let status): return "openssl exited with \(status)"
            case .importFailed: return "the PKCS12 identity could not be imported"
            case .requiresMacOS15: return "direct bind needs macOS 15 or later (earlier systems may keep the key in the keychain)"
            }
        }
    }

    /// `~/.config/oab-computer/direct-bind`.
    public static func directory(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent(".config/oab-computer/direct-bind")
    }

    /// Where the sandboxed Tailscale CLI writes `tailscale cert` output: `~/.kube/oab-computer-direct-bind`.
    ///
    /// Measured from the app's entitlements (`codesign -d --entitlements -`, read only, 2026-12): Tailscale.app is
    /// sandboxed (`com.apple.security.app-sandbox`). Its file grants are `files.downloads.read-write` (`~/Downloads`),
    /// `files.user-selected.read-write` (files chosen in a panel) and one home-relative temporary exception,
    /// `temporary-exception.files.home-relative-path.read-write` = `/.kube/`. Nothing else under home is writable, so
    /// `~/.config`, `~/Library/Application Support` and `/tmp` all refuse the CLI's writes ("operation not permitted").
    /// `~/.kube/` is the choice: it needs no TCC prompt when this unsandboxed daemon reads it, unlike `~/Downloads`
    /// or another app's container. Its contents are deleted after each run. The grant is an exception Tailscale may
    /// remove; then the issue step fails and logs the CLI exit status. Staging must not be shared by two daemons.
    public static func cliStagingDirectory(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent(".kube/oab-computer-direct-bind")
    }

    /// The live PEM bundle for `fqdn` inside `directory`.
    public static func bundleURL(directory: URL, fqdn: String) -> URL {
        directory.appendingPathComponent("\(fqdn).pem")
    }

    /// False before macOS 15. The identity import keeps the key out of the keychain only from macOS 15 on.
    public static var isSupported: Bool {
        if #available(macOS 15.0, *) { return true }
        return false
    }

    /// `Self.DNSName` from `tailscale status --json`, without the trailing dot.
    public static func fqdn(cli: String, runner: FirstRunSetup.TailscaleCommandRunner) throws -> String {
        guard case .finished(let out, let status) = runner(cli, ["status", "--json"], cliTimeout), status == 0,
              let name = FirstRunSetup.tailscaleSelfDNSName(statusJSON: out), validName(name) else {
            throw Failure.noSelfName
        }
        return name
    }

    /// The node's tailnet IPv4 address from `tailscale ip -4`.
    public static func tailnetIPv4(cli: String, runner: FirstRunSetup.TailscaleCommandRunner) throws -> String {
        guard case .finished(let out, let status) = runner(cli, ["ip", "-4"], cliTimeout), status == 0,
              let ip = DirectBindConfig.tailnetIPv4(fromCLIOutput: out) else {
            throw Failure.noTailnetAddress
        }
        return ip
    }

    /// Dot-separated labels of letters, digits and `-`. A name that passes can be used as a file name.
    public static func validName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 253 else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.count <= 63 && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    /// Runs `tailscale cert` with its output in `cliStaging`, then assembles the bundle in `directory/.staging/` and
    /// installs it over the live one with one rename. Returns `true` when the bytes differ from the live bundle, or
    /// there is none. On any error the live bundle is untouched. A failed CLI run throws `cliFailed` with its exit
    /// status and stderr.
    public static func issueOrRenew(cli: String, runner: FirstRunSetup.TailscaleCommandRunner,
                                    directory: URL, fqdn: String, cliStaging: URL) throws -> Bool {
        guard validName(fqdn) else { throw Failure.invalidName }
        try ensurePrivateDirectory(directory)
        let staging = directory.appendingPathComponent(".staging")
        try ensurePrivateDirectory(staging)
        try ensurePrivateDirectory(cliStaging)
        // Each run gets its own directory, so two daemons on one host never share or mix a certificate and a key. The
        // directory is removed when the run ends; a run killed midway leaves it for `sweepCLIStaging` at the next start.
        let runDir = cliStaging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try ensurePrivateDirectory(runDir)
        defer { try? FileManager.default.removeItem(at: runDir) }
        let cliCrt = runDir.appendingPathComponent("\(fqdn).crt")
        let cliKey = runDir.appendingPathComponent("\(fqdn).key")
        let stagePem = staging.appendingPathComponent("\(fqdn).pem")
        let live = bundleURL(directory: directory, fqdn: fqdn)
        defer { try? FileManager.default.removeItem(at: stagePem) }

        let run = runner(cli, ["cert", "--cert-file", cliCrt.path, "--key-file", cliKey.path, fqdn], cliTimeout)
        guard case .finished(_, let status) = run, status == 0 else {
            throw Failure.cliFailed(describe(run))
        }
        try setPrivate(cliCrt)
        try setPrivate(cliKey)
        guard try publicKeysMatch(certURL: cliCrt, keyURL: cliKey) else { throw Failure.keyMismatch }
        let crt = try Data(contentsOf: cliCrt)
        let key = try Data(contentsOf: cliKey)
        guard !crt.isEmpty, !key.isEmpty else { throw Failure.cliFailed("empty output") }
        var bundle = crt
        if bundle.last != UInt8(ascii: "\n") { bundle.append(UInt8(ascii: "\n")) }
        bundle.append(key)
        try writePrivate(bundle, to: stagePem)
        let changed = (try? Data(contentsOf: live)) != bundle
        try rename(stagePem, live)
        return changed
    }

    /// Imported TLS identity paired with its full certificate chain from the PEM bundle (#328).
    public struct DirectBindIdentity: @unchecked Sendable {
        public let identity: SecIdentity
        public let certificates: [SecCertificate]

        public init(identity: SecIdentity, certificates: [SecCertificate] = []) {
            self.identity = identity
            self.certificates = certificates
        }
    }

    /// Parses all PEM `CERTIFICATE` blocks from `data` in file order into `SecCertificate`s.
    public static func parseCertificates(pemData: Data) -> [SecCertificate] {
        guard let text = String(data: pemData, encoding: .utf8) else { return [] }
        let beginMarker = "-----BEGIN CERTIFICATE-----"
        let endMarker = "-----END CERTIFICATE-----"
        var certs: [SecCertificate] = []
        var searchStart = text.startIndex
        while let beginRange = text.range(of: beginMarker, range: searchStart..<text.endIndex),
              let endRange = text.range(of: endMarker, range: beginRange.upperBound..<text.endIndex) {
            let b64 = text[beginRange.upperBound..<endRange.lowerBound]
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            if let der = Data(base64Encoded: b64),
               let cert = SecCertificateCreateWithData(nil, der as CFData) {
                certs.append(cert)
            }
            searchStart = endRange.upperBound
        }
        return certs
    }

    /// The `SecIdentity` and full certificate chain for the live bundle (#328).
    public static func identityAndChain(bundleURL: URL) throws -> DirectBindIdentity {
        guard #available(macOS 15.0, *) else { throw Failure.requiresMacOS15 }
        let staging = bundleURL.deletingLastPathComponent().appendingPathComponent(".staging")
        try ensurePrivateDirectory(staging)
        let p12 = staging.appendingPathComponent("identity-\(UUID().uuidString).p12")
        let pass = UUID().uuidString
        guard FileManager.default.createFile(atPath: p12.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw Failure.io("cannot create the PKCS12 file")
        }
        defer { try? FileManager.default.removeItem(at: p12) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = ["pkcs12", "-export", "-in", bundleURL.path, "-out", p12.path,
                             "-passout", "env:OAB_DIRECT_P12_PASS",
                             "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1"]
        process.environment = ["OAB_DIRECT_P12_PASS": pass]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure.openssl(-1) }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.openssl(process.terminationStatus) }

        let data = try Data(contentsOf: p12)
        var items: CFArray?
        let options: [String: Any] = [kSecImportExportPassphrase as String: pass, kSecImportToMemoryOnly as String: true]
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
              let array = items as? [[String: Any]],
              let identity = array.first?[kSecImportItemIdentity as String] else {
            throw Failure.importFailed
        }
        let pemCerts = (try? Data(contentsOf: bundleURL)).map(parseCertificates(pemData:)) ?? []
        let chainCerts: [SecCertificate]
        if pemCerts.count > 1 {
            chainCerts = pemCerts
        } else if let importedChain = array.first?[kSecImportItemCertChain as String] as? [SecCertificate], !importedChain.isEmpty {
            chainCerts = importedChain
        } else {
            chainCerts = pemCerts
        }
        return DirectBindIdentity(identity: identity as! SecIdentity, certificates: chainCerts)
    }

    /// The `SecIdentity` for the live bundle. The PKCS12 is made in `.staging/` with the system openssl, the passphrase
    /// is random and reaches openssl only through its environment, and the file is deleted after the import. Refused
    /// before macOS 15, where the import cannot keep the key out of the default keychain.
    public static func identity(bundleURL: URL) throws -> SecIdentity {
        try identityAndChain(bundleURL: bundleURL).identity
    }

    // MARK: - files

    /// One line for a failed CLI run: the exit status and up to 400 characters of its output (the first 200 and last
    /// 200 characters when longer, from stderr appended by the runner for a failing exit). A run that timed out or
    /// did not start says so. No key bytes are in the output.
    static func describe(_ run: FirstRunSetup.TailscaleRun) -> String {
        switch run {
        case .finished(let output, let status):
            let text = String(decoding: output, as: UTF8.self)
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: " | ")
            guard !text.isEmpty else { return "exit status \(status): no output" }
            let shown = text.count > 400 ? "\(text.prefix(200)) ... \(text.suffix(200))" : text
            return "exit status \(status): \(shown)"
        case .timeout:
            return "timed out after \(Int(cliTimeout)) seconds"
        case .launchFailed:
            return "the CLI could not be started"
        }
    }

    /// Removes entries under the CLI staging directory older than `maxAge` (default: twice `cliTimeout`), so a
    /// startup sweep never deletes another daemon's in-flight `tailscale cert` run. Called once at startup. A missing
    /// directory is not an error.
    public static func sweepCLIStaging(cliStaging: URL, maxAge: TimeInterval = cliTimeout * 2,
                                       now: Date = Date(), log: @Sendable (String) -> Void = { _ in }) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cliStaging.path) else { return }
        let names: [String]
        do {
            names = try fm.contentsOfDirectory(atPath: cliStaging.path)
        } catch {
            log("direct-bind: cli staging sweep failed: \(error.localizedDescription)")
            return
        }
        var removed = 0
        var failed = 0
        for name in names {
            let entry = cliStaging.appendingPathComponent(name)
            // Use lstat so a symlink's own mtime is checked and removeItem never follows it.
            var info = stat()
            guard lstat(entry.path, &info) == 0 else {
                failed += 1
                continue
            }
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
            guard now.timeIntervalSince(modified) >= maxAge else { continue }
            do {
                try fm.removeItem(at: entry)
                removed += 1
            } catch {
                failed += 1
                log("direct-bind: cli staging sweep could not remove \(name): \(error.localizedDescription)")
            }
        }
        if removed > 0 || failed > 0 {
            log("direct-bind: cli staging sweep removed \(removed) stale entry(ies), \(failed) failed")
        }
    }

    /// Removes `identity-*.p12` files that a run killed between export and import left in `.staging/`. Each one holds
    /// a private key, and nothing else removes it. A missing staging directory is not an error.
    public static func sweepStaging(directory: URL) {
        let staging = directory.appendingPathComponent(".staging")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: staging.path) else { return }
        for name in names where name.hasPrefix("identity-") && name.hasSuffix(".p12") {
            try? FileManager.default.removeItem(at: staging.appendingPathComponent(name))
        }
    }

    /// Removes every `*.pem` bundle in `directory` except `live`. A name retired across a restart leaves its bundle
    /// behind, and the in-process removal never sees it. Errors are ignored; the next run tries again.
    public static func sweepRetiredBundles(directory: URL, keeping live: URL) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.hasSuffix(".pem") && name != live.lastPathComponent {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// True when the certificate and the key carry the same public key. Only reads the two files.
    static func publicKeysMatch(certURL: URL, keyURL: URL) throws -> Bool {
        guard let certKey = try openssl(["x509", "-noout", "-pubkey", "-in", certURL.path]),
              let keyKey = try openssl(["pkey", "-pubout", "-in", keyURL.path]),
              !certKey.isEmpty else { return false }
        return certKey == keyKey
    }

    /// Runs the system openssl with an empty environment and returns stdout, or nil on a non-zero exit. Stderr is
    /// discarded, so no key text reaches a log.
    static func openssl(_ args: [String]) throws -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = args
        process.environment = [:]
        let stdout = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure.openssl(-1) }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }

    static func ensurePrivateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        // A symbolic link at the leaf would send the files, and the 0700 change, to wherever it points.
        var info = stat()
        if lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK {
            throw Failure.io("\(url.lastPathComponent) is a symbolic link")
        }
        do {
            try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        } catch {
            throw Failure.io("directory: \(error.localizedDescription)")
        }
    }

    static func setPrivate(_ url: URL) throws {
        do { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        catch { throw Failure.io("chmod: \(error.localizedDescription)") }
    }

    /// Writes `data` into a new file with mode 0600 from the start, replacing any old file.
    static func writePrivate(_ data: Data, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw Failure.io("cannot write \(url.lastPathComponent)")
        }
    }

    static func rename(_ from: URL, _ to: URL) throws {
        if Darwin.rename(from.path, to.path) != 0 { throw Failure.io("rename: errno \(errno)") }
    }
}

/// The TLS options of the direct listener: the identity (with any intermediate chain certificates) and TLS 1.2 or later.
public enum DirectBindTLS {
    public static func options(identity: DirectBindCertificate.DirectBindIdentity) -> NWProtocolTLS.Options {
        options(identity: identity.identity, certificates: identity.certificates)
    }

    /// The certificates to send after the identity's leaf: the bundle without that leaf (the TLS stack
    /// already presents it) and without self-signed roots (subject == issuer; clients hold their own
    /// trust anchors). Order is preserved. Cross-signed intermediates (subject != issuer, such as
    /// an intermediate signed by a second root) stay, so this is not "drop the last certificate".
    static func chainTail(identity: SecIdentity, certificates: [SecCertificate]) -> [SecCertificate] {
        var leafDER: Data?
        var leaf: SecCertificate?
        if SecIdentityCopyCertificate(identity, &leaf) == errSecSuccess, let leaf {
            leafDER = SecCertificateCopyData(leaf) as Data
        }
        func isSelfSigned(_ c: SecCertificate) -> Bool {
            guard let subject = SecCertificateCopyNormalizedSubjectSequence(c) as Data?,
                  let issuer = SecCertificateCopyNormalizedIssuerSequence(c) as Data? else { return false }
            return subject == issuer
        }
        var out: [SecCertificate] = []
        for (i, c) in certificates.enumerated() {
            let isLeaf: Bool
            if let leafDER { isLeaf = (SecCertificateCopyData(c) as Data) == leafDER } else { isLeaf = i == 0 }
            if isLeaf || isSelfSigned(c) { continue }
            out.append(c)
        }
        return out
    }

    /// `sec_identity_create_with_certificates` can return nil; the plain identity is the fallback so the
    /// listener never starts without a local identity.
    static func localIdentity(
        identity: SecIdentity,
        certificates: [SecCertificate],
        createWithCertificates: (SecIdentity, CFArray) -> sec_identity_t? = { sec_identity_create_with_certificates($0, $1) }
    ) -> sec_identity_t? {
        let tail = chainTail(identity: identity, certificates: certificates)
        if !tail.isEmpty, let withChain = createWithCertificates(identity, tail as CFArray) {
            return withChain
        }
        return sec_identity_create(identity)
    }

    public static func options(identity: SecIdentity, certificates: [SecCertificate] = []) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let secOptions = tls.securityProtocolOptions
        if let local = localIdentity(identity: identity, certificates: certificates) {
            sec_protocol_options_set_local_identity(secOptions, local)
        }
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
        return tls
    }
}
