import Foundation
import XCTest
@testable import InstanceMCPCore

/// the owner table is memory only, expires rows against a fake clock,
/// and binds a reconnect by secret under one lock. No test sleeps. No test touches the Keychain or the real home directory.
final class OwnerTableTests: XCTestCase {
    private let day: TimeInterval = 24 * 3600
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let secret = "fake-secret-owner-grant-0001"

    private func row(_ id: String, expiresIn: TimeInterval) -> OwnerTable.Row {
        OwnerTable.Row(id: id, session: "s1", secret: secret, expiresAt: t0.addingTimeInterval(expiresIn))
    }

    func testCreatedRowIsRefusedAtItsExpiryAndSweptThere() {
        let table = OwnerTable()
        XCTAssertTrue(table.insert(row("g1", expiresIn: 60)))
        XCTAssertNotNil(table.lookup("g1", now: t0.addingTimeInterval(59)))
        XCTAssertNil(table.lookup("g1", now: t0.addingTimeInterval(60)), "expired row must be refused")
        XCTAssertEqual(table.sweep(now: t0.addingTimeInterval(60)), ["g1"])
        XCTAssertNil(table.lookup("g1", now: t0.addingTimeInterval(59)), "swept row is gone")
    }

    func testAOneYearGrantIsStillPresentAt364Days() {
        let table = OwnerTable()
        XCTAssertTrue(table.insert(row("year", expiresIn: 365 * day)))
        XCTAssertEqual(table.sweep(now: t0.addingTimeInterval(364 * day)), [])
        XCTAssertNotNil(table.lookup("year", now: t0.addingTimeInterval(364 * day)))
        XCTAssertNil(table.lookup("year", now: t0.addingTimeInterval(365 * day)))
    }

    func testSweepRemovesOnlyTheExpiredRows() {
        let table = OwnerTable()
        table.insert(row("short", expiresIn: day))
        table.insert(row("long", expiresIn: 365 * day))
        XCTAssertEqual(table.sweep(now: t0.addingTimeInterval(2 * day)), ["short"])
        XCTAssertNotNil(table.lookup("long", now: t0.addingTimeInterval(2 * day)))
    }

    func testInsertRefusesADuplicateIdAndKeepsTheFirstRow() {
        let table = OwnerTable()
        XCTAssertTrue(table.insert(row("dup", expiresIn: day)))
        XCTAssertFalse(table.insert(row("dup", expiresIn: 2 * day)))
        XCTAssertEqual(table.lookup("dup", now: t0)?.expiresAt, t0.addingTimeInterval(day))
    }

    func testRemoveReturnsTheRowAndTheIdIsThenUnknown() {
        let table = OwnerTable()
        table.insert(row("r", expiresIn: day))
        XCTAssertEqual(table.remove("r")?.id, "r")
        XCTAssertNil(table.lookup("r", now: t0))
        XCTAssertNil(table.remove("r"))
    }

    func testReconnectWithTheRightSecretWhileUnexpiredIsAccepted() {
        let table = OwnerTable()
        table.insert(row("g1", expiresIn: 60))
        let binding = table.bind("g1", secret: secret, now: t0.addingTimeInterval(59))
        XCTAssertEqual(binding?.generation, 1)
        XCTAssertTrue(table.isCurrent(binding!, now: t0.addingTimeInterval(59)))
    }

    func testAWrongOrEmptyOrPrefixSecretIsRefusedAndChangesNothing() {
        let table = OwnerTable()
        table.insert(row("g1", expiresIn: day))
        XCTAssertNil(table.bind("g1", secret: "fake-secret-owner-grant-0002", now: t0), "one byte off")
        XCTAssertNil(table.bind("g1", secret: "", now: t0), "empty secret")
        XCTAssertNil(table.bind("g1", secret: String(secret.dropLast()), now: t0), "prefix")
        XCTAssertNil(table.bind("no-such", secret: secret, now: t0), "unknown id")
        // None of the refusals bumped the generation: the first good bind is generation 1.
        XCTAssertEqual(table.bind("g1", secret: secret, now: t0)?.generation, 1)
    }

    func testAnExpiredRowRefusesEvenTheRightSecret() {
        let table = OwnerTable()
        table.insert(row("g1", expiresIn: 60))
        XCTAssertNil(table.bind("g1", secret: secret, now: t0.addingTimeInterval(60)))
        XCTAssertNil(table.bind("g1", secret: secret, now: t0.addingTimeInterval(61)))
    }

    func testASecondBindClosesTheOlderGenerationAndTheNewerStays() {
        let table = OwnerTable()
        table.insert(row("g1", expiresIn: day))
        let older = table.bind("g1", secret: secret, now: t0)!
        let newer = table.bind("g1", secret: secret, now: t0.addingTimeInterval(1))!
        XCTAssertEqual([older.generation, newer.generation], [1, 2])
        XCTAssertFalse(table.isCurrent(older, now: t0.addingTimeInterval(1)), "older generation must be closed")
        XCTAssertTrue(table.isCurrent(newer, now: t0.addingTimeInterval(1)), "newer generation stays")
    }

    func testARowRemovedAfterBindIsNoLongerCurrent() {
        let table = OwnerTable()
        table.insert(row("g1", expiresIn: day))
        let binding = table.bind("g1", secret: secret, now: t0)!
        table.remove("g1")
        XCTAssertFalse(table.isCurrent(binding, now: t0))
    }

    func testABoundGenerationStopsBeingCurrentAtTheRowExpiry() {
        let table = OwnerTable()
        table.insert(row("g1", expiresIn: 60))
        let binding = table.bind("g1", secret: secret, now: t0)!
        XCTAssertTrue(table.isCurrent(binding, now: t0.addingTimeInterval(59)))
        XCTAssertFalse(table.isCurrent(binding, now: t0.addingTimeInterval(60)))
    }

    func testTheSecretComparisonIsByteExact() {
        XCTAssertTrue(OwnerTable.constantTimeEqual("abc", "abc"))
        XCTAssertFalse(OwnerTable.constantTimeEqual("abc", "abd"), "last byte differs")
        XCTAssertFalse(OwnerTable.constantTimeEqual("abc", "Abc"), "case differs")
        XCTAssertFalse(OwnerTable.constantTimeEqual("abc", "abcd"), "longer")
        XCTAssertFalse(OwnerTable.constantTimeEqual("", "a"), "empty")
    }

    /// An owner grant created through the manager is never handed to the file store.
    func testAnOwnerGrantIsNeverWrittenToTheStore() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("owner-table-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let secrets = InMemorySecretStore()
        let file = dir.appendingPathComponent("grants.json")
        let mgr = AttachManager(server: fullServer(), ownerGate: FakeOwnerGate(.allowed), mint: MintCounter().mint,
                                store: FileGrantStore(url: file, secrets: secrets))
        let g = try await mgr.createOwner(ownerRequest("memonly", secret: "fake-secret"), principal: "a@b")
        XCTAssertEqual(g.profile, .owner)
        XCTAssertTrue(secrets.accounts.isEmpty, "an owner secret reached the secret store")
        let onDisk = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        XCTAssertFalse(onDisk.contains(g.id), "an owner row reached the grant file")
        await mgr.revoke(g.id)
    }
}
