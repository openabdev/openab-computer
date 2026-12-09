import Foundation
import XCTest
@testable import InstanceMCPCore

final class NetworkSectionTests: XCTestCase {
    private let tailURL = "https://host.tail.ts.net:8443/mcp"

    private func section(directBindURL: String? = nil, upstreams: [NetworkUpstream] = [],
                         switchboard: String? = "notConfigured", grants: Int? = 0,
                         attach: Bool = true, publicURL: String? = nil) -> NetworkSection {
        MenuModel.directBindNetworkSection(directBindURL: directBindURL, upstreams: upstreams,
                                           switchboard: sb(switchboard), liveGrants: grants,
                                           attachEnabled: attach, publicURL: publicURL)
    }
    private func sb(_ kind: String?) -> NetworkSwitchboard? {
        guard let kind else { return nil }
        if kind == "starting" { return NetworkSwitchboard(status: nil) { _ in "t" } }
        let state: ReverseAttachClient.State? = kind == "connected" ? .attached : nil
        let status = SwitchboardStatus.make(state: state, lastClose: nil, configured: kind == "connected",
                                            profile: .observe, computer: "m")
        return NetworkSwitchboard(status: status) { _ in "t" }
    }
    private func text(_ s: NetworkSection, _ kind: NetworkRow.Kind) -> String? { s.rows.first { $0.kind == kind }?.text }
    private func upstream(_ name: String, _ url: String) -> NetworkUpstream { NetworkUpstream(name: name, url: URL(string: url)!) }

    func testHeader() { XCTAssertEqual(section().header, "Network") }

    func testLoopbackHostTable() {
        for h in ["127.0.0.1", "127.1.2.3", "::1", "[::1]", "localhost", "LocalHost"] { XCTAssertTrue(MenuModel.isLoopbackHost(h), h) }
        for h in ["0.0.0.0", "::", "192.0.2.5", "", "127.0.0", "127.0.0.1.5", "128.0.0.1", "example.com", "127.0.0.300"] {
            XCTAssertFalse(MenuModel.isLoopbackHost(h), h)
        }
    }

    func testBrowserRow() {
        XCTAssertNil(text(section(), .browser))
        XCTAssertNil(text(section(upstreams: [upstream("other", "http://127.0.0.1:9/mcp")]), .browser))
        XCTAssertEqual(text(section(upstreams: [upstream("browser", "http://127.0.0.1:8794/mcp")]), .browser),
                       "Browser tools: 127.0.0.1:8794 (separate process, this Mac only)")
        XCTAssertEqual(text(section(upstreams: [upstream("browser", "http://example.com:8794/mcp")]), .browser),
                       "Browser tools: example.com:8794 (remote)")
        XCTAssertEqual(text(section(upstreams: [upstream("browser", "http://192.0.2.9:8794/mcp")]), .browser),
                       "Browser tools: 192.0.2.9:8794 (remote)")
    }

    func testReverseAttachRow() {
        XCTAssertEqual(text(section(grants: 0), .reverseAttach), "Reverse attach: 0 live grants")
        XCTAssertEqual(text(section(grants: 1), .reverseAttach), "Reverse attach: 1 live grant")
        XCTAssertEqual(text(section(grants: 3), .reverseAttach), "Reverse attach: 3 live grants")
        XCTAssertEqual(text(section(grants: nil), .reverseAttach), "Reverse attach: on")
        XCTAssertEqual(text(section(grants: 3, attach: false), .reverseAttach), "Reverse attach: off")
    }

    func testSwitchboardRowIsTheStatusTitle() {
        XCTAssertEqual(text(section(switchboard: "notConfigured"), .switchboard), "Switchboard: not configured")
        XCTAssertEqual(text(section(switchboard: "connected"), .switchboard),
                       "Switchboard: connected as observe · this Mac m")
        XCTAssertEqual(text(section(switchboard: "starting"), .switchboard), "Switchboard: starting…")
        XCTAssertNil(text(section(switchboard: nil), .switchboard))
    }

    func testNoDuplicatesAndNoOldLines() {
        let s = section(directBindURL: tailURL, upstreams: [upstream("browser", "http://127.0.0.1:8794/mcp")])
        XCTAssertEqual(Set(s.rows.map(\.kind)).count, s.rows.count)
        XCTAssertEqual(Set(s.rows.map(\.text)).count, s.rows.count)
        XCTAssertEqual(s.rows.map(\.kind), [.tailnet, .browser, .switchboard, .reverseAttach])
        XCTAssertFalse(s.rows.contains { $0.text.contains("Tailnet access:") })
    }

    func testNoTokenOrLoginInTheOutput() {
        let s = section(directBindURL: tailURL, upstreams: [upstream("browser", "http://127.0.0.1:8794/mcp")])
        for row in s.rows {
            for bad in ["Bearer", "Token", "token", "@"] {
                XCTAssertFalse(row.text.contains(bad), row.text)
                XCTAssertFalse((row.copyValue ?? "").contains(bad), row.text)
            }
        }
    }
}
