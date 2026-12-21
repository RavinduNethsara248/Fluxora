import Foundation

// MARK: - Stored state

/// Lifecycle state of a persisted download.
///
/// Store-local on purpose: FluxoraCore's `DownloadState` models the
/// in-memory state machine (inspecting/queued/preparing/downloading/
/// verifying/finalizing/completed/failed/cancelled/retrying), while
/// the store only needs the states that survive a process exit.
/// Mapping: core inspecting/preparing/retrying are recorded as
/// `downloading` once transfer starts (or `queued` before it);
/// core verifying is recorded as `verifying`; the rest map 1:1.
/// `paused` has no Phase 3/4 core equivalent — it is the Phase 5
/// addition that makes resume possible.
public enum StoredDownloadState: String, Sendable, Equatable, CaseIterable {
    /// Record created, transfer not started yet.
    case queued
    /// Transfer in progress (or was, when the process died — see
    /// crash recovery, which flips this to `paused`).
    case downloading
    /// Stopped deliberately (or recovered after a crash); partial
    /// file and per-segment progress are kept for resume.
    case paused
    /// Transfer complete, SHA-256 verification / finalization in
    /// progress when last recorded.
    case verifying
    /// Verified and finalized. Terminal.
    case completed
    /// Failed hard (wrong range, checksum mismatch, ...). Partial
    /// file deleted. Terminal unless the user starts over.
    case failed
    /// Cancelled by the user. Partial file deleted. Terminal.
    case cancelled

    /// Whether `resume` may act on a download in this state.
    public var isResumable: Bool {
        self == .paused || self == .queued
    }

    /// Whether the record is history only (no further action but
    /// `remove`).
    public var isTerminal: Bool {
        self == .completed || self == .failed || self == .cancelled
    }
}

/// State of one persisted segment.
public enum StoredSegmentState: String, Sendable, Equatable {
    /// Not (fully) downloaded yet; `completedBytes` may be > 0.
    case pending
    /// Every byte of the segment is written and recorded.
    case completed
}

// MARK: - Records

/// One persisted download. Dates are stored as REAL epoch seconds
/// in SQLite and exposed as `Date` here.
public struct DownloadRecord: Sendable, Equatable {
    public var id: UUID
    /// URL the user asked for.
    public var url: String
    /// URL after redirects, once known.
    public var finalURL: String?
    /// Intended final filename (sanitized). Updated from the HEAD
    /// probe / GET response when known.
    public var filename: String
    /// Destination directory path.
    public var destinationDirectory: String
    /// Partial file path while incomplete; nil once completed,
    /// failed, or cancelled (the file is gone by then).
    public var partialPath: String?
    /// Final file path once completed.
    public var finalPath: String?
    /// Declared total size when known; nil for unknown-length.
    public var totalBytes: Int64?
    /// ETag validator of the representation being downloaded.
    public var etag: String?
    /// Last-Modified validator when known. (The Phase 3 HEAD probe
    /// does not surface this header, so it is usually nil; the
    /// column exists so a later phase can populate it without a
    /// migration.)
    public var lastModified: String?
    public var state: StoredDownloadState
    /// Segments in the current plan (1 = sequential / single
    /// segment). For a resumed download this is the plan size, so
    /// a restart-from-scratch re-plans with the same count.
    public var segmentsUsed: Int
    /// Caller-supplied expected SHA-256 (lowercase hex), if any.
    public var expectedSHA256: String?
    /// Verified SHA-256 of the completed file.
    public var sha256Hex: String?
    public var createdAt: Date
    public var updatedAt: Date
    /// Last error description (failure, pause-unsupported, or the
    /// transient error that left the download paused/recoverable).
    public var errorDescription: String?
    // MARK: Phase 6 queue fields (schema v2)

    /// Queue priority; higher starts first. Default 0; negative
    /// values are allowed (background downloads).
    public var priority: Int
    /// Monotonic enqueue order assigned by the store on insert
    /// when 0. FIFO tie-break within a priority — `createdAt`
    /// alone can tie at sub-millisecond enqueue rates, which
    /// would make ordering nondeterministic.
    public var queueSequence: Int64
    /// Earliest time a queued download may start (scheduler).
    /// Nil = eligible immediately.
    public var scheduledStartAt: Date?
    /// Queue-level transient retries already consumed.
    public var retryCount: Int
    /// Earliest time the next queue-level retry may start
    /// (exponential backoff). Nil = no retry pending.
    public var nextRetryAt: Date?

    public init(
        id: UUID = UUID(),
        url: String,
        finalURL: String? = nil,
        filename: String,
        destinationDirectory: String,
        partialPath: String? = nil,
        finalPath: String? = nil,
        totalBytes: Int64? = nil,
        etag: String? = nil,
        lastModified: String? = nil,
        state: StoredDownloadState = .queued,
        segmentsUsed: Int = 1,
        expectedSHA256: String? = nil,
        sha256Hex: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        errorDescription: String? = nil,
        priority: Int = 0,
        queueSequence: Int64 = 0,
        scheduledStartAt: Date? = nil,
        retryCount: Int = 0,
        nextRetryAt: Date? = nil
    ) {
        self.id = id
        self.url = url
        self.finalURL = finalURL
        self.filename = filename
        self.destinationDirectory = destinationDirectory
        self.partialPath = partialPath
        self.finalPath = finalPath
        self.totalBytes = totalBytes
        self.etag = etag
        self.lastModified = lastModified
        self.state = state
        self.segmentsUsed = segmentsUsed
        self.expectedSHA256 = expectedSHA256
        self.sha256Hex = sha256Hex
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.errorDescription = errorDescription
        self.priority = priority
        self.queueSequence = queueSequence
        self.scheduledStartAt = scheduledStartAt
        self.retryCount = retryCount
        self.nextRetryAt = nextRetryAt
    }

