import FluxoraCore
import Foundation

// MARK: - Errors

/// Typed failures for the download engines (sequential and segmented).
///
/// Invariant: an incorrect response (error status, truncated body,
/// checksum mismatch, ...) always surfaces as one of these errors and
/// never produces a final file.
public enum DownloadError: Error, Sendable, Equatable {
    /// URL failed validation (scheme, host, credentials, malformed).
    case invalidURL(String)
    /// Caller supplied a malformed expected SHA-256 (not 64 hex chars).
    case invalidExpectedChecksum(String)
    /// Server answered a non-200 HTTP status for the GET request.
    case httpStatus(Int)
    /// Response was not a usable HTTP 200 (e.g. 206 without a Range
    /// request, non-HTTP response, missing headers we require).
    case invalidResponse(String)
    /// Fewer bytes arrived than the declared Content-Length.
    case truncated(expected: Int64, received: Int64)
    /// More bytes arrived than the declared Content-Length.
    case unexpectedSize(expected: Int64, received: Int64)
    /// Completed bytes do not match the expected SHA-256.
    case checksumMismatch(expected: String, actual: String)
    /// The download was cancelled via its handle or task cancellation.
    case cancelled
    /// Known content length exceeds available destination space.
    case insufficientSpace(required: Int64, available: Int64)
    /// Local filesystem failure (create/write/move/directory).
    case filesystem(String)
    /// The download was paused via its handle (Phase 5 resumable
    /// engine). This is not a failure: the partial file and
    /// recorded progress are kept, and `resume(id:)` continues it.
    case paused
    /// Pause was requested for a download that cannot resume
    /// from recorded progress (unknown size / no range
    /// support / weak validator, so it ran sequentially).
    /// BUG-03: the record is left `paused`, not cancelled;
    /// the partial is discarded and Resume restarts from
    /// the beginning under the same record.
    case pauseUnsupported(String)
    /// No persisted download with this ID (or ID prefix).
    case downloadNotFound(String)
    /// The persisted download is in a state that forbids the
    /// requested action (e.g. resuming a completed download).
    case invalidState(String)
    /// Transport failure with no more specific classification.
    /// The associated value is a human-readable description of the
    /// underlying error (kept as a string so the enum stays Sendable
    /// and Equatable).
    case network(String)
}

extension DownloadError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidURL(let reason):
            return "invalid URL: \(reason)"
        case .invalidExpectedChecksum(let value):
            return "invalid expected SHA-256 (need 64 hex characters): \(value)"
        case .httpStatus(let status):
            return "server returned HTTP \(status)"
        case .invalidResponse(let reason):
            return "invalid response: \(reason)"
        case .truncated(let expected, let received):
            return "truncated download: received \(received) of \(expected) bytes"
        case .unexpectedSize(let expected, let received):
            return "unexpected size: received \(received) bytes, declared \(expected)"
        case .checksumMismatch(let expected, let actual):
            return "SHA-256 mismatch: expected \(expected), got \(actual)"
        case .cancelled:
            return "download cancelled"
        case .insufficientSpace(let required, let available):
            return "insufficient disk space: need \(required) bytes, \(available) available"
        case .filesystem(let reason):
            return "filesystem error: \(reason)"
        case .paused:
            return "download paused"
        case .pauseUnsupported(let reason):
            return "pause not supported: \(reason)"
        case .downloadNotFound(let id):
            return "no download found for id \(id)"
        case .invalidState(let reason):
            return "invalid download state: \(reason)"
        case .network(let reason):
            return "network error: \(reason)"
        }
    }
}

/// BUG-05: whether a segment attempt that received its full
/// remaining byte count may be treated as complete despite the
/// error. Only benign transport endings qualify; filesystem,
/// space, integrity and state errors must surface even when
/// every byte arrived, because arrival is not durability.
func partCompletionIsBenign(_ error: DownloadError) -> Bool {
    switch error {
    case .network, .truncated:
        return true
    default:
        return false
    }
}

