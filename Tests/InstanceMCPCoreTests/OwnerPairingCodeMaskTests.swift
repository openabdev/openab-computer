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

    func testCopyPairingCodeCopiesFullSecretWhileDisplayStaysMasked() {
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

        let types = pb.types ?? []
        XCTAssertTrue(types.contains(.string))
        XCTAssertTrue(types.contains(StatusItemController.concealedPasteboardType))
        XCTAssertTrue(types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")))
    }
}
