import Foundation

/// One daemon per home. A second one would clear away the simulators of the first as if they were
/// leftovers of a crash, so it is refused before it can: the kernel releases the lock the moment
/// its holder dies, however it dies.
public final class InstanceLock: @unchecked Sendable {
    private var descriptor: Int32

    public init?(directory: String) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let path = (directory as NSString).appendingPathComponent("previewd.lock")
        descriptor = open(path, O_CREAT | O_RDWR, 0o644)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        let pid = "\(ProcessInfo.processInfo.processIdentifier)\n"
        ftruncate(descriptor, 0)
        _ = pid.withCString { write(descriptor, $0, strlen($0)) }
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }
}
