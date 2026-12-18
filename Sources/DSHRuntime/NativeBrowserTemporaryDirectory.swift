import Darwin
import Foundation

/// Keeps WebKit rules and uploaded files for one browser until it closes.
final class NativeBrowserTemporaryDirectory {
    private static let prefix = "DSHBrowser-"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW

    let url: URL
    private let descriptor: Int32

    init(in root: URL = FileManager.default.temporaryDirectory) throws {
        let manager = FileManager.default
        let name = Self.prefix + UUID().uuidString
        let pending = root.appendingPathComponent("." + name, isDirectory: true)
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try manager.createDirectory(at: pending, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var lease: Int32 = -1
        var published = false
        defer {
            if !published {
                if lease >= 0 { Darwin.close(lease) }
                try? manager.removeItem(at: pending)
            }
        }

        // Make the directory eligible for cleanup only after acquiring its lock.
        lease = Darwin.open(pending.path, Self.directoryFlags)
        guard lease >= 0, flock(lease, LOCK_EX | LOCK_NB) == 0,
              Darwin.rename(pending.path, directory.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        published = true
        url = directory
        descriptor = lease
        Self.removeAbandonedDirectories(in: root, excluding: name)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
        Darwin.close(descriptor)
    }

    private static func removeAbandonedDirectories(in root: URL, excluding current: String) {
        let manager = FileManager.default
        guard let candidates = try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for candidate in candidates {
            let name = candidate.lastPathComponent
            guard name != current, name.hasPrefix(prefix),
                  let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
                  name == prefix + id.uuidString else { continue }

            // A lock held by another browser protects both its rules and staged files.
            let descriptor = Darwin.open(candidate.path, directoryFlags)
            guard descriptor >= 0 else { continue }
            defer { Darwin.close(descriptor) }
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                try? manager.removeItem(at: candidate)
            }
        }
    }
}
