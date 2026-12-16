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

    func testSysInfoConformanceVectorsAndLiveOutput() async throws {
        let spec = try loadConformanceVector("sys_info_vectors.json")
        let cases = try XCTUnwrap(spec["validation_cases"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)

        for c in cases {
            let name = try XCTUnwrap(c["name"] as? String)
            let expectValid = try XCTUnwrap(c["expect_valid"] as? Bool)
            let payload = try XCTUnwrap(c["payload"] as? [String: Any])
            let error = validateSysInfo(payload, spec: spec)
            XCTAssertEqual(error == nil, expectValid, "case \(name): error=\(String(describing: error)), expectValid=\(expectValid)")
        }

        let me = NSUserName()
        let variants: [(SysInfoTool, String, String)] = [
            (
                SysInfoTool(agentVersion: "test", browser: nil, consoleUserProvider: { me }),
                "ok",
                "unknown"
            ),
            (
                SysInfoTool(
                    agentVersion: "test",
                    browser: {
                        BrowserReport(
                            preference: .auto,
                            active: .playwright,
                            backends: [.init(id: .playwright, state: "ready", errorClass: nil, mode: "managed", ownerSummary: nil)]
                        )
                    },
                    consoleUserProvider: { "loginwindow" }
                ),
                "no",
                "ok"
            ),
            (
                SysInfoTool(
                    agentVersion: "test",
                    browser: {
                        BrowserReport(
                            preference: .auto,
                            active: nil,
                            backends: [.init(id: .playwright, state: "unavailable", errorClass: "not_checked", mode: "managed", ownerSummary: nil)]
                        )
                    },
                    consoleUserProvider: { nil }
                ),
                "unknown",
                "unknown"
            ),
        ]

        for (tool, expectedGUI, expectedBrowser) in variants {
            let result = try await tool.call(arguments: [:])
            let structured = try XCTUnwrap(result.structured)
            let data = try JSONCoding.encoder.encode(structured)
            let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(validateSysInfo(obj, spec: spec), "live SysInfoTool failed L1 contract")

            let caps = try XCTUnwrap(structured["capabilities"]?.objectValue)
            XCTAssertEqual(caps["gui"]?["status"]?.stringValue, expectedGUI)
            XCTAssertEqual(caps["browser"]?["status"]?.stringValue, expectedBrowser)
        }
    }

    func testColdManagedPlaywrightReportsUnknownAndNotProbed() async throws {
        let t = try InstallTree()
        let backend = PlaywrightBackend(managed: t.locator)
        let router = BrowserRouter(playwright: backend, store: MemoryPreferenceStore())
        let tool = SysInfoTool(agentVersion: "test", browser: { await router.report() })

        let coldResult = try await tool.call(arguments: [:])
        let coldBrowser = try XCTUnwrap(coldResult.structured?["capabilities"]?["browser"]?.objectValue)
        XCTAssertEqual(coldBrowser["status"]?.stringValue, "unknown")
        XCTAssertEqual(coldBrowser["probed"]?.boolValue, false)
        XCTAssertEqual(coldBrowser["evidence"]?.stringValue, "browser_router_not_checked")

        // After an actual health check/call, it becomes ok / probed: true.
        _ = await backend.status()
        let warmResult = try await tool.call(arguments: [:])
        let warmBrowser = try XCTUnwrap(warmResult.structured?["capabilities"]?["browser"]?.objectValue)
        XCTAssertEqual(warmBrowser["status"]?.stringValue, "ok")
        XCTAssertEqual(warmBrowser["probed"]?.boolValue, true)
        XCTAssertEqual(warmBrowser["evidence"]?.stringValue, "browser_router_ready")
        await backend.shutdown()
    }

    func testBrowserCapabilitySkipsNotCheckedBackendForEvidence() async throws {
        let report = BrowserReport(
            preference: .auto,
            active: nil,
            backends: [
                .init(id: .playwright, state: "unavailable", errorClass: "not_checked", mode: "managed", ownerSummary: nil),
                .init(id: .appleEvents, state: "unavailable", errorClass: "apple_events_denied", mode: nil, ownerSummary: nil),
            ]
        )
        let tool = SysInfoTool(agentVersion: "test", browser: { report })
        let result = try await tool.call(arguments: [:])
        let browserCap = try XCTUnwrap(result.structured?["capabilities"]?["browser"]?.objectValue)
        XCTAssertEqual(browserCap["status"]?.stringValue, "no")
        XCTAssertEqual(browserCap["probed"]?.boolValue, true)
        XCTAssertEqual(browserCap["evidence"]?.stringValue, "apple_events_denied")
    }

    private func validateSysInfo(_ obj: [String: Any], spec: [String: Any]) -> String? {
        guard let expectedSchema = spec["schema_version"] as? Int,
              let actualSchema = obj["schema_version"] as? Int,
              actualSchema == expectedSchema else {
            return "schema_version mismatch"
        }

        let reqTop = spec["required_top_level_keys"] as? [String] ?? []
        for k in reqTop where obj[k] == nil {
            return "missing top-level key: \(k)"
        }

        if let loadRaw = obj["load"], !(loadRaw is NSNull) {
            guard let loadObj = loadRaw as? [String: Any] else {
                return "load must be null or object"
            }
            let loadFields = spec["load_fields"] as? [String] ?? []
            for f in loadFields {
                guard let num = loadObj[f] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
                    return "load missing numeric field: \(f)"
                }
            }
        }

        guard let caps = obj["capabilities"] as? [String: Any] else {
            return "capabilities must be an object"
        }
        let reqCaps = Set(spec["required_capability_keys"] as? [String] ?? [])
        let actualCaps = Set(caps.keys)
        guard actualCaps == reqCaps else {
            return "capabilities key set mismatch: got \(actualCaps), expected \(reqCaps)"
        }

        let expectedFields = Set(spec["capability_fields"] as? [String] ?? [])
        let validStatuses = Set(spec["valid_statuses"] as? [String] ?? [])
        for (name, rawEntry) in caps {
            guard let entry = rawEntry as? [String: Any] else {
                return "capability \(name) must be an object"
            }
            guard Set(entry.keys) == expectedFields else {
                return "capability \(name) key set mismatch: got \(Set(entry.keys)), expected \(expectedFields)"
            }
            guard let status = entry["status"] as? String, validStatuses.contains(status) else {
                return "capability \(name) has invalid status"
            }
            guard let probed = entry["probed"] as? NSNumber, CFGetTypeID(probed) == CFBooleanGetTypeID() else {
                return "capability \(name) missing boolean probed"
            }
            guard let evidence = entry["evidence"] as? String,
                  !evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return "capability \(name) has empty evidence"
            }
        }
        return nil
    }
}
