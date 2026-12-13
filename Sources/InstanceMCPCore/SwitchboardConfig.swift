import Foundation
import CryptoKit
import Security
import LocalAuthentication
#if canImport(Darwin)
import Darwin
#endif

/// The switchboard settings this daemon dials with. The secret is held in memory
/// for a dial and is never shown or logged.
public struct SwitchboardConfig: Equatable, Sendable {
    public var url: URL
    public var secret: String
    public var profile: ToolProfile
    /// The profile name as written (a flag or `switchboard.profile`), when it differs from `profile`.
    public var requestedProfile: String
    /// Set when the name was mapped or not recognised (`desktop` → `observe`, #59). Logged, audited and shown.
    public var profileWarning: String?

    public init(url: URL, secret: String, profile: ToolProfile,
                requestedProfile: String? = nil, profileWarning: String? = nil) {
        self.url = url; self.secret = secret; self.profile = profile
        self.requestedProfile = requestedProfile ?? profile.rawValue
        self.profileWarning = profileWarning
    }
}

/// Never prints the secret, so a config in a log line, a debugger or an assertion
/// message shows the URL and profile only.
extension SwitchboardConfig: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "SwitchboardConfig(url: \(url.absoluteString), secret: <redacted>, profile: \(profile.rawValue))"
    }
    public var debugDescription: String { description }
}

/// Which profiles the menu offers for a switchboard, and which need the
/// shell-equivalent confirmation. The profile model itself is `ToolProfile`.
public enum ProfileChoice {
    public static let choices: [ToolProfile] = [.observe, .owner]

    public static func needsConfirmation(_ profile: ToolProfile) -> Bool {
        profile.isShellEquivalent
    }
}

/// What the daemon does at startup with the switchboard settings, and what to log
/// about it. Saved files win over launch flags (#57); flags with an unreadable secret
/// and nothing saved leave the switchboard off rather than exiting (#57).
public struct SwitchboardStartup: Equatable, Sendable {
    public enum Mode: Equatable, Sendable {
        /// The files saved by the menu (or by hand) replace the launch flags.
        case saved
        /// The launch flags, when no saved config exists.
        case flags
        /// Flags were given but their secret file cannot be read, and nothing is saved.
        case disabled
        /// No switchboard at all.
        case none
    }

    public let mode: Mode
    /// The config to dial, for `saved` and `flags`.
    public let config: SwitchboardConfig?
    /// One log line for the cases the operator must notice: a saved file overriding a
    /// flag, or the switchboard disabled. Never contains the secret.
    public let warning: String?

    /// Whether this process may dial from the saved files. Saved files apply only to the
    /// installer's layout (the flag names the installer's `switchboard.secret`), or to a
    /// menu bar process given no switchboard flags. Any other explicit flags win, and a
    /// headless process with no flags never dials from saved files.
    public static func savedFilesApply(flagSecretFile: URL?, menuBar: Bool, store: SwitchboardConfigStore) -> Bool {
        guard let flagSecretFile else { return menuBar }
        return flagSecretFile.standardizedFileURL == store.secretFile.standardizedFileURL
    }

