import AppKit
import Foundation
import XCTest
@testable import InstanceMCPCore
@testable import oab_computer

final class UpgradeMigrationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oab-upgrade-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testStatePathsMigrationNotesURLRespectsStateDirAndHome() {
        XCTAssertEqual(
            StatePaths.migrationNotesURL(stateDirectory: "/var/state").path,
            "/var/state/migration-notes.json"
        )
        XCTAssertEqual(
            StatePaths.migrationNotesURL(stateDirectory: nil, home: "/Users/example").path,
            "/Users/example/Library/Application Support/oab-computer/migration-notes.json"
        )
    }

    func testMigrationNotesStoreIsNoOpWhenAbsentOrEmptyOrCorrupt() throws {
        let notesURL = tempDir.appendingPathComponent("migration-notes.json")
        let lock = NSLock()
        nonisolated(unsafe) var errors: [String] = []
        let store = MigrationNotesStore(url: notesURL, log: { msg in
            lock.lock(); errors.append(msg); lock.unlock()
        })

        XCTAssertNil(store.load())
        XCTAssertNil(store.pendingBundle())
        XCTAssertFalse(store.hasPendingNotes())
        XCTAssertFalse(store.hasNotes())
        XCTAssertNil(MigrationNotesPresentation.menuItemTitle(bundle: store.load()))

        // Empty notes array behaves as no-op.
        let empty = MigrationNotesBundle(
            version: "0.14.1",
            previousVersion: "0.14.0",
            generatedAt: "2026-12-10T00:00:00Z",
            pending: true,
            notes: []
        )
        try store.save(empty)
        XCTAssertNil(store.load())
        XCTAssertNil(store.pendingBundle())
        XCTAssertFalse(store.hasPendingNotes())

        // Corrupt JSON fails closed as no-op and logs.
        try Data("{not valid json".utf8).write(to: notesURL)
        XCTAssertNil(store.load())
        XCTAssertFalse(store.hasPendingNotes())
        lock.lock(); let recordedErrors = errors; lock.unlock()
        XCTAssertFalse(recordedErrors.isEmpty)
    }

    func testMigrationNotesStoreSaveAndDismissRoundTrip() throws {
        let notesURL = tempDir.appendingPathComponent("support/migration-notes.json")
        let store = MigrationNotesStore(url: notesURL)
        let bundle = MigrationNotesBundle(
            version: "0.14.1",
            previousVersion: "0.13.0",
            generatedAt: "2026-12-10T03:00:00Z",
            pending: true,
            notes: [
                MigrationNote(
                    id: "loopback-retired-direct-bind",
                    severity: .info,
                    title: "Direct-bind TLS (:8443) replaced loopback",
                    detail: "Clients should use https://host.tail.example.ts.net:8443/mcp."
                ),
                MigrationNote(
                    id: "tailscale-serve-8444-removed",
                    severity: .info,
                    title: "Removed retired tailscale serve :8444 mapping",
                    detail: "Removed stale :8444 -> http://127.0.0.1:8795."
                ),
            ]
        )
        try store.save(bundle)

        let attrs = try FileManager.default.attributesOfItem(atPath: notesURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertTrue(store.hasPendingNotes())
        XCTAssertEqual(
            MigrationNotesPresentation.menuItemTitle(bundle: store.load()),
            MigrationNotesPresentation.pendingMenuTitle
        )

        store.markDismissed()

        XCTAssertFalse(store.hasPendingNotes())
        XCTAssertNil(store.pendingBundle())
        XCTAssertTrue(store.hasNotes(), "dismissed notes stay readable from the menu bar")
        XCTAssertEqual(
            MigrationNotesPresentation.menuItemTitle(bundle: store.load()),
            MigrationNotesPresentation.menuTitle
        )
    }

    @MainActor
    func testMigrationNotesWindowControllerRendersDismissesAndReopens() throws {
        _ = NSApplication.shared
        let notesURL = tempDir.appendingPathComponent("gui/migration-notes.json")
        let store = MigrationNotesStore(url: notesURL)
        let bundle = MigrationNotesBundle(
            version: "0.14.1",
            previousVersion: "0.13.0",
            generatedAt: "2026-12-10T03:00:00Z",
            pending: true,
            notes: [
                MigrationNote(
                    id: "loopback-retired-direct-bind",
                    severity: .info,
                    title: "Direct-bind TLS (:8443) replaced loopback & tailscale serve (:8444)",
                    detail: "Updated plist to --direct-bind-port 8443."
                ),
                MigrationNote(
                    id: "tailscale-serve-8444-untouched",
                    severity: .warning,
                    title: "Pre-existing tailscale serve :8444 mapping left untouched",
                    detail: "Run tailscale serve --https=8444 off if no longer needed."
                ),
            ]
        )
        try store.save(bundle)

        var dismissedCount = 0
        let controller = MigrationNotesWindowController(
            store: store,
            onDismiss: { dismissedCount += 1 }
        )

        let pending = try XCTUnwrap(store.pendingBundle())
        controller.show(bundle: pending, activate: false)
        controller.window?.layoutIfNeeded()

        XCTAssertTrue(controller.isWindowVisible)
        XCTAssertEqual(controller.window?.title, MigrationNotesPresentation.windowTitle)
        XCTAssertEqual(controller.headlineSubtitle, "Upgraded from 0.13.0 to 0.14.1")
        XCTAssertEqual(controller.renderedTitles.count, 2)
        XCTAssertEqual(controller.renderedTitles[0], bundle.notes[0].title)
        XCTAssertEqual(controller.renderedTitles[1], bundle.notes[1].title)
        XCTAssertEqual(controller.renderedDetails[0], bundle.notes[0].detail)
        XCTAssertEqual(controller.renderedDetails[1], bundle.notes[1].detail)

        controller.dismissButton.performClick(nil)

        XCTAssertFalse(controller.isWindowVisible)
        XCTAssertFalse(store.hasPendingNotes(), "dismissing clears pending so next launch is a no-op")
        XCTAssertNil(store.pendingBundle())
        XCTAssertEqual(dismissedCount, 1)

        // Reopening from the menu bar works even after pending was cleared, and later closes do not re-fire onDismiss.
        let archived = try XCTUnwrap(store.load())
        controller.show(bundle: archived, activate: false)
        XCTAssertTrue(controller.isWindowVisible)
        XCTAssertEqual(controller.renderedTitles.count, 2)
        controller.window?.close()
        controller.dismissNotes()
        XCTAssertEqual(dismissedCount, 1)
    }

    @MainActor
    func testMigrationNotesWindowControllerWindowWillCloseFiresDismissOnce() throws {
        _ = NSApplication.shared
        let notesURL = tempDir.appendingPathComponent("gui-close/migration-notes.json")
        let store = MigrationNotesStore(url: notesURL)
        let bundle = MigrationNotesBundle(
            version: "0.14.1",
            previousVersion: "0.13.0",
            generatedAt: "2026-12-10T03:00:00Z",
            pending: true,
            notes: [
                MigrationNote(
                    id: "loopback-retired-direct-bind",
                    severity: .info,
                    title: "Direct-bind TLS (:8443) replaced loopback",
                    detail: "Updated plist to --direct-bind-port 8443."
                ),
            ]
        )
        try store.save(bundle)

        var dismissedCount = 0
        let controller = MigrationNotesWindowController(
            store: store,
            onDismiss: { dismissedCount += 1 }
        )
        controller.show(bundle: try XCTUnwrap(store.pendingBundle()), activate: false)

        // Closing via windowWillClose, then triggering Dismiss button / dismissNotes() must still fire exactly once.
        controller.window?.close()
        controller.dismissButton.performClick(nil)
        controller.dismissNotes()

        XCTAssertFalse(controller.isWindowVisible)
        XCTAssertFalse(store.hasPendingNotes())
        XCTAssertEqual(dismissedCount, 1)
    }

    func testProductionWiringConnectsMigrationNotes() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        func source(_ rel: String) throws -> String {
            let url = repo.appendingPathComponent(rel)
            return try String(contentsOf: url, encoding: .utf8)
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
        }

        let main = try source("Sources/oab-computer/main.swift")
        XCTAssertTrue(main.contains("MigrationNotesStore("))
        XCTAssertTrue(main.contains("StatePaths.migrationNotesURL("))
        XCTAssertTrue(main.contains("migrationNotesStore: migrationNotesStore"))
        XCTAssertTrue(main.contains("statusItem?.showMigrationNotesIfPending()"))

        let status = try source("Sources/oab-computer/StatusItemController.swift")
        XCTAssertTrue(status.contains("MigrationNotesWindowController("))
        XCTAssertTrue(status.contains("MigrationNotesPresentation.menuItemTitle(bundle: migrationNotesStore.load())"))
    }
}
