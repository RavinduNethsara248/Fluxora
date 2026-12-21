import Darwin
import Foundation
import SQLite3

/// SQLite-backed persistence for downloads and their segments.
///
/// Thread safety: every operation is serialized on `lock`
/// (recursive, so public methods may compose). One store instance
/// may be shared across the engine's concurrent segment tasks.
///
/// Durability choices, deliberate for crash recovery:
/// - WAL journal mode, so a crash mid-write cannot corrupt the
///   database and readers are not blocked by the writer.
/// - `synchronous = FULL`, so a committed segment-progress update
///   survives power loss, not just process death. The cost is one
///   fsync per progress record; the engine throttles those.
/// - Foreign keys on; segment rows cascade-delete with their
///   download.
///
/// Schema is versioned with `PRAGMA user_version`. Version 1
/// (Phase 5) added downloads/segments; version 2 (Phase 6) adds
/// queue columns (priority, queue_sequence, scheduled_start_at,
/// retry_count, next_retry_at) via ALTER TABLE, preserving
/// existing rows. A newer version is refused rather than guessed
/// at. Future migrations extend `migrate()`.
///
/// `@unchecked Sendable` justification: the SQLite handle and all
/// mutable state are touched only while holding `lock`.
public final class DownloadStore: @unchecked Sendable {
    /// Current schema version this build creates and understands.
    public static let schemaVersion = 2

    /// Database file location.
    public let url: URL

    private let lock = NSRecursiveLock()
    private var db: OpaquePointer?
    private var isClosed = false