    /// The config a process dials with, and why. `flagsGiven` says whether any switchboard flag was passed.
    /// `unsealed` is set when the saved files carry a digest marker that cannot be verified (either the
    /// seal does not match or the Keychain seal key is unavailable), so they are not dialled. Always
    /// surfaces a recognizable re-save prompt regardless of whether the unsealed values match `flags`.
    public static func resolve(saved: SwitchboardConfig?, flags: SwitchboardConfig?,
                               flagsGiven: Bool, unsealed: SwitchboardConfigStore.Unsealed? = nil) -> SwitchboardStartup {
        let unsealedWarning = unsealed.map { u in
            switch u.reason {
            case .sealMismatch:
                return "switchboard: saved switchboard files were changed outside the menu bar and are ignored; Configure… in the menu bar saves them again"
            case .keyUnavailable:
                return "switchboard: could not read the Keychain seal key for saved switchboard files, so they are ignored; Configure… in the menu bar saves them again"
            }
        }
        if let saved {
            // Warn only when the saved URL or profile differs from the flags. An installer re-run that
            // writes the same values, or a flagged secret file that is unreadable, is reported as before.
            let overrides = flags.map { saved.url != $0.url || saved.profile != $0.profile } ?? flagsGiven
            let warning = flagsGiven && overrides
                ? "switchboard: saved switchboard files override the launch flags for this run; the LaunchAgent flags are not used"
                : nil
            return SwitchboardStartup(mode: .saved, config: saved, warning: warning)
        }
        if let flags {
            return SwitchboardStartup(mode: .flags, config: flags, warning: unsealedWarning)
        }
        if flagsGiven {
            let disabled = "switchboard disabled: the flagged secret file is unreadable and no config is saved; the menu bar can configure it, or re-run the installer to clear the LaunchAgent flags"
            return SwitchboardStartup(mode: .disabled, config: nil,
                                      warning: [unsealedWarning, disabled].compactMap { $0 }.joined(separator: " "))
        }
        return SwitchboardStartup(mode: .none, config: nil, warning: unsealedWarning)
    }
}

/// Storage for the 256-bit HMAC key that seals `switchboard.menu-digest`.
public protocol MenuSealKeyStore: Sendable {
    /// Returns the 256-bit HMAC key if present and readable, or `nil` when missing,
    /// unreadable (e.g. Keychain ACL denied), or malformed. Never prompts for UI.
    func readKey() -> Data?

    /// Returns the existing 256-bit HMAC key if readable, or creates, persists, and
    /// returns a fresh 256-bit key. Throws `SwitchboardConfigStore.Failure` if the
    /// key cannot be persisted.
    func getOrCreateKey() throws -> Data
}

/// macOS Keychain-backed `MenuSealKeyStore`.
///
/// Stores a 256-bit random HMAC key as a `kSecClassGenericPassword` item under
/// service `"dev.openab.computer.switchboard-seal"`, account `"menu-seal-v1"`,
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. macOS Keychain binds the
/// item's ACL to the creating binary's code-signing identity (`dev.openab.computer` /
/// `TeamIdentifier=6LPQNY95AQ` for signed builds), so other local processes cannot
/// silently read the key. Reads pass a non-interactive `LAContext` so an ACL-denied
/// or locked-keychain read fails immediately rather than blocking on a modal prompt.
public struct KeychainMenuSealKeyStore: MenuSealKeyStore {
    public static let service = "dev.openab.computer.switchboard-seal"
    public static let account = "menu-seal-v1"
    public static let keyByteCount = 32

    public init() {}

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
    }

    private func nonInteractiveContext() -> LAContext {
        let ctx = LAContext()
        ctx.interactionNotAllowed = true
        return ctx
    }

    public func readKey() -> Data? {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecUseAuthenticationContext as String] = nonInteractiveContext()
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess,
              let data = out as? Data,
              data.count == Self.keyByteCount else {
            return nil
        }
        return data
    }

    public func getOrCreateKey() throws -> Data {
        if let existing = readKey() {
            return existing
        }
        let fresh = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        // Remove any stale, corrupt, or differently-signed item before adding.
        SecItemDelete(baseQuery() as CFDictionary)
        var add = baseQuery()
        add[kSecValueData as String] = fresh
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        add[kSecAttrLabel as String] = "oab-computer switchboard menu seal key"
        add[kSecUseAuthenticationContext as String] = nonInteractiveContext()
        let addStatus = SecItemAdd(add as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return fresh
        }
        if addStatus == errSecDuplicateItem {
            var updateQuery = baseQuery()
            updateQuery[kSecUseAuthenticationContext as String] = nonInteractiveContext()
            let updateStatus = SecItemUpdate(updateQuery as CFDictionary,
                                             [kSecValueData as String: fresh] as CFDictionary)
            if updateStatus == errSecSuccess {
                return fresh
            }
            throw SwitchboardConfigStore.Failure.sealKeyUnavailable(
                "Keychain update failed (OSStatus \(updateStatus))")
        }
        throw SwitchboardConfigStore.Failure.sealKeyUnavailable(
            "Keychain add failed (OSStatus \(addStatus))")
    }
}

