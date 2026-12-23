import Darwin
import Foundation

/// BUG-04: how the database's parent directory permissions
/// are treated when opening the store / taking the lock.
public enum DatabaseDirectoryPolicy: Sendable {
    /// Fluxora-owned directory (the default Application
    /// Support location): tighten to 0700 even if it
    /// pre-exists looser, so database/WAL sidecars are
    /// never reachable by other users (Phase 34 HIGH-S1).
    case dedicated
    /// User-chosen `--db` location: never change the mode
    /// of a pre-existing directory Fluxora does not own
    /// (it may be a shared folder); a leaf directory we
    /// create ourselves is still made 0700. Database,
    /// lock and sidecar files are tightened either way.
    case preserveExisting
}

/// Shared leaf-directory preparation for lock and store.
/// `mkdir(leaf, 0700)` decides creation atomically:
/// success = we created it (tighten to 0700), EEXIST = it
/// pre-existed (chmod only under `.dedicated`). This
/// avoids the stat-then-create race where another process
/// creates a shared folder between check and chmod.
/// A symlinked or non-directory leaf is refused under
/// both policies via O_NOFOLLOW, before any file is
/// created inside it. `strict` (store) throws on any
/// directory-open failure; non-strict (lock) tolerates
/// opens that fail for other reasons (e.g. a 0300
/// directory) but never ELOOP/ENOTDIR.
enum DatabaseDirectory {
    static func prepare(
        _ directory: URL,
        policy: DatabaseDirectoryPolicy,
        strict: Bool
    ) throws {
        if mkdir(directory.path, mode_t(0o700)) == 0 {
            tighten(directory)
            return
        }
        switch errno {
        case EEXIST:
            break
        case ENOENT:
            // Missing intermediates: create the parent
            // chain, then retry the atomic leaf mkdir.
            do {
                try FileManager.default.createDirectory(
                    at: directory.deletingLastPathComponent(),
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
            if mkdir(directory.path, mode_t(0o700)) == 0 {
                tighten(directory)
                return
            }
            guard errno == EEXIST else {
                throw StoreError.sqlite(
                    "could not create database directory "
                        + "\(directory.path): "
                        + String(cString: strerror(errno))
                )
            }
        default:
            throw StoreError.sqlite(
                "could not create database directory "
                    + "\(directory.path): "
                    + String(cString: strerror(errno))
            )
        }
        // Leaf pre-existed (or raced into existence).
        let descriptor = open(
            directory.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW
        )
        guard descriptor >= 0 else {
            let code = errno
            if strict || code == ELOOP || code == ENOTDIR {
                throw StoreError.sqlite(
                    "database directory \(directory.path) "
                        + "is not a real directory: "
                        + String(cString: strerror(code))
                )
            }
            return
        }
        if policy == .dedicated {
            _ = fchmod(descriptor, mode_t(0o700))
        }
        close(descriptor)
    }

    private static func tighten(_ directory: URL) {
        // We just created the leaf; pin 0700 regardless
        // of umask. Best-effort: mkdir already requested
        // 0700.
        let descriptor = open(
            directory.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW
        )
        if descriptor >= 0 {
            _ = fchmod(descriptor, mode_t(0o700))
            close(descriptor)
        }
    }
}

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

    private let directoryPolicy: DatabaseDirectoryPolicy
    private let stateLock = NSLock()
    private var descriptor: Int32 = -1

    /// Creates the lock object for the database at
    /// `databaseURL`. Does not touch the filesystem or acquire
    /// anything; call `tryAcquire()` / `acquireOrThrow()`.
    public init(
        databaseURL: URL,
        directoryPolicy: DatabaseDirectoryPolicy = .dedicated
    ) {
        self.directoryPolicy = directoryPolicy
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
        // BUG-04 + Phase 34: atomic leaf creation,
        // symlink refusal, policy-conditional chmod.
        try DatabaseDirectory.prepare(
            directory,
            policy: directoryPolicy,
            strict: false
        )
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

    /// BUG-08: classified acquisition outcome, so
    /// callers never conflate "another process holds
    /// the lock" (retry later) with a filesystem
    /// failure (retrying will not help). Fail-closed
    /// either way: only `.acquired` may mutate.
    public func acquireOutcome() -> DatabaseLockOutcome {
        do {
            return try tryAcquire()
                ? .acquired : .heldByOther
        } catch {
            return .filesystemError("\(error)")
        }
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

/// BUG-08: result of `DatabaseLock.acquireOutcome()`.
public enum DatabaseLockOutcome: Equatable, Sendable {
    case acquired
    case heldByOther
    case filesystemError(String)
}
