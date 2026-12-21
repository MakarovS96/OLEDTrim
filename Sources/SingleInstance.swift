import AppKit
import Darwin

/// One interactive OLEDTrim per user, even for copies in different directories.
/// Acquire before constructing NSApplication, setting up Metal or restoring capture.
@MainActor final class SingleInstance {
    private static let identifier = Bundle.main.bundleIdentifier ?? "local.oledtrim.mac"
    static let reopen = Notification.Name(identifier + ".show-existing-window")
    private let descriptor: Int32

    private init(_ descriptor: Int32) { self.descriptor = descriptor }

    static func acquire() throws -> SingleInstance? {
        let files = FileManager.default
        let root = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                 appropriateFor: nil, create: true)
        let dir = root.appendingPathComponent(identifier, isDirectory: true)
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("instance.lock").path
        // Atomic, nonblocking exclusive open. Never unlink the file: contenders
        // must lock the same inode. The kernel releases it on exit, even SIGKILL.
        let flags = O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW
        let fd = Darwin.open(path, flags, mode_t(0o600))
        if fd < 0 {
            let reason = errno
            guard reason == EWOULDBLOCK else {
                throw Failure("Could not acquire the single-instance lock for OLEDTrim (error \(reason)).")
            }
            DistributedNotificationCenter.default().postNotificationName(
                reopen, object: nil, userInfo: nil, deliverImmediately: true)
            return nil
        }
        // A version from before 0.2.1 may already be running without a lock.
        let other = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .first { $0.processIdentifier != getpid() && $0.isFinishedLaunching && !$0.isTerminated }
        if let other {
            Darwin.close(fd)
            other.activate(options: [])
            return nil
        }
        return SingleInstance(fd)
    }

    deinit { Darwin.close(descriptor) }
}
