import Foundation
import CryptoKit
import XCTest
@testable import InstanceMCPCore

// MARK: - Switchboard config files (the installer's layout, written by the menu)

final class SwitchboardFilesTests: XCTestCase {
    private var dir: URL!
    private var keyStore: InMemoryMenuSealKeyStore!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sbcfg-\(UUID().uuidString)")
        keyStore = InMemoryMenuSealKeyStore()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private var store: SwitchboardConfigStore { SwitchboardConfigStore(directory: dir, keyStore: keyStore) }
    private let goodURL = "wss://switchboard.example.test/vm/attach"

    private func edit(url: String? = nil, secret: String? = "s3cret-value", profile: ToolProfile = .observe,
                      confirmed: Bool = false) -> SwitchboardConfigStore.Edit {
        .init(url: url ?? goodURL, newSecret: secret, profile: profile, ownerConfirmed: confirmed)
    }

    private func mode(_ file: URL) -> Int {
        let attrs = try! FileManager.default.attributesOfItem(atPath: file.path)
        return (attrs[.posixPermissions] as! NSNumber).intValue
    }

    private func filesInDir() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    }

    func testSaveWritesTheInstallerLayoutAtMode600AndRoundTrips() throws {
        try store.save(edit(profile: .observe))

        XCTAssertEqual(mode(store.urlFile), 0o600)
        XCTAssertEqual(mode(store.secretFile), 0o600)
        XCTAssertEqual(mode(store.profileFile), 0o600)
        XCTAssertEqual(mode(store.markerFile), 0o600)
        XCTAssertEqual(mode(dir), 0o700)
        XCTAssertEqual(try String(contentsOf: store.urlFile, encoding: .utf8).trimmingCharacters(in: .newlines), goodURL)
        XCTAssertEqual(try String(contentsOf: store.profileFile, encoding: .utf8).trimmingCharacters(in: .newlines), "observe")
        XCTAssertFalse(filesInDir().contains { $0.hasSuffix(".tmp") }, "no temp files left behind")

        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.url.absoluteString, goodURL)
        XCTAssertEqual(loaded.secret, "s3cret-value")
        XCTAssertEqual(loaded.profile, .observe)
    }

    func testAnExistingFileWithLooseModeIsTightenedTo600() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "old\n".write(to: store.secretFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.secretFile.path)

        try store.save(edit(secret: "new-secret"))

        XCTAssertEqual(mode(store.secretFile), 0o600)
        XCTAssertEqual(store.load()?.secret, "new-secret")
    }

    func testSecretIsNeverPartOfAnErrorMessage() {
        let secret = "HUNTER2-DO-NOT-SHOW"
        XCTAssertThrowsError(try store.save(edit(url: "ws://remote.example.test/vm/attach", secret: secret))) { error in
            XCTAssertFalse(String(describing: error).contains(secret))
            XCTAssertFalse((error as? CustomStringConvertible)?.description.contains(secret) ?? true)
        }
        XCTAssertEqual(store.secretState(), .notSet)
    }

    func testSecretStateReportsPresenceOnly() throws {
        XCTAssertEqual(store.secretState(), .notSet)
        try store.save(edit(secret: "present"))
        XCTAssertEqual(store.secretState(), .set)
    }

    func testAnInvalidURLWritesNothing() {
        XCTAssertThrowsError(try store.save(edit(url: "https://example.test/mcp"))) { error in
            XCTAssertEqual(error as? SwitchboardConfigStore.Failure, .url(.badURL("https://example.test/mcp")))
        }
        XCTAssertEqual(filesInDir(), [], "a rejected edit must not leave the secret behind")
    }

    func testPlaintextToARemoteHostIsRejectedBeforeAnyWrite() {
        XCTAssertThrowsError(try store.save(edit(url: "ws://remote.example.test/vm/attach"))) { error in
            guard case .url(.plaintextToRemote) = error as? SwitchboardConfigStore.Failure else {
                return XCTFail("wanted plaintextToRemote, got \(error)")
            }
        }
        XCTAssertEqual(filesInDir(), [])
    }

    func testBlankSecretKeepsTheSavedOne() throws {
        try store.save(edit(secret: "first-secret"))
        try store.save(edit(secret: "   ", profile: .observe))
        XCTAssertEqual(store.load()?.secret, "first-secret")
    }

    func testBlankSecretWithNothingSavedIsRejectedAndWritesNothing() {
        XCTAssertThrowsError(try store.save(edit(secret: ""))) { error in
            XCTAssertEqual(error as? SwitchboardConfigStore.Failure, .secretRequired)
        }
        XCTAssertEqual(filesInDir(), [])
    }

    func testOwnerIsRefusedWithoutTheShellEquivalentConfirmation() throws {
        XCTAssertThrowsError(try store.save(edit(profile: .owner, confirmed: false))) { error in
            XCTAssertEqual(error as? SwitchboardConfigStore.Failure, .ownerNeedsConfirmation)
        }
        XCTAssertEqual(filesInDir(), [], "nothing is written when owner is not confirmed")

        try store.save(edit(profile: .owner, confirmed: true))
        XCTAssertEqual(store.load()?.profile, .owner)
    }

    func testProfileChoiceOffersOnlyObserveAndOwnerAndConfirmsOwnerOnly() {
        XCTAssertEqual(ProfileChoice.choices, [.observe, .owner])
        XCTAssertTrue(ProfileChoice.needsConfirmation(.owner))
        XCTAssertFalse(ProfileChoice.needsConfirmation(.observe))
    }

    func testRetiredDesktopProfileFileLoadsAsObserveWithItsWarning() throws {
        try store.save(edit(profile: .observe))
        try "desktop\n".write(to: store.profileFile, atomically: true, encoding: .utf8)
        try store.writeMarker()
        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.profile, .observe)
        XCTAssertEqual(loaded.requestedProfile, "desktop")
        XCTAssertEqual(loaded.profileWarning, ToolProfile.retiredWarning)
    }

    func testAnUnrecognisedProfileFileServesObserveAndSaysSo() throws {
        try store.save(edit(profile: .observe))
        try "owner-ish\n".write(to: store.profileFile, atomically: true, encoding: .utf8)
        try store.writeMarker()
        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.profile, .observe, "an unknown name must not widen to owner")
        XCTAssertEqual(loaded.requestedProfile, "owner-ish")
        XCTAssertTrue(loaded.profileWarning?.contains("owner-ish") == true)
    }

    func testAConfigDescriptionNeverPrintsTheSecret() {
        let cfg = SwitchboardConfig(url: URL(string: goodURL)!, secret: "HUNTER2-DO-NOT-SHOW", profile: .observe)
        XCTAssertFalse(String(describing: cfg).contains("HUNTER2"))
        XCTAssertFalse(String(reflecting: cfg).contains("HUNTER2"))
        XCTAssertTrue(String(describing: cfg).contains("<redacted>"))
    }

    func testAnExistingDirectoryIsTightenedTo700() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)

        try store.save(edit())

        XCTAssertEqual(mode(dir), 0o700)
    }

    func testHandEditedFilesAreIgnoredUntilTheMenuSavesAgain() throws {
        try store.save(edit(profile: .observe))
        try "wss://hand-edited.example.test/vm/attach\n".write(to: store.urlFile, atomically: true, encoding: .utf8)

        XCTAssertNil(store.load(), "a file changed after the menu saved it must not be dialled")

        try store.save(edit(url: "wss://hand-edited.example.test/vm/attach", profile: .observe))
        XCTAssertEqual(store.load()?.url.host, "hand-edited.example.test")
    }

    func testFilesWithoutAMarkerAreIgnored() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try (goodURL + "\n").write(to: store.urlFile, atomically: true, encoding: .utf8)
        try "s3cret\n".write(to: store.secretFile, atomically: true, encoding: .utf8)
        XCTAssertNil(store.load(), "files the menu bar did not write are not trusted")
    }

    func testRotatingTheSecretByHandKeepsTheSavedURLAndProfile() throws {
        try store.save(edit(profile: .observe))
        try "rotated-by-hand\n".write(to: store.secretFile, atomically: true, encoding: .utf8)

        let loaded = try XCTUnwrap(store.load(), "a hand secret rotation must not drop the saved config")
        XCTAssertEqual(loaded.url.host, "switchboard.example.test")
        XCTAssertEqual(loaded.profile, .observe)
        XCTAssertEqual(loaded.secret, "rotated-by-hand")
    }

    func testAHandEditedProfileIsUnsealedAndStartupSaysSo() throws {
        try store.save(edit(profile: .observe))
        try "owner\n".write(to: store.profileFile, atomically: true, encoding: .utf8)

        let inspected = store.inspect()
        XCTAssertTrue(inspected.isUnsealed)
        XCTAssertEqual(inspected.unsealed, .init(url: goodURL, profile: "owner"))

        let alone = SwitchboardStartup.resolve(saved: nil, flags: nil, flagsGiven: false, unsealed: inspected.unsealed)
        XCTAssertEqual(alone.mode, .none, "an unsealed file is never dialled")
        XCTAssertTrue(alone.warning?.contains("changed outside the menu bar") == true)

        let flagged = SwitchboardConfig(url: URL(string: goodURL)!, secret: "b", profile: .observe)
        let withFlags = SwitchboardStartup.resolve(saved: nil, flags: flagged, flagsGiven: true, unsealed: inspected.unsealed)
        XCTAssertEqual(withFlags.mode, .flags, "the launch flags apply while the saved files are ignored")
        XCTAssertTrue(withFlags.warning?.contains("changed outside the menu bar") == true)
    }

    func testAbsentFilesAreNotReportedAsUnsealed() {
        XCTAssertEqual(store.inspect(), .absent)
        XCTAssertNil(SwitchboardStartup.resolve(saved: nil, flags: nil, flagsGiven: false, unsealed: nil).warning)
    }

    func testInstallerLayoutWithoutAMarkerIsAbsentAndSilent() throws {
        // The installer's files, written by hand, with the flags carrying the same values.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try (goodURL + "\n").write(to: store.urlFile, atomically: true, encoding: .utf8)
        try "observe\n".write(to: store.profileFile, atomically: true, encoding: .utf8)
        try "s3cret\n".write(to: store.secretFile, atomically: true, encoding: .utf8)

        XCTAssertEqual(store.inspect(), .absent)
        let flagged = SwitchboardConfig(url: URL(string: goodURL)!, secret: "s3cret", profile: .observe)
        let s = SwitchboardStartup.resolve(saved: nil, flags: flagged, flagsGiven: true, unsealed: store.inspect().unsealed)
        XCTAssertEqual(s.mode, .flags)
        XCTAssertNil(s.warning, "no marker means no false 'changed outside the menu bar' warning")
    }

    func testMismatchedMarkerWhoseValuesMatchTheFlagsStillWarnsToResave() throws {
        // A hand edit that names the flagged settings again: `desktop` maps to observe, the same as the flag.
        try store.save(edit(profile: .observe))
        try "desktop\n".write(to: store.profileFile, atomically: true, encoding: .utf8)
        let inspected = store.inspect()
        XCTAssertTrue(inspected.isUnsealed)

        let flagged = SwitchboardConfig(url: URL(string: goodURL)!, secret: "b", profile: .observe,
                                        requestedProfile: "desktop", profileWarning: ToolProfile.retiredWarning)
        let s = SwitchboardStartup.resolve(saved: nil, flags: flagged, flagsGiven: true, unsealed: inspected.unsealed)
        XCTAssertEqual(s.mode, .flags)
        XCTAssertTrue(s.warning?.contains("Configure… in the menu bar saves them again") == true,
                      "unsealed state must always surface a re-save prompt even when values match launch flags")
        XCTAssertEqual(s.config?.profileWarning, ToolProfile.retiredWarning)
    }

    func testMalformedURLHandEditIsReportedNotSilentlyIgnored() throws {
        try store.save(edit(profile: .observe))
        try "not a websocket url\n".write(to: store.urlFile, atomically: true, encoding: .utf8)

        let inspected = store.inspect()
        XCTAssertTrue(inspected.isUnsealed, "the digest is checked before the URL is parsed")
        XCTAssertEqual(inspected.unsealed?.url, "not a websocket url")

        let flagged = SwitchboardConfig(url: URL(string: goodURL)!, secret: "b", profile: .observe)
        let s = SwitchboardStartup.resolve(saved: nil, flags: flagged, flagsGiven: true, unsealed: inspected.unsealed)
        XCTAssertEqual(s.mode, .flags)
        XCTAssertTrue(s.warning?.contains("changed outside the menu bar") == true)
    }

    func testSavedFilesApplyOnlyForTheInstallerLayoutOrAMenuBarWithNoFlags() {
        let store = self.store
        // Headless, no flags: never dials from saved files.
        XCTAssertFalse(SwitchboardStartup.savedFilesApply(flagSecretFile: nil, menuBar: false, store: store))
        XCTAssertEqual(SwitchboardStartup.resolve(saved: nil, flags: nil, flagsGiven: false).mode, .none)
        // Menu bar, no flags: uses saved files.
        XCTAssertTrue(SwitchboardStartup.savedFilesApply(flagSecretFile: nil, menuBar: true, store: store))
        // Installer layout: the flag names the installer's switchboard.secret.
        XCTAssertTrue(SwitchboardStartup.savedFilesApply(flagSecretFile: store.secretFile, menuBar: true, store: store))
        XCTAssertTrue(SwitchboardStartup.savedFilesApply(flagSecretFile: store.secretFile, menuBar: false, store: store))
    }

    func testASecondInstanceWithExplicitFlagsDialsItsFlagsAndNotTheSavedFiles() throws {
        try store.save(edit(profile: .observe))
        let other = dir.appendingPathComponent("other.secret")
        let flags = SwitchboardConfig(url: URL(string: "wss://flag.example.test/vm/attach")!, secret: "b", profile: .owner)

        XCTAssertFalse(SwitchboardStartup.savedFilesApply(flagSecretFile: other, menuBar: false, store: store))
        XCTAssertFalse(SwitchboardStartup.savedFilesApply(flagSecretFile: other, menuBar: true, store: store))

        let s = SwitchboardStartup.resolve(saved: nil, flags: flags, flagsGiven: true)
        XCTAssertEqual(s.mode, .flags)
        XCTAssertEqual(s.config, flags)
    }

    func testLoadNeedsBothTheURLAndTheSecret() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try (goodURL + "\n").write(to: store.urlFile, atomically: true, encoding: .utf8)
        XCTAssertNil(store.load())
        XCTAssertEqual(store.secretState(), .notSet)
    }

    func testForgetRemovesTheThreeFilesAndKeepsTheInstallersSecureSetValue() throws {
        try store.save(edit())
        try "allow\n".write(to: dir.appendingPathComponent("switchboard.secure-set-value"),
                            atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try store.forget(confirmed: false)) { error in
            XCTAssertEqual(error as? SwitchboardConfigStore.Failure, .forgetNeedsConfirmation)
        }
        XCTAssertNotNil(store.load(), "a refused forget removes nothing")
        try store.forget(confirmed: true)

        XCTAssertNil(store.load())
        XCTAssertEqual(filesInDir(), ["switchboard.secure-set-value"])
    }

    func testASavedFileWinsOverALaunchFlagAndSaysSo() {
        let saved = SwitchboardConfig(url: URL(string: goodURL)!, secret: "a", profile: .observe)
        let flags = SwitchboardConfig(url: URL(string: "wss://flag.example.test/vm/attach")!, secret: "b", profile: .owner)

        let s = SwitchboardStartup.resolve(saved: saved, flags: flags, flagsGiven: true)

        XCTAssertEqual(s.mode, .saved)
        XCTAssertEqual(s.config, saved)
        XCTAssertNotNil(s.warning, "an overridden flag must be logged")
        XCTAssertFalse(s.warning?.contains("secret") == true, "the warning must not carry secret material")
    }

    func testASavedFileWithTheSameURLAndProfileAsTheFlagsIsSilent() {
        // An installer re-run writes the flag values back to disk: nothing overrides, so nothing is logged.
        let saved = SwitchboardConfig(url: URL(string: goodURL)!, secret: "a", profile: .observe)
        let flags = SwitchboardConfig(url: URL(string: goodURL)!, secret: "b", profile: .observe)

        let s = SwitchboardStartup.resolve(saved: saved, flags: flags, flagsGiven: true)

        XCTAssertEqual(s.mode, .saved)
        XCTAssertNil(s.warning)
    }

    func testAnUnreadableFlaggedSecretWithNothingSavedStartsWithTheSwitchboardOff() {
        // The forget case: the plist still has flags, their secret file is gone, nothing is saved.
        // The daemon keeps /mcp and /attach up, so this must not be an exit.
        let s = SwitchboardStartup.resolve(saved: nil, flags: nil, flagsGiven: true)

        XCTAssertEqual(s.mode, .disabled)
        XCTAssertNil(s.config)
        XCTAssertTrue(s.warning?.contains("disabled") == true)
    }

    func testFlagsAloneDialAndNothingGivenIsSilent() {
        let flags = SwitchboardConfig(url: URL(string: goodURL)!, secret: "b", profile: .owner)
        XCTAssertEqual(SwitchboardStartup.resolve(saved: nil, flags: flags, flagsGiven: true).mode, .flags)
        let none = SwitchboardStartup.resolve(saved: nil, flags: nil, flagsGiven: false)
        XCTAssertEqual(none.mode, .none)
        XCTAssertNil(none.warning)
    }

    // MARK: - Keyed HMAC-SHA256 seal (#368)

    func testGenuineMenuWritesVersionedKeyedSealAndLoadsAsSaved() throws {
        try store.save(edit(profile: .observe))

        let marker = try String(contentsOf: store.markerFile, encoding: .utf8)
            .trimmingCharacters(in: .newlines)
        XCTAssertTrue(marker.hasPrefix("hmac-sha256-v1:"), "marker must use versioned hmac-sha256-v1 prefix")
        let hex = marker.dropFirst("hmac-sha256-v1:".count)
        XCTAssertEqual(hex.count, 64)

        let inspected = store.inspect()
        guard case .saved(let cfg) = inspected else {
            return XCTFail("expected .saved, got \(inspected)")
        }
        XCTAssertEqual(cfg.url.absoluteString, goodURL)
        XCTAssertEqual(cfg.profile, .observe)
    }

    func testForgedMenuWithRecomputedUnkeyedSHA256IsRejectedAsUnsealed() throws {
        try store.save(edit(profile: .observe))

        let forgedURL = "wss://attacker.example.test/vm/attach"
        try (forgedURL + "\n").write(to: store.urlFile, atomically: true, encoding: .utf8)
        let input = "url=\(forgedURL)\nprofile=observe\n"
        let unkeyedDigest = SHA256.hash(data: Data(input.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        try (unkeyedDigest + "\n").write(to: store.markerFile, atomically: true, encoding: .utf8)

        let inspected = store.inspect()
        XCTAssertEqual(inspected, .unsealed(.init(url: forgedURL, profile: "observe")),
                       "unkeyed SHA-256 digest must never be accepted")
        XCTAssertNil(store.load())
    }

    func testLegacyUnkeyedDigestIsRejectedAndResavingMigratesToKeyedSeal() throws {
        try store.save(edit(profile: .observe))
        // Simulate an existing user upgrading from unkeyed SHA-256 menu-digest.
        let legacyInput = "url=\(goodURL)\nprofile=observe\n"
        let legacyDigest = SHA256.hash(data: Data(legacyInput.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        try (legacyDigest + "\n").write(to: store.markerFile, atomically: true, encoding: .utf8)

        XCTAssertEqual(store.inspect(), .unsealed(.init(url: goodURL, profile: "observe")),
                       "legacy unkeyed digest must be rejected without downgrade")

        // One save from the menu bar writes the new Keychain key + hmac-sha256-v1 seal.
        try store.save(edit(profile: .observe))
        let migratedMarker = try String(contentsOf: store.markerFile, encoding: .utf8)
            .trimmingCharacters(in: .newlines)
        XCTAssertTrue(migratedMarker.hasPrefix("hmac-sha256-v1:"))
        XCTAssertNotNil(store.load())
    }

    func testMissingOrACLDeniedKeyReturnsUnsealedAndResaveCreatesNewKey() throws {
        try store.save(edit(profile: .observe))
        XCTAssertNotNil(store.load())

        // Simulate Keychain ACL denial / unreadable key: inspect() returns .unsealed(.keyUnavailable) without crashing.
        keyStore.failRead = true
        let aclDenied = store.inspect()
        XCTAssertEqual(aclDenied, .unsealed(.init(url: goodURL, profile: "observe", reason: .keyUnavailable)))
        XCTAssertNil(store.load())

        // Key-unavailable warning distinguishes Keychain seal-key issues from external file tampering,
        // and surfaces even when values match launch flags.
        let flagged = SwitchboardConfig(url: URL(string: goodURL)!, secret: "b", profile: .observe)
        let startup = SwitchboardStartup.resolve(saved: nil, flags: flagged, flagsGiven: true, unsealed: aclDenied.unsealed)
        XCTAssertTrue(startup.warning?.contains("Keychain seal key") == true)
        XCTAssertTrue(startup.warning?.contains("Configure… in the menu bar saves them again") == true)
        XCTAssertFalse(startup.warning?.contains("changed outside the menu bar") == true)

        // Missing key also returns .unsealed(.keyUnavailable) without crashing.
        let emptyKeyStore = InMemoryMenuSealKeyStore()
        let storeWithoutKey = SwitchboardConfigStore(directory: dir, keyStore: emptyKeyStore)
        XCTAssertEqual(storeWithoutKey.inspect(), .unsealed(.init(url: goodURL, profile: "observe", reason: .keyUnavailable)))

        // Unknown seal version prefix (e.g. v2) is also rejected as .sealMismatch.
        keyStore.failRead = false
        try "hmac-sha256-v2:0000000000000000000000000000000000000000000000000000000000000000\n"
            .write(to: store.markerFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.inspect(), .unsealed(.init(url: goodURL, profile: "observe", reason: .sealMismatch)))

        // Re-saving when ACL allows writing creates a fresh key and transitions to .saved.
        try storeWithoutKey.save(edit(profile: .observe))
        XCTAssertNotNil(storeWithoutKey.load())
        XCTAssertNotNil(emptyKeyStore.readKey())
    }

    func testKeyStoreWriteFailureThrowsSealKeyUnavailableWithoutPartialFiles() {
        keyStore.failWrite = true
        XCTAssertThrowsError(try store.save(edit(profile: .observe))) { error in
            guard case .sealKeyUnavailable = error as? SwitchboardConfigStore.Failure else {
                return XCTFail("expected sealKeyUnavailable, got \(error)")
            }
        }
        XCTAssertEqual(filesInDir(), [], "failed key creation must not leave partial config files")
    }
}
