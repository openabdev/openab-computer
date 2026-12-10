import Foundation
import XCTest
@testable import InstanceMCPCore

final class SysInfoToolTests: XCTestCase {
    func testHumanConsoleUserReportsGUISessionTrue() async throws {
        let me = NSUserName()
        let tool = SysInfoTool(agentVersion: "test", consoleUserProvider: { me })
        let result = try await tool.call(arguments: [:])
        let obj = try XCTUnwrap(result.structured?.objectValue)
        XCTAssertEqual(obj["console_user"]?.stringValue, me)
        XCTAssertEqual(obj["gui_session"]?.boolValue, true)
        let summary = result.content.compactMap { part -> String? in
            if case .text(let s) = part { return s }
            return nil
        }.joined(separator: "\n")
        XCTAssertTrue(summary.contains("agent is in the GUI session"), summary)
    }

    func testNonHumanMissingAndDifferentHumanConsoleUsersReportGUISessionFalse() async throws {
        let otherHuman = "\(NSUserName())-other"
        let cases: [(input: String?, expectedField: String)] = [
            ("loginwindow", "loginwindow"),
            ("root", "root"),
            ("_mbsetupuser", "_mbsetupuser"),
            ("", "none"),
            (nil, "none"),
            (otherHuman, otherHuman),
        ]
        for (input, expected) in cases {
            let tool = SysInfoTool(agentVersion: "test", consoleUserProvider: { input })
            let result = try await tool.call(arguments: [:])
            let obj = try XCTUnwrap(result.structured?.objectValue)
            XCTAssertEqual(obj["console_user"]?.stringValue, expected, "input=\(String(describing: input))")
            XCTAssertEqual(obj["gui_session"]?.boolValue, false, "input=\(String(describing: input))")
            let summary = result.content.compactMap { part -> String? in
                if case .text(let s) = part { return s }
                return nil
            }.joined(separator: "\n")
            XCTAssertTrue(summary.contains("console user \(expected) (agent NOT in GUI session"), "input=\(String(describing: input)): \(summary)")
        }
    }

    func testIsInGUISessionPredicateRejectsNonHumanEvenWhenMatchingCurrentUser() {
        XCTAssertTrue(SysInfoTool.isHumanConsoleUser("alice"))
        XCTAssertTrue(SysInfoTool.isInGUISession(consoleUser: "alice", currentUser: "alice"))
        XCTAssertFalse(SysInfoTool.isInGUISession(consoleUser: "alice", currentUser: "bob"))
        XCTAssertFalse(SysInfoTool.isInGUISession(consoleUser: nil, currentUser: "alice"))

        for nonHuman in ["root", "loginwindow", "_mbsetupuser", ""] {
            XCTAssertFalse(SysInfoTool.isHumanConsoleUser(nonHuman), "expected non-human: \(nonHuman)")
            XCTAssertFalse(
                SysInfoTool.isInGUISession(consoleUser: nonHuman, currentUser: nonHuman),
                "expected gui_session false even when currentUser==\(nonHuman)"
            )
        }
    }
}
