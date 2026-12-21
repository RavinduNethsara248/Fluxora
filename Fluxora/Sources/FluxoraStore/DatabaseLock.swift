import Darwin
import Foundation

/// Phase 22 (M4): single-owner lock for the download database.
///
/// The store's crash recovery assumes one Fluxora process owns
/// the database; until now nothing enforced that, so launching
/// the app and CLI together could pause each other's downloads
/// and interleave writes to the same partials. `DatabaseLock`
/// takes an exclusive `flock` on a lockfile beside the
/// database (`<database>.lock`) and holds the descriptor for
/// the process lifetime; the kernel releases it on exit or
/// crash, so there is no stale-lock state to clean up.
///
/// Intended use (app/CLI, before opening the store):
///
///     let lock = DatabaseLock(databaseURL: DownloadStore.defaultURL())
///     try lock.acquireOrThrow()   // or tryAcquire() -> Bool
///     // keep `lock` alive for the whole process lifetime
///
/// `@unchecked Sendable` justification: the descriptor is
/// touched only under `stateLock`.
public final class DatabaseLock: @unchecked Sendable {
    /// Lockfile location: the database path plus `.lock`.
    public let lockURL: URL

    private let stateLock = NSLock()
    private var descriptor: Int32 = -1

    /// Creates the lock object for the database at
    /// `databaseURL`. Does not touch the filesystem or acquire
    /// anything; call `tryAcquire()` / `acquireOrThrow()`.
    public init(databaseURL: URL) {
        self.lockURL = URL(
            fileURLWithPath: databaseURL.path + ".lock"
        )
    }

    deinit {
        release()
    }

    /// Whether this instance currently holds the lock.
    public var isHeld: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return descriptor >= 0
    }

    /// Attempts to acquire the lock without blocking.
    /// Returns true when this instance holds it afterwards
    /// (including when it already did), false when another
    /// process (or another `DatabaseLock` instance) holds it.
    /// Throws `StoreError.sqlite` only for filesystem failures
    /// (directory cannot be created, lockfile is a symlink,
    /// permission denied, ...).
    @discardableResult
    public func tryAcquire() throws -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if descriptor >= 0 {
            return true
        }
        let directory = lockURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw StoreError.sqlite(
                "could not create database directory "
                    + "\(directory.path): "
                    + error.localizedDescription
            )
        }
        // Phase 34 (HIGH-S1): an already-existing
        // directory may be looser than 0700; tighten
        // through an O_NOFOLLOW descriptor before the
        // lockfile (and, in the usual app/CLI order,
        // the database + WAL) are created inside it.
        // Best-effort, mirroring DownloadStore.
        let directoryDescriptor = open(
            directory.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW
        )
        if directoryDescriptor >= 0 {
            _ = fchmod(
                directoryDescriptor, mode_t(0o700)
            )
            close(directoryDescriptor)
        }
        // O_NOFOLLOW: a planted symlink at the lockfile path
        // must fail, never redirect the lock (or the 0600
        // creation) onto another file.
        let fd = open(
            lockURL.path,
            O_RDWR | O_CREAT | O_NOFOLLOW,
            mode_t(0o600)
        )
        guard fd >= 0 else {
            throw StoreError.sqlite(
                "could not open database lockfile "
                    + "\(lockURL.path): "
                    + String(cString: strerror(errno))
            )
        }
        // Phase 32: the opened entry must be a regular
        // file (O_NOFOLLOW already refuses symlinks; this
        // refuses FIFOs/devices planted at the path), and
        // an existing lockfile with loose permissions is
        // tightened to owner-only.
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG
        else {
            close(fd)
            throw StoreError.sqlite(
                "database lockfile \(lockURL.path) "
                    + "is not a regular file"
            )
        }
        _ = fchmod(fd, mode_t(0o600))
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            close(fd)
            if code == EWOULDBLOCK {
                return false
            }
            throw StoreError.sqlite(
                "could not lock database lockfile "
                    + "\(lockURL.path): "
                    + String(cString: strerror(code))
            )
        }
        descriptor = fd
        return true
    }

    /// Acquires the lock or throws
    /// `StoreError.databaseLocked` with a message naming the
    /// lockfile, for callers that must not run without it.
    public func acquireOrThrow() throws {
        if try !tryAcquire() {
            throw StoreError.databaseLocked(lockURL.path)
        }
    }

    /// Releases the lock. Idempotent; also called from
    /// `deinit`. The lockfile itself is left in place (it is
    /// the lock, not a flag — deleting it while another
    /// process waits would break mutual exclusion).
    public func release() {
        stateLock.lock()
        let fd = descriptor
        descriptor = -1
        stateLock.unlock()
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
        }
    }
}
