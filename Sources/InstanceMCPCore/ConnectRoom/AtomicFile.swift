import Foundation

/// Safe replacement of a file that holds a token: backup once, temp file in the same directory, rename, mode 0600.
enum AtomicFile {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// Copies `url` to `<url>.oab-room-backup` the first time it is changed. An existing backup is never overwritten,
    /// so it always holds the file as it was before this feature touched it.
    static func backupOnce(_ url: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        let backup = URL(fileURLWithPath: url.path + ".oab-room-backup")
        guard !fm.fileExists(atPath: backup.path) else { return }
        do {
            try fm.copyItem(at: url, to: backup)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        } catch { throw Failure(description: "cannot back up \(url.lastPathComponent)") }
    }

    static func write(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch {
            throw Failure(description: "cannot create \(dir.path)")
        }
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).oab-room-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw Failure(description: "cannot create a temporary file next to \(url.lastPathComponent)")
        }
        do {
            let handle = try FileHandle(forWritingTo: tmp)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            if rename(tmp.path, url.path) != 0 { throw Failure(description: "rename failed (errno \(errno))") }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            try? fm.removeItem(at: tmp)
            throw Failure(description: "cannot write \(url.lastPathComponent): \(error)")
        }
    }
}
