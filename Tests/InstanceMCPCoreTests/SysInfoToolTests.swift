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

    func testNonHumanAndMissingConsoleUsersReportGUISessionFalse() async throws {
        let cases: [(input: String?, expectedField: String)] = [
            ("loginwindow", "loginwindow"),
            ("root", "root"),
            ("_mbsetupuser", "_mbsetupuser"),
            ("", ""),
            (nil, "none"),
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
            XCTAssertTrue(summary.contains("agent NOT in GUI session"), "input=\(String(describing: input)): \(summary)")
        }
    }

    func testDynamicStoreConsoleUserMatchesScutilWhenLoggedIn() throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        try proc.run()
        stdinPipe.fileHandleForWriting.write(Data("show State:/Users/ConsoleUser\n".utf8))
        stdinPipe.fileHandleForWriting.closeFile()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)

        let raw = String(decoding: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let scutilUser = raw
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { $0.hasPrefix("Name : ") })?
            .dropFirst("Name : ".count)
            .description
        let expected = (scutilUser?.isEmpty == false) ? scutilUser : nil
        XCTAssertEqual(SysInfoTool.dynamicStoreConsoleUser(), expected)
    }
}
