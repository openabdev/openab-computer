import Foundation
import XCTest
@testable import InstanceMCPCore

final class RetireLoopbackTests: XCTestCase {

    private func builtBinary() throws -> URL {
        let here = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let debug = here.appendingPathComponent(".build/debug/oab-computer")
        if FileManager.default.isExecutableFile(atPath: debug.path) { return debug }
        let arm = here.appendingPathComponent(".build/arm64-apple-macosx/debug/oab-computer")
        if FileManager.default.isExecutableFile(atPath: arm.path) { return arm }
        throw XCTSkip("oab-computer debug binary not found")
    }

    private func runCLI(_ binary: URL, args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = binary
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    func testRetiredLoopbackFlagsAreRejected() throws {
        let binary = try builtBinary()
        for args in [
            ["--host", "127.0.0.1", "--token", "t"],
            ["--port", "8795", "--token", "t"],
            ["--insecure-local"],
            ["--direct-bind", "--token", "t"],
            ["--allow-login", "you@example.com"],
        ] {
            XCTAssertEqual(try runCLI(binary, args: args), 64, "expected exit 64 for \(args)")
        }
    }

    func testDirectBindNetworkSectionShowsTailnetOnlyOrWaiting() {
        let waiting = MenuModel.directBindNetworkSection(
            directBindURL: nil,
            upstreams: [],
            switchboard: nil,
            liveGrants: 0,
            attachEnabled: true
        )
        XCTAssertEqual(waiting.rows.first?.kind, .tailnet)
        XCTAssertEqual(waiting.rows.first?.text, "Tailnet MCP: not listening (waiting for tailnet address)")
        XCTAssertNil(waiting.rows.first?.copyValue)
        XCTAssertFalse(waiting.rows.contains { $0.kind == .localMCP })

        let url = "https://example.tail.ts.net:8443/mcp"
        let live = MenuModel.directBindNetworkSection(
            directBindURL: url,
            upstreams: [],
            switchboard: nil,
            liveGrants: 1,
            attachEnabled: true
        )
        XCTAssertEqual(live.rows.first?.text, "Tailnet MCP: \(url) (tailnet only)")
        XCTAssertEqual(live.rows.first?.copyValue, url)
    }
}
