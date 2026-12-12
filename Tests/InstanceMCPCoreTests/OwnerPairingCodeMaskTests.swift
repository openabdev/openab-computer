import AppKit
import XCTest
@testable import InstanceMCPCore
@testable import oab_computer

@MainActor
final class OwnerPairingCodeMaskTests: XCTestCase {
    func testPairingCodeAlertIsMaskedByDefaultAndNeverShowsPlaintext() {
        let secretCode = "oabp_0123456789abcdef0123456789abcdef"
        let pairing = AttachManager.PairingCode(
            code: secretCode,
            ttl: 3600,
            sessionHint: "b5-agy",
            expiresAt: Date().addingTimeInterval(600)
        )

        let (alert, codeField) = StatusItemController.makePairingCodeAlert(pairing)
        XCTAssertEqual(codeField.stringValue, "••••••••••••••••")
        XCTAssertFalse(codeField.stringValue.contains("oabp_"))
        XCTAssertFalse(codeField.stringValue.contains(secretCode))
        XCTAssertFalse(codeField.isEditable)
        XCTAssertFalse(codeField.isSelectable)
        XCTAssertFalse(alert.messageText.contains(secretCode))
        XCTAssertFalse(alert.informativeText.contains(secretCode))
        XCTAssertEqual(alert.buttons.map(\.title), ["Copy Code", "Done"])
    }

    func testCopyPairingCodeCopiesFullSecretWhileDisplayStaysMasked() throws {
        let secretCode = "oabp_fedcba9876543210fedcba9876543210"
        let pairing = AttachManager.PairingCode(
            code: secretCode,
            ttl: 3600,
            sessionHint: nil,
            expiresAt: Date().addingTimeInterval(600)
        )
        let (_, codeField) = StatusItemController.makePairingCodeAlert(pairing)
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        StatusItemController.copyPairingCode(pairing.code, to: pb)
        XCTAssertEqual(pb.string(forType: .string), secretCode)
        XCTAssertEqual(codeField.stringValue, "••••••••••••••••")

        if let outDir = ProcessInfo.processInfo.environment["OAB_PAIRING_SCREENSHOT_DIR"] {
            _ = NSApplication.shared
            let (alert, _) = StatusItemController.makePairingCodeAlert(pairing)
            alert.layout()
            let view = try XCTUnwrap(alert.window.contentView)
            view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
            try png.write(to: URL(fileURLWithPath: "\(outDir)/pairing-code-masked.png"))
        }
    }
}