// MARK: - Metadata

/// Best-effort metadata from probing a URL (HEAD, with a ranged
/// GET probe as fallback when HEAD fails — Phase 14).
///
/// Inspection never decides success: if probing is unsupported or
/// fails, `probeSucceeded` is false and the subsequent GET is
/// authoritative.
public struct DownloadMetadata: Sendable, Equatable {
    /// URL after any redirects the probe followed.
    public let finalURL: URL
    /// HTTP status of the HEAD response, if one was received.
    public let headStatus: Int?
    /// True only when HEAD returned a 2xx status.
    public let headSucceeded: Bool
    /// True when probing produced trustworthy metadata: either
    /// HEAD succeeded, or the ranged GET probe (`Range: bytes=0-0`)
    /// was answered 206/416/200 and its headers were captured.
    /// Segmentation gates on this, not on `headSucceeded`, so a
    /// server without HEAD can still segment via the GET probe.
    public let probeSucceeded: Bool
    /// Declared content length when known; nil for unknown/chunked.
    public let contentLength: Int64?
    /// ETag header value, if sent.
    public let etag: String?
    /// Whether the server advertised `Accept-Ranges: bytes`.
    public let acceptsRanges: Bool
    /// Raw Content-Disposition header, if sent.
    public let contentDisposition: String?
    /// Content-Type header, if sent.
    public let contentType: String?

    public init(
        finalURL: URL,
        headStatus: Int?,
        headSucceeded: Bool,
        contentLength: Int64?,
        etag: String?,
        acceptsRanges: Bool,
        contentDisposition: String?,
        contentType: String?,
        probeSucceeded: Bool? = nil
    ) {
        self.finalURL = finalURL
        self.headStatus = headStatus
        self.headSucceeded = headSucceeded
        self.probeSucceeded = probeSucceeded ?? headSucceeded
        self.contentLength = contentLength
        self.etag = etag
        self.acceptsRanges = acceptsRanges
        self.contentDisposition = contentDisposition
        self.contentType = contentType
    }
}

// MARK: - Progress

/// One live progress observation during a download.
///
/// Callbacks are throttled by the engine (at most ~10/second, plus a
/// final callback at completion of the transfer). `bytesReceived` is
/// monotonic non-decreasing across callbacks for one download.
public struct DownloadProgressUpdate: Sendable, Equatable {
    public let bytesReceived: Int64
    /// Declared total when known; nil for unknown-length/chunked.
    public let totalBytes: Int64?
    /// Average transfer rate since the first byte, bytes/second.
    public let bytesPerSecond: Double

    public init(bytesReceived: Int64, totalBytes: Int64?, bytesPerSecond: Double) {
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
    }

    /// Fraction complete in [0, 1] when the total is known and the
    /// received count does not exceed it; otherwise nil.
    public var fractionComplete: Double? {
        coreProgress?.fractionComplete
    }

    /// Estimated seconds remaining when computable; otherwise nil.
    public var estimatedSecondsRemaining: Double? {
        coreProgress?.estimatedSecondsRemaining
    }

    /// The equivalent FluxoraCore progress value, when the core
    /// invariants allow constructing one (received <= known total,
    /// finite non-negative speed).
    public var coreProgress: DownloadProgress? {
        DownloadProgress(
            totalBytes: totalBytes,
            completedBytes: bytesReceived,
            bytesPerSecond: bytesPerSecond
        )
    }
}

// MARK: - Result

