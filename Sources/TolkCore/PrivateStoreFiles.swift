import Darwin
import Foundation

/// The application owns its Tolk directory. An injected URL can point into a caller-owned
/// directory, so only restrict that directory if we create it ourselves.
enum PrivateStoreFiles {
    static func defaultURL(_ fileName: String) throws -> URL {
        guard !fileName.isEmpty, fileName != ".", fileName != "..", !fileName.contains("/"), !fileName.contains("\0") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let directory = support.appendingPathComponent("Tolk", isDirectory: true)
        try prepareDirectory(directory, restrictExisting: true)
        return directory.appendingPathComponent(fileName)
    }

    static func prepareDirectory(_ directory: URL, restrictExisting: Bool = false) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        if restrictExisting { try restrict(directory, directory: true) }
    }

    static func openSQLiteStore<Store>(at url: URL, openStore: () throws -> Store) throws -> Store {
        try restrictSQLiteFiles(at: url)
        let store = try openStore()
        try restrictSQLiteFiles(at: url)
        return store
    }

    private static func restrictSQLiteFiles(at url: URL) throws {
        for suffix in ["", "-wal", "-shm", "-journal"] {
            try restrict(URL(fileURLWithPath: url.path + suffix), directory: false)
        }
    }

    private static func restrict(_ url: URL, directory: Bool) throws {
        // Don't chmod through a symlink or chmod a file linked outside the store.
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else {
            if !directory, errno == ENOENT { return }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let expectedType = directory ? S_IFDIR : S_IFREG
        guard info.st_mode & S_IFMT == expectedType, info.st_uid == geteuid(), directory || info.st_nlink == 1 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard fchmod(fd, directory ? 0o700 : 0o600) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }
}