    /// Default database location:
    /// `~/Library/Application Support/Fluxora/fluxora.sqlite3`.
    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Fluxora", isDirectory: true)
            .appendingPathComponent("fluxora.sqlite3")
    }

    /// Opens (creating if needed) the database at `url`, creating
    /// parent directories, and migrates the schema to the current
    /// version.
    public init(url: URL) throws {
        self.url = url
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw StoreError.sqlite(
                "could not create database directory \(directory.path): \(error.localizedDescription)"
            )
        }
        // Phase 34 (HIGH-S1): tighten the directory to
        // 0700 through a descriptor BEFORE sqlite opens
        // anything, so the database/WAL are never
        // reachable by other users even for the instant
        // between sqlite creating them (umask default,
        // typically 0644) and the old post-open chmod.
        // O_NOFOLLOW on the leaf: a symlinked database
        // directory is refused rather than chmodding
        // (setAttributes-by-path followed it) and
        // storing history in the target. Best-effort
        // fchmod only: a volume without POSIX
        // permissions must not block opening the store.
        try Self.tightenDirectory(directory)
        // Phase 34 (HIGH-S1): pre-create the database
        // file itself 0600 (O_EXCL semantics via
        // O_CREAT + fchmod on the pinned descriptor)
        // before sqlite3_open, closing the same race
        // for the main file. A symlink or non-regular
        // entry at the database path is refused —
        // sqlite would have followed it. An existing
        // database is tightened to 0600 here too.
        // The -wal/-shm sidecars sqlite creates inherit
        // protection from the 0700 directory and are
        // tightened after open below.
        try Self.preCreateDatabaseFile(at: url)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard result == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) }
                ?? "sqlite3_open failed (\(result))"
            if let handle { sqlite3_close(handle) }
            throw StoreError.sqlite(message)
        }
        db = handle

        do {
            try exec("PRAGMA journal_mode = WAL;")
            try exec("PRAGMA synchronous = FULL;")
            try exec("PRAGMA foreign_keys = ON;")
            try exec("PRAGMA busy_timeout = 5000;")
            // Phase 32 hardening: never trust schema-
            // embedded SQL (views/triggers in a tampered
            // database file must not execute), and cap
            // page cache / mmap so a hostile header
            // cannot force huge allocations.
            try exec("PRAGMA trusted_schema = OFF;")
            try exec("PRAGMA cache_size = -2000;")
            try exec("PRAGMA mmap_size = 0;")
            try migrate()
            // Phase 22 (M4) + Phase 34 (HIGH-S1):
            // database (pre-created 0600 above) and WAL
            // sidecars owner-only, tightened through
            // O_NOFOLLOW descriptors instead of
            // setAttributes-by-path (which follows a
            // swapped-in symlink). Best-effort.
            for suffix in ["", "-wal", "-shm"] {
                Self.tightenFile(
                    atPath: url.path + suffix
                )
            }
        } catch {
            sqlite3_close(handle)
            db = nil
            throw error
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    /// Closes the database. Further use throws `StoreError.closed`.
    /// Idempotent.
    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
        isClosed = true
    }

    // MARK: Schema

    private func migrate() throws {
        let version = try queryInt("PRAGMA user_version;")
        if version == Self.schemaVersion {
            return
        }
        guard version < Self.schemaVersion else {
            throw StoreError.unsupportedSchemaVersion(version)
        }
        // Migrations run in one transaction, bumping user_version
        // only at the end, so a crash mid-migration leaves the old
        // version intact and the migration simply re-runs. A fresh
        // database (version 0) creates the v1 tables and then
        // applies the v2 ALTERs, ending with identical column
        // order to a migrated v1 database.
        try transaction {
            if version < 1 {
                try exec("""
                    CREATE TABLE IF NOT EXISTS downloads (
                        id TEXT PRIMARY KEY,
                        url TEXT NOT NULL,
                        final_url TEXT,
                        filename TEXT NOT NULL,
                        destination_directory TEXT NOT NULL,
                        partial_path TEXT,
                        final_path TEXT,
                        total_bytes INTEGER,
                        etag TEXT,
                        last_modified TEXT,
                        state TEXT NOT NULL,
                        segments_used INTEGER NOT NULL,
                        expected_sha256 TEXT,
                        sha256_hex TEXT,
                        created_at REAL NOT NULL,
                        updated_at REAL NOT NULL,
                        error_description TEXT
                    );
                    """)
                try exec("""
                    CREATE TABLE IF NOT EXISTS segments (
                        download_id TEXT NOT NULL
                            REFERENCES downloads(id) ON DELETE CASCADE,
                        idx INTEGER NOT NULL,
                        start INTEGER NOT NULL,
                        end INTEGER NOT NULL,
                        completed_bytes INTEGER NOT NULL,
                        state TEXT NOT NULL,
                        PRIMARY KEY (download_id, idx)
                    );
                    """)
                try exec(
                    "CREATE INDEX IF NOT EXISTS idx_segments_download "
                        + "ON segments(download_id);"
                )
            }
            if version < 2 {
                // Phase 6 queue columns. ADD COLUMN with defaults
                // preserves every existing row; pre-queue downloads
                // get priority 0, no schedule, no retries.
                try exec(
                    "ALTER TABLE downloads ADD COLUMN priority "
                        + "INTEGER NOT NULL DEFAULT 0;"
                )
                try exec(
                    "ALTER TABLE downloads ADD COLUMN queue_sequence "
                        + "INTEGER NOT NULL DEFAULT 0;"
                )
                try exec(
                    "ALTER TABLE downloads ADD COLUMN "
                        + "scheduled_start_at REAL;"
                )
                try exec(
                    "ALTER TABLE downloads ADD COLUMN retry_count "
                        + "INTEGER NOT NULL DEFAULT 0;"
                )
                try exec(
                    "ALTER TABLE downloads ADD COLUMN next_retry_at REAL;"
                )
                // Backfill FIFO order for pre-existing rows from
                // insertion order (rowid).
                try exec(
                    "UPDATE downloads SET queue_sequence = rowid "
                        + "WHERE queue_sequence = 0;"
                )
                try exec(
                    "CREATE INDEX IF NOT EXISTS idx_downloads_queue "
                        + "ON downloads(state, priority DESC, "
                        + "queue_sequence ASC);"
                )
            }
            try exec("PRAGMA user_version = \(Self.schemaVersion);")
        }
    }

    /// Schema version of the open database.
    public func currentSchemaVersion() throws -> Int {
        try withLock { try queryInt("PRAGMA user_version;") }
    }

    // MARK: Downloads CRUD

    public func insertDownload(_ record: DownloadRecord) throws {
        try Self.validate(record)
        try withLock {
            try insertRowLocked(record)
        }
    }

    /// Phase 32 store hardening: reject records whose
    /// fields cannot be legitimate before they reach
    /// SQL, so a buggy/tampered caller cannot persist
    /// negative sizes, absurd segment counts, non-finite
    /// dates, or unbounded text that later readers must
    /// trust. Throws `StoreError.corruptRecord`.
    static func validate(_ record: DownloadRecord) throws {
        func corrupt(_ field: String) -> StoreError {
            .corruptRecord("invalid \(field) for download "
                + record.id.uuidString)
        }
        // Caps are generous on purpose: the store must
        // round-trip hostile text exactly (parameterized
        // SQL); sanitization is the engine's job at
        // finalize. These bounds only stop unbounded
        // blobs, they do not judge content.
        guard !record.url.isEmpty, record.url.count <= 65_536
        else { throw corrupt("url") }
        guard !record.filename.isEmpty,
              record.filename.count <= 65_536
        else { throw corrupt("filename") }
        guard !record.destinationDirectory.isEmpty,
              record.destinationDirectory.count <= 65_536
        else { throw corrupt("destinationDirectory") }
        if let total = record.totalBytes, total < 0 {
            throw corrupt("totalBytes")
        }
        guard (0...1024).contains(record.segmentsUsed)
        else { throw corrupt("segmentsUsed") }
        guard record.retryCount >= 0,
              record.retryCount <= 100_000
        else { throw corrupt("retryCount") }
        guard record.createdAt.timeIntervalSince1970.isFinite,
              record.updatedAt.timeIntervalSince1970.isFinite
        else { throw corrupt("dates") }
        for text in [
            record.finalURL, record.partialPath,
            record.finalPath, record.etag,
            record.lastModified, record.expectedSHA256,
            record.sha256Hex, record.errorDescription,
        ] {
            if let text, text.count > 65_536 {
                throw corrupt("text field")
            }
        }
    }

    /// Insert assuming the store lock is held (composable
    /// inside `saveRecordAndPlan`'s transaction).
    private func insertRowLocked(
        _ record: DownloadRecord
    ) throws {
        var stored = record
        if stored.queueSequence == 0 {
            // Assign the next FIFO sequence atomically under
            // the store lock; enqueue order is then exact even
            // when createdAt timestamps tie.
            stored.queueSequence = Int64(try queryInt(
                "SELECT COALESCE(MAX(queue_sequence), 0) + 1 "
                    + "FROM downloads;"
            ))
        }
        try run(
            """
            INSERT INTO downloads (
                id, url, final_url, filename, destination_directory,
                partial_path, final_path, total_bytes, etag,
                last_modified, state, segments_used, expected_sha256,
                sha256_hex, created_at, updated_at, error_description,
                priority, queue_sequence, scheduled_start_at,
                retry_count, next_retry_at
            ) VALUES (
                ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?,
                ?, ?, ?, ?, ?
            );
            """,
            bindings: downloadBindings(stored)
        )
    }

    /// Replaces the whole row. `updatedAt` is stamped here so
    /// callers cannot forget it.
    public func updateDownload(_ record: DownloadRecord) throws {
        try Self.validate(record)
        try withLock {
            try updateRowLocked(record)
        }
    }

    /// Whole-row update assuming the store lock is held;
    /// `updatedAt` is stamped here.
    private func updateRowLocked(
        _ record: DownloadRecord
    ) throws {
        var stamped = record
        stamped.updatedAt = Date()
        try run(
            """
            UPDATE downloads SET
                url = ?, final_url = ?, filename = ?,
                destination_directory = ?, partial_path = ?,
                final_path = ?, total_bytes = ?, etag = ?,
                last_modified = ?, state = ?, segments_used = ?,
                expected_sha256 = ?, sha256_hex = ?,
                created_at = ?, updated_at = ?, error_description = ?,
                priority = ?, queue_sequence = ?,
                scheduled_start_at = ?, retry_count = ?,
                next_retry_at = ?
            WHERE id = ?;
            """,
            bindings: Array(downloadBindings(stamped).dropFirst())
                + [.text(stamped.id.uuidString)]
        )
    }

    /// Phase 22 (M13): persists a download record and its
    /// segment plan in ONE transaction, so a crash can never
    /// leave a new record pointing at a stale plan (or a new
    /// plan under an old record). Inserts the record when it
    /// does not exist yet, updates it otherwise; the plan
    /// replaces any previous segments. An empty plan is
    /// allowed (sequential history); a non-empty plan must
    /// tile `record.totalBytes` exactly
    /// (`SegmentPlanValidator`) or nothing is written and
    /// `StoreError.corruptRecord` is thrown.
    public func saveRecordAndPlan(
        _ record: DownloadRecord,
        segments: [SegmentRecord]
    ) throws {
        try Self.validate(record)
        if !segments.isEmpty {
            guard let totalBytes = record.totalBytes,
                  SegmentPlanValidator.isValid(
                      segments: segments,
                      totalBytes: totalBytes,
                      downloadID: record.id
                  )
            else {
                throw StoreError.corruptRecord(
                    "segment plan does not tile totalBytes "
                        + "for download \(record.id.uuidString)"
                )
            }
        }
        try withLock {
            try transaction {
                var exists = false
                try query(
                    "SELECT id FROM downloads WHERE id = ?;",
                    bindings: [.text(record.id.uuidString)]
                ) { _ in exists = true }
                if exists {
                    try updateRowLocked(record)
                } else {
                    try insertRowLocked(record)
                }
                try run(
                    "DELETE FROM segments WHERE download_id = ?;",
                    bindings: [.text(record.id.uuidString)]
                )
                for segment in segments {
                    try insertSegment(segment)
                }
            }
        }
    }

    public func download(id: UUID) throws -> DownloadRecord? {
        try withLock {
            let rows = try queryDownloads(
                "SELECT * FROM downloads WHERE id = ?;",
                bindings: [.text(id.uuidString)]
            )
            return rows.first
        }
    }

    /// All downloads, most recently updated first.
    public func allDownloads() throws -> [DownloadRecord] {
        try withLock {
            try queryDownloads(
                "SELECT * FROM downloads ORDER BY updated_at DESC, created_at DESC;",
                bindings: []
            )
        }
    }

    /// Phase 34 (L4): downloads in any of `states`,
    /// most recently updated first — the indexed
    /// (`idx_downloads_queue` on state) replacement
    /// for `allDownloads().filter { ... }` full-table
    /// scans. Empty `states` returns [] without
    /// querying. Duplicate states are deduplicated.
    public func downloads(
        inStates states: [StoredDownloadState]
    ) throws -> [DownloadRecord] {
        var seen: Set<String> = []
        let unique = states.filter {
            seen.insert($0.rawValue).inserted
        }
        guard !unique.isEmpty else { return [] }
        let placeholders = unique
            .map { _ in "?" }
            .joined(separator: ", ")
        return try withLock {
            try queryDownloads(
                "SELECT * FROM downloads WHERE state IN "
                    + "(\(placeholders)) "
                    + "ORDER BY updated_at DESC, "
                    + "created_at DESC;",
                bindings: unique.map { .text($0.rawValue) }
            )
        }
    }

    /// Phase 34 (L4): every recorded partial path,
    /// for orphan-partial sweeps that previously
    /// decoded the whole table via `allDownloads()`
    /// just to collect this column.
    public func referencedPartialPaths() throws -> Set<String> {
        try withLock {
            var paths: Set<String> = []
            try query(
                "SELECT partial_path FROM downloads "
                    + "WHERE partial_path IS NOT NULL;",
                bindings: []
            ) { statement in
                if let path = columnText(statement, 0) {
                    paths.insert(path)
                }
            }
            return paths
        }
    }

    // MARK: File-permission hardening (Phase 34)

    /// 0700 on `directory` via an O_NOFOLLOW
    /// descriptor. Throws when the leaf is a symlink
    /// or not a directory (refusing to store history
    /// through a planted link); the fchmod itself is
    /// best-effort for volumes without POSIX
    /// permissions. Parent components may still be
    /// symlinks (e.g. /tmp -> /private/tmp in tests):
    /// O_NOFOLLOW applies to the leaf only.
    private static func tightenDirectory(
        _ directory: URL
    ) throws {
        let descriptor = open(
            directory.path,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW
        )
        guard descriptor >= 0 else {
            throw StoreError.sqlite(
                "database directory \(directory.path) "
                    + "is not a real directory: "
                    + String(cString: strerror(errno))
            )
        }
        _ = fchmod(descriptor, mode_t(0o700))
        Darwin.close(descriptor)
    }

    /// Creates `url` 0600 if absent and tightens it
    /// to 0600 if present, refusing symlinks and
    /// non-regular entries. Throws `StoreError.sqlite`
    /// on refusal/failure: opening a database through
    /// a planted symlink must never proceed.
    private static func preCreateDatabaseFile(
        at url: URL
    ) throws {
        let descriptor = open(
            url.path,
            O_RDWR | O_CREAT | O_NOFOLLOW,
            mode_t(0o600)
        )
        guard descriptor >= 0 else {
            throw StoreError.sqlite(
                "could not create database file "
                    + "\(url.path): "
                    + String(cString: strerror(errno))
            )
        }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG
        else {
            throw StoreError.sqlite(
                "database path \(url.path) is not a "
                    + "regular file"
            )
        }
        _ = fchmod(descriptor, mode_t(0o600))
    }

    /// Best-effort 0600 on an existing regular file
    /// via O_NOFOLLOW descriptor; absent sidecars and
    /// symlinks are left alone.
    private static func tightenFile(atPath path: String) {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return }
        var info = stat()
        if fstat(descriptor, &info) == 0,
           info.st_mode & S_IFMT == S_IFREG {
            _ = fchmod(descriptor, mode_t(0o600))
        }
        Darwin.close(descriptor)
    }

    /// Queued downloads in start order: priority descending, then
    /// FIFO queue sequence. Eligibility (scheduled start / retry
    /// backoff) is the caller's check via
    /// `DownloadRecord.isQueueEligible(at:)`, so a not-yet-eligible
    /// high-priority item does not block eligible lower-priority
    /// work behind it.
    public func queuedDownloads() throws -> [DownloadRecord] {
        try withLock {
            try queryDownloads(
                """
                SELECT * FROM downloads WHERE state = 'queued'
                ORDER BY priority DESC, queue_sequence ASC,
                    created_at ASC, id ASC;
                """,
                bindings: []
            )
        }
    }

    /// Downloads whose ID starts with `prefix` (case-insensitive,
    /// hex digits and dashes only). Used for CLI short-ID lookup;
    /// an ambiguous prefix returns more than one record and the
    /// caller must refuse to guess.
    public func downloads(idPrefix prefix: String) throws -> [DownloadRecord] {
        let cleaned = prefix.lowercased()
        guard !cleaned.isEmpty,
              cleaned.allSatisfy({ $0.isHexDigit || $0 == "-" })
        else { return [] }
        return try withLock {
            try queryDownloads(
                "SELECT * FROM downloads WHERE lower(id) LIKE ? "
                    + "ORDER BY updated_at DESC;",
                bindings: [.text(cleaned + "%")]
            )
        }
    }

    /// Deletes the record and (via cascade) its segments. Does not
    /// touch files; the engine owns partial/final file cleanup.
    public func deleteDownload(id: UUID) throws {
        try withLock {
            try run(
                "DELETE FROM downloads WHERE id = ?;",
                bindings: [.text(id.uuidString)]
            )
        }
    }

    // MARK: Segments

    /// Atomically replaces the segment plan for a download. The
    /// plan is persisted before any segment request is made.
    public func replaceSegments(
        downloadID: UUID,
        segments: [SegmentRecord]
    ) throws {
        try withLock {
            try transaction {
                try run(
                    "DELETE FROM segments WHERE download_id = ?;",
                    bindings: [.text(downloadID.uuidString)]
                )
                for segment in segments {
                    try insertSegment(segment)
                }
            }
        }
    }

    public func segments(downloadID: UUID) throws -> [SegmentRecord] {
        try withLock {
            var result: [SegmentRecord] = []
            try query(
                """
                SELECT download_id, idx, start, end, completed_bytes, state
                FROM segments WHERE download_id = ? ORDER BY idx ASC;
                """,
                bindings: [.text(downloadID.uuidString)]
            ) { statement in
                guard let idText = columnText(statement, 0),
                      let id = UUID(uuidString: idText),
                      let stateText = columnText(statement, 5),
                      let state = StoredSegmentState(rawValue: stateText)
                else {
                    throw StoreError.corruptRecord("segment row")
                }
                let index = sqlite3_column_int64(statement, 1)
                let start = sqlite3_column_int64(statement, 2)
                let end = sqlite3_column_int64(statement, 3)
                let completed = sqlite3_column_int64(statement, 4)
                // Phase 32: out-of-range segment rows are
                // corrupt at decode time (plan tiling is
                // still validated by the engine on resume).
                guard index >= 0, index <= 1024,
                      start >= 0, end > start,
                      completed >= 0,
                      completed <= end - start
                else {
                    throw StoreError.corruptRecord(
                        "segment row out of range"
                    )
                }
                result.append(SegmentRecord(
                    downloadID: id,
                    index: Int(index),
                    start: start,
                    end: end,
                    completedBytes: completed,
                    state: state
                ))
            }
            return result
        }
    }

    /// Records per-segment progress. Callers must have written and
    /// synchronized those bytes to the partial file first; this is
    /// the "recorded" half of the write-then-record invariant.
    ///
    /// Phase 32 (H4): state is monotonic IN SQL. Work-
    /// stealing parts persist after releasing the
    /// coordinator lock, so a victim's `pending` write can
    /// land after a thief's `completed` write for the same
    /// segment; the old unconditional `state = ?` flipped
    /// completed back to pending, the plan validator then
    /// rejected the plan, and resume discarded the whole
    /// partial. Now, in one atomic UPDATE:
    /// - `completed_bytes` never regresses (MAX) and is
    ///   clamped to the segment length;
    /// - `completed` never flips back to `pending`;
    /// - state becomes `completed` exactly when recorded
    ///   bytes reach the segment length (a caller claiming
    ///   completion early cannot create the inconsistent
    ///   completed-but-short row the validator rejects,
    ///   and a full-length pending write self-heals).
    /// (A restart replaces the whole plan.)
    public func updateSegmentProgress(
        downloadID: UUID,
        index: Int,
        completedBytes: Int64,
        state: StoredSegmentState
    ) throws {
        _ = state // derived from bytes in SQL (see above)
        try withLock {
            try run(
                """
                UPDATE segments SET
                    completed_bytes = MIN(
                        end - start,
                        MAX(completed_bytes, ?)
                    ),
                    state = CASE
                        WHEN state = 'completed'
                            THEN 'completed'
                        WHEN MIN(
                                end - start,
                                MAX(completed_bytes, ?)
                            ) >= end - start
                            THEN 'completed'
                        ELSE 'pending'
                    END
                WHERE download_id = ? AND idx = ?;
                """,
                bindings: [
                    .int(completedBytes),
                    .int(completedBytes),
                    .text(downloadID.uuidString),
                    .int(Int64(index)),
                ]
            )
        }
    }

    /// Total recorded completed bytes across a download's segments.
    public func recordedProgress(downloadID: UUID) throws -> Int64 {
        try segments(downloadID: downloadID)
            .reduce(0) { $0 + $1.completedBytes }
    }

    // MARK: Crash recovery

    /// Flips downloads left in `downloading`/`verifying` by a dead
    /// process to `paused` and returns them. Their partial files
    /// and recorded segment progress are kept; nothing is trusted
    /// beyond the recorded `completedBytes`. Safe to call on every
    /// launch: with no interrupted downloads it returns [].
    ///
    /// Note: this assumes one Fluxora process owns the database at
    /// a time. A second live process calling this would pause the
    /// first process's in-flight downloads in the record (their
    /// transfers would still finish and overwrite the state).
    /// Single-owner is the Phase 5 contract; see Docs/PERSISTENCE.md.
    @discardableResult
    public func recoverInterrupted() throws -> [DownloadRecord] {
        try withLock {
            let interrupted = try queryDownloads(
                """
                SELECT * FROM downloads
                WHERE state IN ('downloading', 'verifying')
                ORDER BY updated_at DESC;
                """,
                bindings: []
            )
            guard !interrupted.isEmpty else { return [] }
            let now = Date().timeIntervalSince1970
            try run(
                """
                UPDATE downloads SET state = 'paused', updated_at = ?
                WHERE state IN ('downloading', 'verifying');
                """,
                bindings: [.double(now)]
            )
            return interrupted.map { record in
                var recovered = record
                recovered.state = .paused
                recovered.updatedAt = Date(timeIntervalSince1970: now)
                return recovered
            }
        }
    }

    // MARK: Row mapping

    private func downloadBindings(_ record: DownloadRecord) -> [Binding] {
        [
            .text(record.id.uuidString),
            .text(record.url),
            .optionalText(record.finalURL),
            .text(record.filename),
            .text(record.destinationDirectory),
            .optionalText(record.partialPath),
            .optionalText(record.finalPath),
            .optionalInt(record.totalBytes),
            .optionalText(record.etag),
            .optionalText(record.lastModified),
            .text(record.state.rawValue),
            .int(Int64(record.segmentsUsed)),
            .optionalText(record.expectedSHA256),
            .optionalText(record.sha256Hex),
            .double(record.createdAt.timeIntervalSince1970),
            .double(record.updatedAt.timeIntervalSince1970),
            .optionalText(record.errorDescription),
            .int(Int64(record.priority)),
            .int(record.queueSequence),
            .optionalDouble(
                record.scheduledStartAt?.timeIntervalSince1970
            ),
            .int(Int64(record.retryCount)),
            .optionalDouble(record.nextRetryAt?.timeIntervalSince1970),
        ]
    }

    private func queryDownloads(
        _ sql: String,
        bindings: [Binding]
    ) throws -> [DownloadRecord] {
        var result: [DownloadRecord] = []
        try query(sql, bindings: bindings) { statement in
            result.append(try decodeDownload(statement))
        }
        return result
    }

    /// Decodes `SELECT *` in schema column order (v1 columns
    /// 0-16, v2 queue columns 17-21 appended by ALTER TABLE; a
    /// fresh v2 database is built the same way, so the order is
    /// identical). A future migration that changes column order
    /// must update this decoder in the same change.
    private func decodeDownload(
        _ statement: OpaquePointer
    ) throws -> DownloadRecord {
        guard let idText = columnText(statement, 0),
              let id = UUID(uuidString: idText),
              let url = columnText(statement, 1),
              let filename = columnText(statement, 3),
              let directory = columnText(statement, 4),
              let stateText = columnText(statement, 10),
              let state = StoredDownloadState(rawValue: stateText)
        else {
            throw StoreError.corruptRecord("download row")
        }
        // Phase 32: a tampered/corrupt row with negative
        // sizes or non-finite dates is corrupt, not a
        // record callers must defensively re-check.
        let totalBytes = columnOptionalInt(statement, 7)
        let segmentsUsed = sqlite3_column_int64(statement, 11)
        let created = sqlite3_column_double(statement, 14)
        let updated = sqlite3_column_double(statement, 15)
        let retryCount = sqlite3_column_int64(statement, 20)
        guard totalBytes.map({ $0 >= 0 }) ?? true,
              (0...1024).contains(segmentsUsed),
              created.isFinite, updated.isFinite,
              retryCount >= 0, retryCount <= 100_000,
              !url.isEmpty, !filename.isEmpty,
              !directory.isEmpty
        else {
            throw StoreError.corruptRecord(
                "download row out of range"
            )
        }
        return DownloadRecord(
            id: id,
            url: url,
            finalURL: columnText(statement, 2),
            filename: filename,
            destinationDirectory: directory,
            partialPath: columnText(statement, 5),
            finalPath: columnText(statement, 6),
            totalBytes: totalBytes,
            etag: columnText(statement, 8),
            lastModified: columnText(statement, 9),
            state: state,
            segmentsUsed: Int(segmentsUsed),
            expectedSHA256: columnText(statement, 12),
            sha256Hex: columnText(statement, 13),
            createdAt: Date(timeIntervalSince1970: created),
            updatedAt: Date(timeIntervalSince1970: updated),
            errorDescription: columnText(statement, 16),
            priority: Int(sqlite3_column_int64(statement, 17)),
            queueSequence: sqlite3_column_int64(statement, 18),
            scheduledStartAt: columnOptionalDouble(statement, 19).map {
                Date(timeIntervalSince1970: $0)
            },
            retryCount: Int(retryCount),
            nextRetryAt: columnOptionalDouble(statement, 21).map {
                Date(timeIntervalSince1970: $0)
            }
        )
    }

    private func insertSegment(_ segment: SegmentRecord) throws {
        try run(
            """
            INSERT INTO segments (
                download_id, idx, start, end, completed_bytes, state
            ) VALUES (?, ?, ?, ?, ?, ?);
            """,
            bindings: [
                .text(segment.downloadID.uuidString),
                .int(Int64(segment.index)),
                .int(segment.start),
                .int(segment.end),
                .int(segment.completedBytes),
                .text(segment.state.rawValue),
            ]
        )
    }

    // MARK: SQLite plumbing

    private enum Binding {
        case text(String)
        case optionalText(String?)
        case int(Int64)
        case optionalInt(Int64?)
        case double(Double)
        case optionalDouble(Double?)
    }

    private func withLock<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed, db != nil else { throw StoreError.closed }
        return try body()
    }

    private func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE;")
        do {
            try body()
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    private func exec(_ sql: String) throws {
        guard let db else { throw StoreError.closed }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) }
                ?? String(cString: sqlite3_errmsg(db))
            if let errorMessage { sqlite3_free(errorMessage) }
            throw StoreError.sqlite(message)
        }
    }

    private func queryInt(_ sql: String) throws -> Int {
        var value = 0
        try query(sql, bindings: []) { statement in
            value = Int(sqlite3_column_int64(statement, 0))
        }
        return value
    }

    private func run(_ sql: String, bindings: [Binding]) throws {
        try query(sql, bindings: bindings) { _ in }
    }

    /// Prepares, binds, and steps a statement, invoking `row` for
    /// each result row. The statement is always finalized.
    private func query(
        _ sql: String,
        bindings: [Binding],
        row: (OpaquePointer) throws -> Void
    ) throws {
        guard let db else { throw StoreError.closed }
        var statement: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard prepareResult == SQLITE_OK, let statement else {
            throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }

        // SQLITE_TRANSIENT: SQLite copies bound text before return.
        let transient = unsafeBitCast(
            -1, to: sqlite3_destructor_type.self
        )
        for (offset, binding) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let bindResult: Int32
            switch binding {
            case .text(let value):
                bindResult = sqlite3_bind_text(
                    statement, index, value, -1, transient
                )
            case .optionalText(let value):
                if let value {
                    bindResult = sqlite3_bind_text(
                        statement, index, value, -1, transient
                    )
                } else {
                    bindResult = sqlite3_bind_null(statement, index)
                }
            case .int(let value):
                bindResult = sqlite3_bind_int64(statement, index, value)
            case .optionalInt(let value):
                if let value {
                    bindResult = sqlite3_bind_int64(statement, index, value)
                } else {
                    bindResult = sqlite3_bind_null(statement, index)
                }
            case .double(let value):
                bindResult = sqlite3_bind_double(statement, index, value)
            case .optionalDouble(let value):
                if let value {
                    bindResult = sqlite3_bind_double(
                        statement, index, value
                    )
                } else {
                    bindResult = sqlite3_bind_null(statement, index)
                }
            }
            guard bindResult == SQLITE_OK else {
                throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
            }
        }

        while true {
            let stepResult = sqlite3_step(statement)
            switch stepResult {
            case SQLITE_ROW:
                try row(statement)
            case SQLITE_DONE:
                return
            default:
                throw StoreError.sqlite(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private func columnText(
        _ statement: OpaquePointer,
        _ index: Int32
    ) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let pointer = sqlite3_column_text(statement, index)
        else { return nil }
        return String(cString: pointer)
    }

    private func columnOptionalDouble(
        _ statement: OpaquePointer,
        _ index: Int32
    ) -> Double? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL
        else { return nil }
        return sqlite3_column_double(statement, index)
    }

    private func columnOptionalInt(
        _ statement: OpaquePointer,
        _ index: Int32
    ) -> Int64? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL
        else { return nil }
        return sqlite3_column_int64(statement, index)
    }
}