/// A successfully completed and verified download.
public struct DownloadResult: Sendable, Equatable {
    /// Final destination file. It only becomes visible here after
    /// size and checksum validation and the atomic move.
    public let fileURL: URL
    /// Final file name actually used (collision suffix included).
    public let filename: String
    /// Exact byte count of the completed file.
    public let byteCount: Int64
    /// SHA-256 (lowercase hex) of the completed file, computed by
    /// re-reading the written bytes during verification.
    public let sha256Hex: String
    /// URL the GET ultimately fetched after redirects.
    public let finalURL: URL
    /// Metadata gathered by probing (best-effort).
    public let metadata: DownloadMetadata
    /// Number of parallel segments that actually fetched the file.
    /// 1 means the sequential path was used, either because it was
    /// requested or because the segmented engine fell back (ranges
    /// not advertised/ignored, unknown size, file too small, ...).
    public let segmentsUsed: Int
    /// Persisted download ID (Phase 5 resumable engine); nil for
    /// the non-persistent Phase 3/4 engines.
    public let downloadID: UUID?

    public init(
        fileURL: URL,
        filename: String,
        byteCount: Int64,
        sha256Hex: String,
        finalURL: URL,
        metadata: DownloadMetadata,
        segmentsUsed: Int = 1,
        downloadID: UUID? = nil
    ) {
        self.fileURL = fileURL
        self.filename = filename
        self.byteCount = byteCount
        self.sha256Hex = sha256Hex
        self.finalURL = finalURL
        self.metadata = metadata
        self.segmentsUsed = segmentsUsed
        self.downloadID = downloadID
    }
}

// MARK: - Cancellation handle