/// In-memory `MenuSealKeyStore` for deterministic unit tests without touching the macOS Keychain.
public final class InMemoryMenuSealKeyStore: MenuSealKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Data?
    public var failRead: Bool
    public var failWrite: Bool

    public init(key: Data? = nil, failRead: Bool = false, failWrite: Bool = false) {
        self.key = key
        self.failRead = failRead
        self.failWrite = failWrite
    }

    public func readKey() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard !failRead, let key, key.count == KeychainMenuSealKeyStore.keyByteCount else { return nil }
        return key
    }

    public func getOrCreateKey() throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        if !failRead, let key, key.count == KeychainMenuSealKeyStore.keyByteCount {
            return key
        }
        if failWrite {
            throw SwitchboardConfigStore.Failure.sealKeyUnavailable("simulated key store write failure")
        }
        let fresh = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        self.key = fresh
        return fresh
    }
}

/// The one reader and writer of the switchboard files that
/// `scripts/install-prebuilt.sh` also reads: `switchboard.url`, `switchboard.secret`
/// and `switchboard.profile`. `switchboard.secure-set-value` belongs to the installer
/// and is never written here.
///
/// Writes validate every field before the first file changes. Each file is written
/// to a `.tmp` sibling, moved into place, then set to mode 600. The store does not log.
public struct SwitchboardConfigStore: Sendable {
    public enum SecretState: Equatable, Sendable { case set, notSet }

    /// What the menu's Configure dialog submits.
    public struct Edit: Equatable, Sendable {
        public var url: String
        /// nil or blank keeps the saved secret. Never shown back.
        public var newSecret: String?
        public var profile: ToolProfile
        /// Must be true to save `owner`: the shell-equivalent confirmation.
        public var ownerConfirmed: Bool

        public init(url: String, newSecret: String?, profile: ToolProfile, ownerConfirmed: Bool) {
            self.url = url; self.newSecret = newSecret; self.profile = profile; self.ownerConfirmed = ownerConfirmed
        }
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case url(Switchboard.ConfigError)
        case secretRequired
        case ownerNeedsConfirmation
        case forgetNeedsConfirmation
        case notManaged
        case sealKeyUnavailable(String)
        case io(String)

        public var description: String {
            switch self {
            case .url(let e): return e.description
            case .secretRequired: return "no secret is saved; enter the switchboard secret"
            case .ownerNeedsConfirmation: return "owner is shell-equivalent; confirm it before saving"
            case .forgetNeedsConfirmation: return "forgetting the switchboard needs confirmation"
            case .notManaged: return "this process dials from its launch flags; the saved switchboard files are not used here"
            case .sealKeyUnavailable(let s): return "could not access the switchboard menu seal key in Keychain: \(s)"
            case .io(let s): return "could not write the switchboard files: \(s)"
            }
        }
    }

