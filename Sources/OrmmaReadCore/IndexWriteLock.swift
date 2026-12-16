import Darwin
import Foundation

/// One writer at a time for an index.
///
/// The Ormma app takes this lock for as long as it runs. The `ormma` command-line tool takes it for the
/// duration of a command that changes the index (`add`, `remove`, `share`, `reindex`). If the lock is
/// already held, the second process gets `.busy` and must not write.
///
/// The lock is an advisory `flock` on `<index>.lock`. The kernel drops it when the holder exits or crashes,
/// so it never goes stale. SQLite's own locking still protects the database file itself.
public final class IndexWriteLock: @unchecked Sendable {
    public enum Owner: String, Sendable {
        case app
        case cli

        public var description: String {
            switch self {
            case .app: return "the Ormma app"
            case .cli: return "another ormma command"
            }
        }
    }

    public enum Outcome: Sendable {
        case acquired(IndexWriteLock)
        /// Another process holds the lock. `holder` is "the Ormma app (pid 123)" or similar.
        case busy(holder: String)
        /// The lock file could not be created (for example a read-only folder). Callers decide what to do.
        case unavailable(reason: String)
    }

    private var fd: Int32

    private init(fd: Int32) { self.fd = fd }

    deinit { release() }

    public static func lockPath(forDatabase databasePath: String) -> String { databasePath + ".lock" }

    public static func acquire(databasePath: String, owner: Owner) -> Outcome {
        let path = lockPath(forDatabase: databasePath)
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return .unavailable(reason: error.localizedDescription)
        }
        let fd = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            return .unavailable(reason: String(cString: strerror(errno)))
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let busy = errno == EWOULDBLOCK
            let reason = String(cString: strerror(errno))
            let holder = busy ? describeHolder(fd: fd) : ""
            Darwin.close(fd)
            return busy ? .busy(holder: holder) : .unavailable(reason: reason)
        }
        let note = "\(owner.rawValue) \(getpid())\n"
        _ = ftruncate(fd, 0)
        _ = note.withCString { pwrite(fd, $0, strlen($0), 0) }
        return .acquired(IndexWriteLock(fd: fd))
    }

    /// Drops the lock. Safe to call more than once.
    public func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        Darwin.close(fd)
        fd = -1
    }

    /// Reads "<owner> <pid>" from the lock file. Reading is allowed while another process holds the flock.
    private static func describeHolder(fd: Int32) -> String {
        var buffer = [UInt8](repeating: 0, count: 64)
        let n = pread(fd, &buffer, buffer.count, 0)
        let text = n > 0 ? String(decoding: buffer[0..<n], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let parts = text.split(separator: " ")
        guard parts.count == 2, let owner = Owner(rawValue: String(parts[0])), Int32(parts[1]) != nil else {
            return "another Ormma process"
        }
        return "\(owner.description) (pid \(parts[1]))"
    }
}