/// Cancellation handle for one download.
///
/// Pass a handle to `download(...)` and call `cancel()` from any
/// thread (e.g. a SIGINT handler) to abort. Cancellation cancels the
/// underlying URLSession task, deletes the partial file, leaves no
/// final file, and makes `download` throw `DownloadError.cancelled`.
///
/// `@unchecked Sendable` justification: all mutable state is guarded
/// by `lock`; the stored tasks are only touched under that lock.
///
/// Phase 4: the handle tracks a *set* of active tasks so cancelling
/// a segmented download reaches every in-flight segment, not just
/// one. The sequential engine registers its single task exactly as
/// before; `clearTask()` still clears everything it registered.
///
/// Phase 5: `pause()` is distinct from `cancel()`. Both stop the
/// active tasks, but the resumable engine treats pause as "flush,
/// record progress, keep the partial, throw `.paused`" and cancel
/// as "delete the partial, throw `.cancelled`". Pause is only
/// meaningful with `ResumableDownloadEngine`; the Phase 3/4
/// engines do not distinguish it (their transfers simply abort).
/// Cancel wins over pause if both are requested.
public final class DownloadHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelledFlag = false
    private var pausedFlag = false
    /// BUG-03: set by the engine when the transfer is
    /// running sequentially without recorded progress,
    /// so pausing discards the downloaded portion.
    private var nonResumableFlag = false
    private var currentTasks: Set<URLSessionTask> = []
    /// Phase 24: last `Retry-After` (seconds, capped at
    /// `HTTPFailureClassifier.maxRetryAfterDelay`) a
    /// delegate captured from a failing response. This
    /// side channel exists because
    /// `DownloadError.httpStatus` deliberately keeps its
    /// shape; the queue reads it when classifying the
    /// failure. Nil when no usable header was sent.
    private var retryAfterSeconds: TimeInterval?
    /// Phase 32: when the value above was captured, so a
    /// stale header from an earlier failure of a long run
    /// cannot delay an unrelated later failure.
    private var retryAfterCapturedAt: Date?

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelledFlag
    }

    public func cancel() {
        lock.lock()
        cancelledFlag = true
        let tasks = currentTasks
        lock.unlock()
        for task in tasks {
            task.cancel()
        }
    }

    /// Whether `pause()` was requested (and not superseded by
    /// `cancel()`).
    public var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pausedFlag && !cancelledFlag
    }

    /// Whether pausing now would discard downloaded
    /// bytes (sequential, non-resumable transfer).
    /// False until the engine knows, and for segmented
    /// transfers whose progress is recorded.
    public var isNonResumable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return nonResumableFlag
    }

    /// Engine-internal: mark the current transfer as
    /// sequential/non-resumable (BUG-03 capability).
    func markNonResumable() {
        lock.lock()
        nonResumableFlag = true
        lock.unlock()
    }

    /// Requests a pause: stops active tasks like `cancel()`, but
    /// the resumable engine keeps the partial file and recorded
    /// progress for a later `resume(id:)`.
    public func pause() {
        lock.lock()
        pausedFlag = true
        let tasks = currentTasks
        lock.unlock()
        for task in tasks {
            task.cancel()
        }
    }

    /// Phase 24: the capped `Retry-After` delay from the
    /// most recent failing response on this handle, if
    /// any. Direct engine callers may use it to schedule
    /// their own retry; `DownloadQueue` consumes it via
    /// `takeRetryAfter()` when classifying a failure.
    public var suggestedRetryDelay: TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        return retryAfterSeconds
    }

    /// Engine-internal: record a delegate-captured
    /// `Retry-After`. Values are clamped to
    /// `[0, HTTPFailureClassifier.maxRetryAfterDelay]`
    /// here so no consumer can be parked by a hostile
    /// header. A later failure overwrites an earlier one.
    func noteRetryAfter(_ seconds: TimeInterval?) {
        // Phase 34 (L2): a failing response with NO
        // Retry-After must not erase a sibling part's
        // capture — parts fail concurrently, and the
        // server's longest requested wait is the floor
        // the queue must honor. Nil is a no-op; a new
        // value keeps the max against a still-fresh
        // capture (the 120 s freshness window in
        // `takeRetryAfter` still drops genuinely stale
        // values, and a stale capture is replaced, not
        // max-kept).
        guard let seconds else { return }
        let clamped = min(
            max(seconds, 0),
            HTTPFailureClassifier.maxRetryAfterDelay
        )
        lock.lock()
        let now = Date()
        if let existing = retryAfterSeconds,
           let capturedAt = retryAfterCapturedAt,
           now.timeIntervalSince(capturedAt) <= 120 {
            retryAfterSeconds = max(existing, clamped)
        } else {
            retryAfterSeconds = clamped
        }
        retryAfterCapturedAt = now
        lock.unlock()
    }

    /// Engine-internal (queue): read and clear the
    /// captured `Retry-After`, so a stale value from a
    /// previous run of the same record can never delay
    /// an unrelated later failure. Queue handles are
    /// per-run, but clearing keeps that true by
    /// construction rather than by convention.
    func takeRetryAfter() -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        let value = retryAfterSeconds
        let capturedAt = retryAfterCapturedAt
        retryAfterSeconds = nil
        retryAfterCapturedAt = nil
        // Phase 32: a Retry-After captured more than two
        // minutes ago described a response the run has
        // since moved past (e.g. a segment 429 followed
        // by a long successful stretch and then an
        // unrelated failure); honoring it would park the
        // retry for no server-requested reason.
        guard let capturedAt,
              Date().timeIntervalSince(capturedAt) <= 120
        else { return nil }
        return value
    }

    /// Engine-internal: drop any captured `Retry-After`
    /// (queue, at run start — handles are per-run, this
    /// keeps that true by construction).
    func clearRetryAfter() {
        lock.lock()
        retryAfterSeconds = nil
        retryAfterCapturedAt = nil
        lock.unlock()
    }

    /// Engine-internal: register an active transfer task so
    /// `cancel()` can reach it. If cancellation already happened,
    /// the task is cancelled immediately.
    func register(task: URLSessionTask) {
        lock.lock()
        currentTasks.insert(task)
        let alreadyStopped = cancelledFlag || pausedFlag
        lock.unlock()
        if alreadyStopped {
            task.cancel()
        }
    }

    /// Engine-internal: unregister one finished task (segmented
    /// engine, per segment attempt). Other registered tasks are
    /// unaffected.
    func unregister(task: URLSessionTask) {
        lock.lock()
        currentTasks.remove(task)
        lock.unlock()
    }

    /// Engine-internal: clear all active tasks after completion
    /// (sequential engine).
    func clearTask() {
        lock.lock()
        currentTasks.removeAll()
        lock.unlock()
    }
}


