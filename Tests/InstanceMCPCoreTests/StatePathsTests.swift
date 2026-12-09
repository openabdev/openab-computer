import Foundation
import XCTest
@testable import InstanceMCPCore

/// `--state-dir` parsing and the default paths it leaves unchanged. Nothing here touches the real state paths.
final class StatePathsTests: XCTestCase {
    func testStateDirectoryMustBeAbsoluteAndIsNormalised() {
        XCTAssertEqual(StatePaths.parseStateDirectory("/Volumes/State"), "/Volumes/State")
        XCTAssertEqual(StatePaths.parseStateDirectory("/Volumes/State///"), "/Volumes/State")
        XCTAssertNil(StatePaths.parseStateDirectory("relative/dir"))
        XCTAssertNil(StatePaths.parseStateDirectory("~/state"), "a tilde is not expanded by the shell here")
        XCTAssertNil(StatePaths.parseStateDirectory(""))
        XCTAssertNil(StatePaths.parseStateDirectory("/"))
        XCTAssertNil(StatePaths.parseStateDirectory("/var/../etc"))
        XCTAssertNil(StatePaths.parseStateDirectory("/var/./state"))
    }

    func testDefaultPathsAreUnchangedWhenTheFlagIsAbsent() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(StatePaths.auditURL(stateDirectory: nil).path,
                       home + "/Library/Application Support/oab-computer/audit.jsonl")
        XCTAssertEqual(StatePaths.auditURL(stateDirectory: nil), FileAuditLog.defaultURL)
        XCTAssertEqual(StatePaths.directBindDirectory(stateDirectory: nil, home: "/Users/example").path,
                       "/Users/example/.config/oab-computer/direct-bind")
        XCTAssertEqual(DirectBindCertificate.directory(home: "/Users/example").path,
                       "/Users/example/.config/oab-computer/direct-bind")
    }

    func testStateDirectoryMovesAuditDirectBindAndGrantsPaths() {
        XCTAssertEqual(StatePaths.auditURL(stateDirectory: "/var/state").path, "/var/state/audit.jsonl")
        XCTAssertEqual(StatePaths.directBindDirectory(stateDirectory: "/var/state", home: "/Users/example").path,
                       "/var/state/direct-bind")
        XCTAssertEqual(StatePaths.grantsURL(stateDirectory: "/var/state").path, "/var/state/grants.json")
        XCTAssertNotEqual(StatePaths.grantsURL(stateDirectory: "/var/state-a"),
                          StatePaths.grantsURL(stateDirectory: "/var/state-b"))
        XCTAssertEqual(StatePaths.grantsURL(stateDirectory: nil, home: "/Users/example"),
                       FirstRunSetup.grantsURL(home: "/Users/example"))
        XCTAssertEqual(StatePaths.grantsURL(stateDirectory: nil), FileGrantStore.defaultURL)
    }

    func testCLIStagingIsTheSandboxAllowedHomeLocation() {
        XCTAssertEqual(DirectBindCertificate.cliStagingDirectory(home: "/Users/example").path,
                       "/Users/example/.kube/oab-computer-direct-bind")
    }
}