    /// Earliest moment a queued download becomes eligible: the
    /// later of its scheduled start and its retry backoff, if
    /// either is set.
    public var queueEligibleAt: Date? {
        switch (scheduledStartAt, nextRetryAt) {
        case (nil, nil): return nil
        case (let scheduled?, nil): return scheduled
        case (nil, let retry?): return retry
        case (let scheduled?, let retry?): return max(scheduled, retry)
        }
    }

    /// Whether a queued download may start at `date`.
    public func isQueueEligible(at date: Date = Date()) -> Bool {
        guard state == .queued else { return false }
        guard let eligibleAt = queueEligibleAt else { return true }
        return eligibleAt <= date
    }

    /// Short identifier for CLI display / prefix matching.
    public var shortID: String {
        String(id.uuidString.prefix(8)).lowercased()
    }
}

/// One persisted segment: half-open range `[start, end)` plus how
/// many of its bytes are written, flushed, and recorded.
///
/// Invariant: `completedBytes` never exceeds bytes actually
/// written and synchronized to the partial file. The engine writes
/// data, synchronizes the file handle, and only then records the
/// new `completedBytes`. Bytes written but not recorded (crash
/// between write and record) are simply re-downloaded and
/// overwritten at the same offsets on resume — safe because the
/// representation is revalidated (ETag/size + If-Range) first.
public struct SegmentRecord: Sendable, Equatable {
    public var downloadID: UUID
    public var index: Int
    /// First byte offset (inclusive).
    public var start: Int64
    /// End byte offset (exclusive).
    public var end: Int64
    /// Bytes of this segment known-good in the partial file,
    /// `0 <= completedBytes <= end - start`.
    public var completedBytes: Int64
    public var state: StoredSegmentState

    public init(
        downloadID: UUID,
        index: Int,
        start: Int64,
        end: Int64,
        completedBytes: Int64 = 0,
        state: StoredSegmentState = .pending
    ) {
        self.downloadID = downloadID
        self.index = index
        self.start = start
        self.end = end
        self.completedBytes = completedBytes
        self.state = state
    }

    /// Exact byte count of this segment.
    public var length: Int64 { end - start }

    /// Bytes still to fetch.
    public var remainingBytes: Int64 { length - completedBytes }

    /// Absolute offset the next resume request starts at.
    public var resumeOffset: Int64 { start + completedBytes }

    public var isComplete: Bool { completedBytes >= length }
}

// MARK: - Store errors

public enum StoreError: Error, Sendable, Equatable, CustomStringConvertible {
    /// SQLite reported an error; associated value is its message.
    case sqlite(String)
    /// Database schema is newer than this build understands.
    case unsupportedSchemaVersion(Int)
    /// A row could not be decoded into a record (corrupt data).
    case corruptRecord(String)
    /// The store was used after `close()`.
    case closed
    /// Another Fluxora process holds the database lock
    /// (Phase 22, M4). Associated value is the lockfile path.
    case databaseLocked(String)

    public var description: String {
        switch self {
        case .sqlite(let message):
            return "database error: \(message)"
        case .unsupportedSchemaVersion(let version):
            return "unsupported database schema version \(version)"
        case .corruptRecord(let detail):
            return "corrupt database record: \(detail)"
        case .closed:
            return "database is closed"
        case .databaseLocked(let path):
            return "another Fluxora process is using the "
                + "database (lock held: \(path))"
        }
    }
}

// MARK: - Segment plan validation (Phase 22, M13)

/// Pure validation of a persisted segment plan before any
/// recorded byte is trusted on resume. A plan is valid only
/// when it tiles `[0, totalBytes)` exactly:
///
/// - non-empty, `totalBytes > 0`;
/// - indices are `0..<count` in order (sorted, no gaps/dupes);
/// - every segment has `start < end`, the first starts at 0,
///   each starts where the previous ended (disjoint, no gaps,
///   no overlaps), and the last ends at `totalBytes`;
/// - `0 <= completedBytes <= length` for every segment;
/// - segment state agrees with progress (`completed` exactly
///   when every byte is recorded);
/// - when `downloadID` is given, every segment belongs to it.
///
/// Anything else means the plan was corrupted or tampered
/// with; the engine deletes the partial and restarts clean
/// rather than combining bytes at untrusted offsets.
public enum SegmentPlanValidator {
    public static func isValid(
        segments: [SegmentRecord],
        totalBytes: Int64,
        downloadID: UUID? = nil
    ) -> Bool {
        guard totalBytes > 0, !segments.isEmpty else {
            return false
        }
        var expectedStart: Int64 = 0
        for (position, segment) in segments.enumerated() {
            if let downloadID, segment.downloadID != downloadID {
                return false
            }
            guard segment.index == position,
                  segment.start == expectedStart,
                  segment.end > segment.start,
                  segment.end <= totalBytes,
                  segment.completedBytes >= 0,
                  segment.completedBytes <= segment.length,
                  (segment.state == .completed)
                      == (segment.completedBytes == segment.length)
            else { return false }
            expectedStart = segment.end
        }
        return expectedStart == totalBytes
    }
}