// MARK: - Phase 32 shared engine helpers

/// Phase 32 (H2): the single segmentation gate. Parallel
/// range parts may only be fetched when the probe proved
/// ranges, a positive size, AND a strong ETag. Without a
/// strong validator there is no proof every part belongs
/// to the same representation: a same-size file update
/// mid-download would tile mixed bytes and report success.
/// Weak/absent-ETag downloads fall back to one sequential
/// stream (correct, unparallelized, non-resumable) — the
/// deliberate coverage trade-off: correctness of the
/// assembled bytes beats parallelism on servers that do
/// not send strong ETags. Segment delegates additionally
/// require every 206 to carry that exact ETag.
enum SegmentationGate {
    static func canSegment(metadata: DownloadMetadata) -> Bool {
        metadata.probeSucceeded
            && metadata.acceptsRanges
            && (metadata.contentLength ?? 0) > 0
            && ETagValidator.isStrong(metadata.etag)
    }
}

/// Phase 32: `Content-Encoding` validation. Every engine
/// request sends `Accept-Encoding: identity`, so the bytes
/// on disk are the declared representation. A server that
/// answers with a content coding anyway (gzip/br/...) must
/// fail hard: URLSession may transparently decode it, in
/// which case lengths/ETags/ranges describe the encoded
/// variant while the written bytes are the decoded one —
/// exactly the mismatch class the length and Content-Range
/// checks cannot be trusted to catch in every combination.
/// Only absent or exactly `identity` is accepted.
enum ContentEncodingValidator {
    static func isIdentity(_ header: String?) -> Bool {
        guard let header else { return true }
        let value = header
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        return value.isEmpty || value == "identity"
    }

    static func failure(
        for header: String?,
        context: String
    ) -> DownloadError? {
        isIdentity(header)
            ? nil
            : .invalidResponse(
                "\(context): Content-Encoding "
                    + "\(header ?? "?") despite "
                    + "Accept-Encoding: identity"
            )
    }
}

extension DownloadError {
    /// Phase 32: true when `error` (or an underlying error
    /// in its chain) is ENOSPC, however Foundation wrapped
    /// it (POSIX domain, or Cocoa file-write with a POSIX
    /// underlying error).
    static func isNoSpace(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        while let nsError = current {
            if nsError.domain == NSPOSIXErrorDomain,
               nsError.code == Int(ENOSPC) {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey]
                as? NSError
        }
        return false
    }

    /// Classifies a write/flush failure: ENOSPC becomes
    /// `.insufficientSpace` (resumable — freeing space and
    /// resuming is the fix), everything else stays a hard
    /// `.filesystem` failure. `required` is the best known
    /// total, or 0 when unknown.
    static func writeFailure(
        _ error: Error,
        context: String,
        required: Int64 = 0
    ) -> DownloadError {
        if isNoSpace(error) {
            return .insufficientSpace(
                required: required, available: 0
            )
        }
        return .filesystem(
            "\(context): \(error.localizedDescription)"
        )
    }
}

/// Phase 32: interruptible backoff sleep. Segment retry
/// delays (up to the 30s Retry-After cap) previously slept
/// through pause/cancel for the full delay. Sleeps in
/// 50 ms slices and returns false as soon as
/// `shouldContinue` goes false; the caller then surfaces
/// pause/cancel/abort instead of retrying.
func sleepInterruptibly(
    seconds: TimeInterval,
    shouldContinue: @Sendable () -> Bool
) async -> Bool {
    var remaining = seconds
    while remaining > 0 {
        guard shouldContinue(), !Task.isCancelled else {
            return false
        }
        let slice = min(remaining, 0.05)
        try? await Task.sleep(
            nanoseconds: UInt64(slice * 1_000_000_000)
        )
        remaining -= slice
    }
    return shouldContinue() && !Task.isCancelled
}

