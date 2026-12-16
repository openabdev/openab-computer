import Foundation
import XCTest
@testable import InstanceMCPCore

final class ComputerIdentityTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("oab-cid-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        return base
    }

    private func posixMode(of url: URL) throws -> mode_t {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return st.st_mode & 0o777
    }

    func testCreatesPrivateDir0700AndFile0600AndReusesValue() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("oab-computer")
        let file = dir.appendingPathComponent("computer-id")

        let first = ComputerIdentity.readOrCreatePersistedMachineId(at: file)
        XCTAssertNotNil(first)
        XCTAssertEqual(first, first?.lowercased())
        XCTAssertNotNil(UUID(uuidString: first ?? ""))
        XCTAssertEqual(try posixMode(of: dir), 0o700)
        XCTAssertEqual(try posixMode(of: file), 0o600)

        let second = ComputerIdentity.readOrCreatePersistedMachineId(at: file)
        XCTAssertEqual(second, first)
    }

    func testReadsExisting0600FileAndTrimsWhitespace() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("oab-computer")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("computer-id")
        try "  abc-123-def \n".write(to: file, atomically: true, encoding: .utf8)
        chmod(file.path, 0o600)

        XCTAssertEqual(ComputerIdentity.readOrCreatePersistedMachineId(at: file), "abc-123-def")
    }

    func testRejectsFileWithGroupOrOtherPermissionsWithoutOverwriting() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("oab-computer")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("computer-id")
        try "original-id".write(to: file, atomically: true, encoding: .utf8)
        chmod(file.path, 0o644)

        XCTAssertNil(ComputerIdentity.readOrCreatePersistedMachineId(at: file))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original-id")
    }

    func testRejectsSymlinkFileWithoutFollowingOrOverwriting() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("oab-computer")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let target = root.appendingPathComponent("target-id")
        try "secret-target".write(to: target, atomically: true, encoding: .utf8)
        chmod(target.path, 0o600)

        let link = dir.appendingPathComponent("computer-id")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertNil(ComputerIdentity.readOrCreatePersistedMachineId(at: link))
        var st = stat()
        XCTAssertEqual(lstat(link.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFLNK)
    }

    func testRejectsBlankFileWithoutOverwriting() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("oab-computer")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("computer-id")
        try "   \n".write(to: file, atomically: true, encoding: .utf8)
        chmod(file.path, 0o600)

        XCTAssertNil(ComputerIdentity.readOrCreatePersistedMachineId(at: file))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "   \n")
    }

    func testRejectsDirectoryWithGroupOrOtherPermissions() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("oab-computer")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        chmod(dir.path, 0o755)
        let file = dir.appendingPathComponent("computer-id")

        XCTAssertNil(ComputerIdentity.readOrCreatePersistedMachineId(at: file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testRejectsSymlinkDirectory() throws {
        let root = try makeTempDir()
        let realDir = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let linkDir = root.appendingPathComponent("oab-computer")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        let file = linkDir.appendingPathComponent("computer-id")

        XCTAssertNil(ComputerIdentity.readOrCreatePersistedMachineId(at: file))
    }

    func testRejectsDirectoryAtFilePath() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("oab-computer")
        let fileAsDir = dir.appendingPathComponent("computer-id")
        try FileManager.default.createDirectory(at: fileAsDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)

        XCTAssertNil(ComputerIdentity.readOrCreatePersistedMachineId(at: fileAsDir))
    }

    func testRejectsZeroByteBlankFileWithoutOverwriting() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("oab-computer")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("computer-id")
        FileManager.default.createFile(atPath: file.path, contents: Data(),
                                       attributes: [.posixPermissions: 0o600])
        chmod(file.path, 0o600)

        XCTAssertNil(ComputerIdentity.readOrCreatePersistedMachineId(at: file))
        XCTAssertEqual(try Data(contentsOf: file).count, 0)
    }

    func testRejectsOwnerMismatchFileAndDirectoryWithoutOverwriting() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("oab-computer")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("computer-id")
        let wrongUid = geteuid() &+ 1

        // Directory owner mismatch: must not create file.
        XCTAssertNil(ComputerIdentity.readOrCreatePersistedMachineId(at: file, expectedUid: wrongUid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        // File owner mismatch: must reject without overwriting.
        try "existing-id".write(to: file, atomically: true, encoding: .utf8)
        chmod(file.path, 0o600)
        XCTAssertNil(ComputerIdentity.readOrCreatePersistedMachineId(at: file, expectedUid: wrongUid))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "existing-id")
    }

    func testConcurrentFirstCreateRaceReturnsSingleWinnerId() throws {
        let root = try makeTempDir()
        let dir = root.appendingPathComponent("oab-computer")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("computer-id")

        final class Barrier: @unchecked Sendable {
            private let cond = NSCondition()
            private var arrived = 0
            private let count: Int
            init(count: Int) { self.count = count }
            func wait() {
                cond.lock()
                arrived += 1
                if arrived >= count {
                    cond.broadcast()
                } else {
                    while arrived < count {
                        cond.wait()
                    }
                }
                cond.unlock()
            }
        }

        let barrier = Barrier(count: 2)
        let group = DispatchGroup()
        let lock = NSLock()
        var results: [String?] = []

        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global().async {
                let id = ComputerIdentity.readOrCreatePersistedMachineId(
                    at: file,
                    beforePublish: { barrier.wait() }
                )
                lock.lock()
                results.append(id)
                lock.unlock()
                group.leave()
            }
        }

        XCTAssertEqual(group.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(results.count, 2)
        let first = try XCTUnwrap(results[0])
        let second = try XCTUnwrap(results[1])
        XCTAssertEqual(first, second, "loser must re-read and return winner's ID")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), first)
        XCTAssertEqual(try posixMode(of: file), 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(leftovers, ["computer-id"], "no temp files should remain")
    }
}
