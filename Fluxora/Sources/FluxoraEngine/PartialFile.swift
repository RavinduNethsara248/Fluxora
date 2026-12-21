import Darwin
import Foundation

/// Phase 22 (M2): partial-file creation/opening that never
/// follows a symlink.
///
/// Before this, partials were created with
/// `FileManager.createFile` and reopened with
/// `FileHandle(forWritingTo:)`, both of which follow symlinks:
/// anything that could plant a symlink at the (predictable, in
/// the resumable engine) partial path could redirect download
/// bytes onto an arbitrary user-writable file, and segment
/// writes at offsets would corrupt it. Now:
///
/// - new partials are created `O_CREAT|O_EXCL|O_NOFOLLOW`
///   with mode 0600 — an existing entry (symlink or not) is a
///   collision, never silently adopted;
/// - reopening an existing partial uses `O_NOFOLLOW` plus an
///   `fstat` regular-file check on the opened descriptor, so
///   the checked file is the written file (no TOCTOU gap);
/// - the resumable engine's deterministic path, which may
///   legitimately hold a previous partial, goes through
///   `openOrCreateTruncating`: a regular file is truncated in
///   place, a symlink is unlinked (the link itself, never its
///   target) and recreated as a fresh regular file, and any
///   other file type is a hard failure.
/// Phase 32: the Phase 24 direct `@_silgen_name("fcntl")`
/// binding is REMOVED. `fcntl` is a C variadic function;
/// on Darwin arm64 variadic arguments are passed on the
/// stack, while a fixed-argument Swift binding passes the
/// `fstore_t` pointer in a register — the callee's
/// `va_arg` therefore reads an unrelated stack slot as
/// the pointer. That is undefined behavior: at best a
/// silent no-op/EINVAL, at worst the kernel/libSystem
/// writing `fst_bytesalloc` through a garbage pointer.
/// Swift has no safe way to call a C variadic function
/// that the Darwin overlay does not import, and
/// `posix_fallocate` does not exist on macOS. See
/// `preallocateBestEffort` for what replaces it.

enum PartialFile {
    /// Best-effort block preallocation — Phase 32:
    /// deliberately a NO-OP (see the variadic-ABI note at
    /// the top of this file). The Phase 24 F_PREALLOCATE
    /// call could not be made safely from Swift, and on
    /// APFS it was a hint the filesystem may ignore
    /// anyway: `truncate` to the full size already
    /// creates a sparse file, segment writes at offsets
    /// allocate on write, and correctness never depended
    /// on preallocation — the disk-space precheck plus
    /// write/synchronize ENOSPC handling (Phase 32:
    /// resumable, progress kept) are the mechanisms.
    /// The only loss is possible fragmentation on
    /// HFS+/exFAT destinations. The API is kept so call
    /// sites and their failure semantics are unchanged;
    /// if a safe binding ever exists (a tiny C shim is
    /// out of scope under zero-dependencies/CLT), this is
    /// the one place to restore it, verifying
    /// `fst_bytesalloc > 0` before claiming allocation.
    static func preallocateBestEffort(
        file: FileHandle,
        totalBytes: Int64
    ) {
        _ = file
        _ = totalBytes
    }

    /// Exact size of a regular file at `url` via `lstat`
    /// (never follows a symlink), or nil when absent /
    /// not regular. Phase 32 final-size assertions use
    /// this so a symlink swapped in at the partial path
    /// cannot satisfy the size check with its target.
    static func regularFileSize(at url: URL) -> Int64? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG
        else { return nil }
        return Int64(info.st_size)
    }

    /// Preallocates (best-effort), truncates to exactly
    /// `totalBytes`, and synchronizes. The Phase 24
    /// replacement for the open-coded
    /// truncate+synchronize at every partial-creation
    /// site; failure semantics are identical (truncate
    /// or synchronize failure throws, preallocation
    /// failure never does).
    static func truncatePreallocating(
        file: FileHandle,
        totalBytes: Int64
    ) throws {
        preallocateBestEffort(
            file: file, totalBytes: totalBytes
        )
        try file.truncate(atOffset: UInt64(totalBytes))
        try file.synchronize()
    }

    /// Creates a brand-new partial file. Throws
    /// `DownloadError.filesystem` when anything already exists
    /// at `url` (including a dangling symlink) or creation
    /// fails for another reason.
    static func createNew(at url: URL) throws -> FileHandle {
        let descriptor = open(
            url.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
            mode_t(0o600)
        )
        guard descriptor >= 0 else {
            throw DownloadError.filesystem(
                "could not create partial file "
                    + "\(url.lastPathComponent): "
                    + String(cString: strerror(errno))
            )
        }
        return FileHandle(
            fileDescriptor: descriptor, closeOnDealloc: true
        )
    }

    /// Opens an existing partial for writing at offsets.
    /// Throws when the path is a symlink, is not a regular
    /// file, or cannot be opened — the caller must never fall
    /// back to following the link.
    static func openExistingForWriting(
        at url: URL
    ) throws -> FileHandle {
        let descriptor = open(url.path, O_WRONLY | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw DownloadError.filesystem(
                "could not open partial file "
                    + "\(url.lastPathComponent): "
                    + String(cString: strerror(errno))
            )
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG
        else {
            close(descriptor)
            throw DownloadError.filesystem(
                "partial file \(url.lastPathComponent) "
                    + "is not a regular file"
            )
        }
        return FileHandle(
            fileDescriptor: descriptor, closeOnDealloc: true
        )
    }

    /// True when `url` exists and is a regular file (checked
    /// with `lstat`, so a symlink to a regular file is false).
    /// Used before trusting a recorded partial on resume.
    static func isRegularFile(at url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_mode & S_IFMT == S_IFREG
    }

    /// Creates or truncates the partial at `url` to exactly
    /// `totalBytes`, synchronized before returning. A symlink
    /// at the path is removed and replaced with a fresh
    /// regular file; its target is never touched. A directory
    /// or other non-regular entry is a hard failure (never
    /// deleted recursively, never written through).
    static func openOrCreateTruncating(
        at url: URL,
        totalBytes: Int64
    ) throws -> FileHandle {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                let file = try openExistingForWriting(at: url)
                do {
                    try truncatePreallocating(
                        file: file, totalBytes: totalBytes
                    )
                } catch {
                    try? file.close()
                    // Phase 32: preserve ENOSPC as
                    // resumable insufficientSpace.
                    throw DownloadError.writeFailure(
                        error,
                        context: "could not create partial file",
                        required: totalBytes
                    )
                }
                return file
            case S_IFLNK:
                // Remove the link itself, then create fresh.
                // If something races in between, createNew's
                // O_EXCL turns it into a failure, not a follow.
                guard unlink(url.path) == 0 else {
                    throw DownloadError.filesystem(
                        "could not remove symlink at partial path "
                            + "\(url.lastPathComponent): "
                            + String(cString: strerror(errno))
                    )
                }
            default:
                throw DownloadError.filesystem(
                    "partial path \(url.lastPathComponent) "
                        + "exists and is not a regular file"
                )
            }
        }
        let file = try createNew(at: url)
        do {
            try truncatePreallocating(
                file: file, totalBytes: totalBytes
            )
        } catch {
            try? file.close()
            throw DownloadError.writeFailure(
                error,
                context: "could not create partial file",
                required: totalBytes
            )
        }
        return file
    }
}