/// Phase 32: aggregate per-host cap on concurrent segment
/// part transfers across ALL downloads in this process.
/// Per-part sessions previously allowed queue(8) x
/// parts(16) = 128 connections to one host. One download
/// may still use its full 16 parts; concurrent downloads
/// to the same host share the cap instead of multiplying
/// it. Acquisition polls in 50 ms slices so pause/cancel/
/// sibling-abort abandon the wait promptly; a slot is held
/// only for one part attempt. Sequential transfers (one
/// connection) are not gated.
///
/// `@unchecked Sendable` justification: counts are touched
/// only under `lock`.
final class HostConnectionLimiter: @unchecked Sendable {
    static let shared = HostConnectionLimiter(limit: 16)

    private let limit: Int
    private let lock = NSLock()
    private var activeByHost: [String: Int] = [:]

    init(limit: Int) {
        self.limit = max(limit, 1)
    }

    static func key(for url: URL) -> String {
        let host = url.host?.lowercased() ?? "?"
        let port = url.port
            ?? (url.scheme?.lowercased() == "https" ? 443 : 80)
        return "\(host):\(port)"
    }

    /// Waits for a slot for `url`'s host. Returns false
    /// when `shouldContinue` goes false while waiting
    /// (no slot held then).
    func acquire(
        url: URL,
        shouldContinue: @Sendable () -> Bool
    ) async -> Bool {
        let key = Self.key(for: url)
        while true {
            guard shouldContinue(), !Task.isCancelled else {
                return false
            }
            let acquired: Bool = lock.withLock {
                let active = activeByHost[key] ?? 0
                guard active < limit else { return false }
                activeByHost[key] = active + 1
                return true
            }
            if acquired { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    func release(url: URL) {
        let key = Self.key(for: url)
        lock.lock()
        let active = (activeByHost[key] ?? 1) - 1
        activeByHost[key] = active > 0 ? active : nil
        lock.unlock()
    }

    /// Test hook: current in-flight part count for a host.
    func activeCount(for url: URL) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return activeByHost[Self.key(for: url)] ?? 0
    }
}

// MARK: - Phase 34 continuation gate (C1)

/// Exactly-once delivery gate between a segment
/// delegate's `didCompleteWithError` (delegate queue)
/// and the `withCheckedThrowingContinuation` that
/// awaits it (worker task).
///
/// Phase 34 (C1): pause/cancel/sibling-abort can cancel
/// a part task before the worker installs its
/// continuation (the task was registered, then the
/// worker waited on `HostConnectionLimiter`, then
/// `setContinuation` ran). `didCompleteWithError` then
/// fired with `continuation == nil`, the result was
/// dropped, and the continuation installed afterwards
/// was never resumed — the worker, its host-limiter
/// slot, and the queue's `stop()` all hung forever.
/// This gate records a terminal result delivered
/// before `set` and resumes immediately on `set`;
/// a second `deliver` is ignored (exactly once).
///
/// `@unchecked Sendable` justification: all state is
/// touched only under `lock`; resumption happens
/// outside it.
final class TransferContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var terminalResult: Result<Void, Error>?
    private var delivered = false

    /// Installs the awaiting continuation, resuming it
    /// immediately if the terminal result already
    /// arrived.
    func set(_ continuation: CheckedContinuation<Void, Error>) {
        lock.lock()
        if let terminalResult {
            self.terminalResult = nil
            lock.unlock()
            continuation.resume(with: terminalResult)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// Delivers the terminal result: resumes the
    /// installed continuation, or records the result
    /// for a later `set`. Later deliveries are ignored.
    func deliver(_ result: Result<Void, Error>) {
        lock.lock()
        guard !delivered else {
            lock.unlock()
            return
        }
        delivered = true
        let waiting = continuation
        continuation = nil
        if waiting == nil {
            terminalResult = result
        }
        lock.unlock()
        waiting?.resume(with: result)
    }
}
