import Darwin
import Foundation

// The caller owns the staging directory and verifies the new signature there.
// Refuse unrelated directories and symlinks, including dangling ones.
guard CommandLine.arguments.count == 3 else { exit(2) }
let source = CommandLine.arguments[1]
let target = CommandLine.arguments[2]
let name = "OLEDTrim.app"
guard source.hasSuffix("/" + name), target.hasSuffix("/" + name) else { exit(2) }

var existing = stat()
let mode: UInt32
if lstat(target, &existing) == 0 {
    guard existing.st_mode & S_IFMT == S_IFDIR,
          Bundle(path: target)?.bundleIdentifier == "local.oledtrim.mac",
          FileManager.default.isExecutableFile(atPath: target + "/Contents/MacOS/OLEDTrim")
    else {
        fputs("Refusing to replace an unexpected item at \(target)\n", stderr)
        exit(1)
    }
    mode = UInt32(RENAME_SWAP)
} else {
    guard errno == ENOENT else { perror("lstat"); exit(1) }
    mode = UInt32(RENAME_EXCL)
}
guard renamex_np(source, target, mode) == 0 else {
    perror("Cannot install OLEDTrim atomically")
    exit(1)
}
