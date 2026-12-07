import Darwin
import Foundation
import Network
import Security

/// The certificate for the direct listener, from the Tailscale CLI (openabdev/openab-computer#257).
///
/// Files live in `~/.config/oab-computer/direct-bind/`: the directory is 0700, `<fqdn>.crt` and `<fqdn>.key` are
/// 0600. Issuance writes into `.staging/` first and renames over the live pair, so a failed run leaves the live files
/// as they were. Nothing here is written into the repository, and no key bytes are logged.
public enum DirectBindCertificate {
    public static let cliTimeout: TimeInterval = 60

    public enum Failure: Error, CustomStringConvertible, Equatable {
        case cliFailed(String)
        case noSelfName
        case noTailnetAddress
        case invalidName
        case io(String)
        case openssl(Int32)
        case importFailed

        public var description: String {
            switch self {
            case .cliFailed(let why): return "tailscale cert: \(why)"
            case .noSelfName: return "tailscale status has no usable Self.DNSName"
            case .noTailnetAddress: return "tailscale ip -4 gave no tailnet address"
            case .invalidName: return "invalid certificate name"
            case .io(let why): return "file operation failed: \(why)"
            case .openssl(let status): return "openssl pkcs12 exited with \(status)"
            case .importFailed: return "the PKCS12 identity could not be imported"
            }
        }
    }

    /// `~/.config/oab-computer/direct-bind`.
    public static func directory(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home).appendingPathComponent(".config/oab-computer/direct-bind")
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

    /// Runs `tailscale cert` into `.staging/`, then installs the pair. Returns `true` when the bytes differ from the
    /// live pair, or there was no live pair.
    public static func issueOrRenew(cli: String, runner: FirstRunSetup.TailscaleCommandRunner,
                                    directory: URL, fqdn: String) throws -> Bool {
        guard validName(fqdn) else { throw Failure.invalidName }
        try ensurePrivateDirectory(directory)
        let staging = directory.appendingPathComponent(".staging")
        try ensurePrivateDirectory(staging)
        let stageCrt = staging.appendingPathComponent("\(fqdn).crt")
        let stageKey = staging.appendingPathComponent("\(fqdn).key")
        let liveCrt = directory.appendingPathComponent("\(fqdn).crt")
        let liveKey = directory.appendingPathComponent("\(fqdn).key")
        do {
            for url in [stageCrt, stageKey] { try? FileManager.default.removeItem(at: url) }
            guard case .finished(_, let status) = runner(cli, ["cert", "--cert-file", stageCrt.path, "--key-file", stageKey.path, fqdn], cliTimeout),
                  status == 0 else {
                throw Failure.cliFailed("did not finish")
            }
            try setPrivate(stageCrt)
            try setPrivate(stageKey)
            let crt = try Data(contentsOf: stageCrt)
            let key = try Data(contentsOf: stageKey)
            guard !crt.isEmpty, !key.isEmpty else { throw Failure.cliFailed("empty output") }
            let changed = (try? Data(contentsOf: liveCrt)) != crt || (try? Data(contentsOf: liveKey)) != key
            try rename(stageCrt, liveCrt)
            try rename(stageKey, liveKey)
            return changed
        } catch {
            for url in [stageCrt, stageKey] { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    /// The `SecIdentity` for the pair. The PKCS12 is made in `.staging/` with the system openssl, the passphrase is
    /// random and reaches openssl only through its environment, and the file is deleted after the import.
    public static func identity(certURL: URL, keyURL: URL) throws -> SecIdentity {
        let staging = certURL.deletingLastPathComponent().appendingPathComponent(".staging")
        try ensurePrivateDirectory(staging)
        let p12 = staging.appendingPathComponent("identity-\(UUID().uuidString).p12")
        let pass = UUID().uuidString
        guard FileManager.default.createFile(atPath: p12.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw Failure.io("cannot create the PKCS12 file")
        }
        defer { try? FileManager.default.removeItem(at: p12) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = ["pkcs12", "-export", "-inkey", keyURL.path, "-in", certURL.path, "-out", p12.path,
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
        var options: [String: Any] = [kSecImportExportPassphrase as String: pass]
        // Keeps the imported key out of the keychain. The key is only available from macOS 15; on 14 the
        // identity may be added to the default keychain.
        if #available(macOS 15.0, *) { options[kSecImportToMemoryOnly as String] = true }
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
              let array = items as? [[String: Any]],
              let identity = array.first?[kSecImportItemIdentity as String] else {
            throw Failure.importFailed
        }
        return identity as! SecIdentity
    }

    // MARK: - files

    static func ensurePrivateDirectory(_ url: URL) throws {
        let fm = FileManager.default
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

    static func rename(_ from: URL, _ to: URL) throws {
        if Darwin.rename(from.path, to.path) != 0 { throw Failure.io("rename: errno \(errno)") }
    }
}

/// The TLS options of the direct listener: the identity and TLS 1.2 or later.
public enum DirectBindTLS {
    public static func options(identity: SecIdentity) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let secOptions = tls.securityProtocolOptions
        if let local = sec_identity_create(identity) {
            sec_protocol_options_set_local_identity(secOptions, local)
        }
        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
        return tls
    }
}