    /// `~/.config/oab-computer`, the directory the installer reads.
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/oab-computer")
    }

    public let directory: URL
    public let keyStore: any MenuSealKeyStore

    public init(directory: URL = SwitchboardConfigStore.defaultDirectory,
                keyStore: any MenuSealKeyStore = KeychainMenuSealKeyStore()) {
        self.directory = directory
        self.keyStore = keyStore
    }

    public var urlFile: URL { directory.appendingPathComponent("switchboard.url") }
    public var secretFile: URL { directory.appendingPathComponent("switchboard.secret") }
    public var profileFile: URL { directory.appendingPathComponent("switchboard.profile") }
    /// Written by `save` after the three files, holding a keyed `hmac-sha256-v1:<hex>` seal of
    /// the URL and profile. `inspect` trusts the URL and profile only while the seal key is
    /// readable and the seal verifies, so a hand edit, a forged unkeyed digest, or a missing/
    /// ACL-denied key is treated as unsealed until the menu bar saves again. The secret is left
    /// out on purpose: rotating it by hand is documented and must not drop the saved config.
    /// The installer never reads it.
    public var markerFile: URL { directory.appendingPathComponent("switchboard.menu-digest") }

    /// The unsealed URL and profile as the files now read, plus why the seal did not verify.
    public struct Unsealed: Equatable, Sendable {
        public enum Reason: Equatable, Sendable {
            /// `switchboard.menu-digest` does not match the saved files (edited externally, forged, or legacy unkeyed).
            case sealMismatch
            /// The Keychain seal key is missing, unreadable (e.g. ACL denied), or malformed.
            case keyUnavailable
        }

        public let url: String?
        public let profile: String?
        public let reason: Reason

        public init(url: String?, profile: String?, reason: Reason = .sealMismatch) {
            self.url = url
            self.profile = profile
            self.reason = reason
        }
    }

    /// What the saved files hold. `unsealed` means a digest marker exists and does not match the
    /// URL and profile, so the files were changed outside the menu bar and are not dialled.
    public enum Loaded: Equatable, Sendable {
        case saved(SwitchboardConfig)
        case absent
        case unsealed(Unsealed)

        public var config: SwitchboardConfig? {
            if case .saved(let c) = self { return c }
            return nil
        }
        public var unsealed: Unsealed? {
            if case .unsealed(let u) = self { return u }
            return nil
        }
        public var isUnsealed: Bool { unsealed != nil }
    }

    public func inspect() -> Loaded {
        // No marker: the files were written by hand or by the installer, not saved by the menu. They
        // are not trusted here, and the launch flags carry the installer's values, so nothing is reported.
        guard let marker = firstLine(markerFile) else { return .absent }
        // The seal is checked before the URL is parsed or the secret read, so a malformed hand edit,
        // a legacy unkeyed digest, or an unavailable seal key is reported as unsealed rather than
        // silently ignored or downgraded.
        let urlText = firstLine(urlFile)
        let profileText = firstLine(profileFile)
        guard let key = keyStore.readKey() else {
            return .unsealed(Unsealed(url: urlText, profile: profileText, reason: .keyUnavailable))
        }
        guard Self.verifySeal(marker, url: urlText ?? "", profile: profileText ?? "", key: key) else {
            return .unsealed(Unsealed(url: urlText, profile: profileText, reason: .sealMismatch))
        }
        guard let text = urlText, let url = try? Switchboard.validate(text),
              let secret = readSecret() else { return .absent }
        let p = savedProfile()
        return .saved(SwitchboardConfig(url: url, secret: secret, profile: p.profile,
                                        requestedProfile: p.requested, profileWarning: p.warning))
    }

    /// The saved config, or nil unless `inspect` returns `.saved`.
    public func load() -> SwitchboardConfig? {
        inspect().config
    }

    public func secretState() -> SecretState {
        readSecret() == nil ? .notSet : .set
    }

    /// Validate the whole edit, then write. Nothing is written when any check fails.
    public func save(_ edit: Edit) throws {
        let urlText = edit.url.trimmingCharacters(in: .whitespacesAndNewlines)
        do { _ = try Switchboard.validate(urlText) } catch let e as Switchboard.ConfigError {
            throw Failure.url(e)
        }
        if ProfileChoice.needsConfirmation(edit.profile) && !edit.ownerConfirmed {
            throw Failure.ownerNeedsConfirmation
        }
        let typed = edit.newSecret?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let secret: String
        if !typed.isEmpty {
            secret = typed
        } else if let saved = readSecret() {
            secret = saved
        } else {
            throw Failure.secretRequired
        }

        let key = try keyStore.getOrCreateKey()
        do {
            try ensureDirectory()
            // The secret goes first and the URL last, so a URL file exists only once
            // the other two are in place. The marker comes after all three.
            try writeSecure(secret, to: secretFile)
            try writeSecure(edit.profile.rawValue, to: profileFile)
            try writeSecure(urlText, to: urlFile)
            try writeMarker(key: key)
        } catch let f as Failure {
            throw f
        } catch {
            throw Failure.io(error.localizedDescription)
        }
    }

    /// Remove the URL, secret, profile and marker files. The installer's secure-set-value file
    /// stays. The LaunchAgent plist still has the flags until the installer is re-run.
    /// Refused unless the caller confirms, so a stray call cannot delete the config.
    public func forget(confirmed: Bool) throws {
        guard confirmed else { throw Failure.forgetNeedsConfirmation }
        for file in [urlFile, secretFile, profileFile, markerFile] where FileManager.default.fileExists(atPath: file.path) {
            do { try FileManager.default.removeItem(at: file) } catch {
                throw Failure.io(error.localizedDescription)
            }
        }
    }

    /// Record that the three files were written by `save`, so `load` trusts them. Internal:
    /// tests use it to seal files they wrote by hand.
    func writeMarker() throws {
        try writeMarker(key: try keyStore.getOrCreateKey())
    }

    private func writeMarker(key: Data) throws {
        let url = firstLine(urlFile) ?? ""
        let profile = firstLine(profileFile) ?? ""
        try writeSecure(Self.seal(url: url, profile: profile, key: key), to: markerFile)
    }

    static let sealPrefix = "hmac-sha256-v1:"

    static func seal(url: String, profile: String, key: Data) -> String {
        let input = "url=\(url)\nprofile=\(profile)\n"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(input.utf8), using: SymmetricKey(data: key))
        let hex = mac.map { String(format: "%02x", $0) }.joined()
        return sealPrefix + hex
    }

    static func verifySeal(_ marker: String, url: String, profile: String, key: Data) -> Bool {
        guard marker.hasPrefix(sealPrefix) else { return false }
        let hex = marker.dropFirst(sealPrefix.count)
        guard hex.count == 64, let tag = decodeHex(hex) else { return false }
        let input = "url=\(url)\nprofile=\(profile)\n"
        return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: Data(input.utf8),
                                                      using: SymmetricKey(data: key))
    }

    private static func decodeHex(_ hex: Substring) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data()
        out.reserveCapacity(hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let next = hex.index(i, offsetBy: 2)
            guard let byte = UInt8(hex[i..<next], radix: 16) else { return nil }
            out.append(byte)
            i = next
        }
        return out
    }

    // MARK: helpers

    private func readSecret() -> String? {
        guard let text = try? String(contentsOf: secretFile, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func savedProfile() -> (profile: ToolProfile, requested: String, warning: String?) {
        guard let name = firstLine(profileFile) else {
            return (ToolProfile.defaultProfile, ToolProfile.defaultProfile.rawValue, nil)
        }
        // `desktop` resolves to observe with the retired warning, as the installer and the flag do.
        // An unrecognised name also serves observe (the least privilege), and says so.
        guard let r = ToolProfile.resolve(requested: name) else {
            return (ToolProfile.defaultProfile, name,
                    "switchboard.profile says '\(name)', which is not a profile; serving observe. Write observe or owner.")
        }
        return (r.profile, r.requested, r.warning)
    }

    private func firstLine(_ file: URL) -> String? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let line = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func ensureDirectory() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        // createDirectory does not change the mode of a directory that already exists.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func writeSecure(_ text: String, to file: URL) throws {
        let fm = FileManager.default
        let tmp = file.appendingPathExtension("tmp")
        try? fm.removeItem(at: tmp)
        // O_EXCL at 0600: the secret is never on disk at a wider mode, even briefly.
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw Failure.io("cannot create \(tmp.lastPathComponent)") }
        let data = Data((text + "\n").utf8)
        let written = data.withUnsafeBytes { buf in write(fd, buf.baseAddress, buf.count) == buf.count }
        close(fd)
        guard written else {
            try? fm.removeItem(at: tmp)
            throw Failure.io("cannot write \(tmp.lastPathComponent)")
        }
        if fm.fileExists(atPath: file.path) {
            _ = try fm.replaceItemAt(file, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: file)
        }
        // replaceItemAt may keep the old file's mode, so set it on the final file explicitly.
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
