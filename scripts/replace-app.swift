import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 3 else { fail("Expected staged and destination app paths.") }
let staged = CommandLine.arguments[1]
let target = CommandLine.arguments[2]

var existing = stat()
if lstat(target, &existing) == 0 {
    guard existing.st_mode & S_IFMT == S_IFDIR else { fail("Destination is not an app directory.") }
    // The old app moves to the staging directory only if the swap completes.
    guard renamex_np(staged, target, UInt32(RENAME_SWAP)) == 0 else {
        fail("Could not swap app bundles: \(String(cString: strerror(errno)))")
    }
} else {
    guard errno == ENOENT else { fail("Could not inspect destination: \(String(cString: strerror(errno)))") }
    guard renamex_np(staged, target, UInt32(RENAME_EXCL)) == 0 else {
        fail("Could not install app bundle: \(String(cString: strerror(errno)))")
    }
}
