import Foundation

// MARK: - Internal segment failure classification

/// Internal failure of one segment attempt. `rangeIgnored` and
/// `representationChanged` are not user-facing errors: they mean
/// "the segmented plan is no longer valid, but a fresh sequential
/// download of the current representation is safe", so the engine
/// aborts all segments, deletes the partial, and falls back.
/// Everything else wraps the public `DownloadError` that surfaces.
enum SegmentFailure: Error, Sendable {
    /// Segment GET answered 200 (full body) instead of 206: the
    /// server ignored the Range header, or rejected our If-Range
    /// validator because the representation changed. The body is
    /// NEVER written at a segment offset.
    case rangeIgnored
    /// Segment GET answered 206/416 but the ETag no longer matches
    /// the HEAD ETag (or the range is now unsatisfiable): the
    /// representation changed under us. Same safe response as
    /// `rangeIgnored`: abort and re-download sequentially.
    case representationChanged
    /// Phase 32: pause requested via the handle. This
    /// engine is non-persistent, so pause aborts and
    /// deletes the partial like cancel, but surfaces
    /// `.paused` so callers can tell them apart (verify
    /// and backoff previously ignored pause entirely).
    case paused
    /// A real failure. Wrong Content-Range lands here as
    /// `.invalidResponse` and deliberately does NOT fall back: a
    /// server lying about ranges must not be rewarded with a
    /// second interpretation of its bytes.
    case download(DownloadError)
}

/// One part attempt's failure plus how many bytes that attempt
/// wrote before failing, so a retry resumes from the right offset
/// instead of restarting the part (Phase 14 work-stealing).
struct SegmentAttemptError: Error, Sendable {
    let failure: SegmentFailure
    let receivedThisAttempt: Int64
    /// Phase 24: parsed `Retry-After` seconds from the
    /// failing response, when one was sent. Internal
    /// only; the public error stays `DownloadError`.
    var retryAfter: TimeInterval? = nil
}

// MARK: - Abort coordination

/// Coordinates aborting sibling segments when one segment fails
/// terminally, and remembers the first ("primary") failure so the
/// engine classifies the outcome by the real cause rather than by
/// whichever sibling happened to observe its cancellation first.
///
/// `@unchecked Sendable` justification: all mutable state is guarded
/// by `lock`; tasks are cancelled outside the lock.
final class SegmentAbortController: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: Set<URLSessionTask> = []
    private var abortedFlag = false
    private var primary: SegmentFailure?

    var isAborted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return abortedFlag
    }

    var primaryFailure: SegmentFailure? {
        lock.lock()
        defer { lock.unlock() }
        return primary
    }

    func register(task: URLSessionTask) {
        lock.lock()
        tasks.insert(task)
        let alreadyAborted = abortedFlag
        lock.unlock()
        if alreadyAborted {
            task.cancel()
        }
    }

    func unregister(task: URLSessionTask) {
        lock.lock()
        tasks.remove(task)
        lock.unlock()
    }

    /// Records the primary failure (first one wins) and cancels
    /// every registered segment task.
    func abort(with failure: SegmentFailure) {
        lock.lock()
        if primary == nil {
            primary = failure
        }
        abortedFlag = true
        let current = tasks
        lock.unlock()
        for task in current {
            task.cancel()
        }
    }
}

// MARK: - Aggregate progress

/// Aggregates per-segment byte counts into one monotonic progress
/// stream.
///
/// Each segment contributes its high-water mark across attempts: if
/// a segment attempt fails at 90% and retries, reported progress
/// holds at that segment's 90% until the retry passes it, instead
/// of rewinding or double-counting. The aggregate therefore never
/// decreases and never exceeds the total.
///
/// `@unchecked Sendable` justification: all mutable state is guarded
/// by `lock`; the progress callback is invoked outside the lock.
final class SegmentProgressTracker: @unchecked Sendable {
    private let totalBytes: Int64
    private let progress: (@Sendable (DownloadProgressUpdate) -> Void)?

    private let lock = NSLock()
    /// Phase 32: serializes callback invocation so
    /// concurrent segment records cannot deliver progress
    /// out of order (callbacks previously ran outside
    /// `lock`, so a later aggregate could be delivered
    /// before an earlier one). Recursive so a handler
    /// that re-enters cannot deadlock.
    private let callbackLock = NSRecursiveLock()
    private var highWaterBySegment: [Int: Int64] = [:]
    private var firstByteDate: Date?
    private var lastReportDate: Date?
    private var maxReported: Int64 = 0

    init(
        totalBytes: Int64,
        progress: (@Sendable (DownloadProgressUpdate) -> Void)?
    ) {
        self.totalBytes = totalBytes
        self.progress = progress
    }

    /// Highest aggregate byte count ever reported (used as the
    /// progress floor if the engine falls back to sequential, so
    /// progress never rewinds across the fallback).
    var maxReportedBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return maxReported
    }

    func record(segmentIndex: Int, attemptBytes: Int64) {
        callbackLock.lock()
        defer { callbackLock.unlock() }
        lock.lock()
        if firstByteDate == nil {
            firstByteDate = Date()
        }
        let previous = highWaterBySegment[segmentIndex] ?? 0
        if attemptBytes > previous {
            highWaterBySegment[segmentIndex] = attemptBytes
        }
        let aggregate = highWaterBySegment.values.reduce(0, +)
        let now = Date()
        let shouldReport = lastReportDate.map {
            now.timeIntervalSince($0) >= 0.1
        } ?? true
        var update: DownloadProgressUpdate?
        if shouldReport {
            lastReportDate = now
            maxReported = max(maxReported, aggregate)
            update = makeUpdateLocked(aggregate: aggregate)
        }
        lock.unlock()

        if let update {
            progress?(update)
        }
    }

    /// Emits the final update (aggregate == total) unconditionally.
    func finish() {
        callbackLock.lock()
        defer { callbackLock.unlock() }
        lock.lock()
        let aggregate = highWaterBySegment.values.reduce(0, +)
        maxReported = max(maxReported, aggregate)
        let update = makeUpdateLocked(aggregate: aggregate)
        lock.unlock()
        progress?(update)
    }

    private func makeUpdateLocked(aggregate: Int64) -> DownloadProgressUpdate {
        let speed: Double
        if let first = firstByteDate {
            let elapsed = Date().timeIntervalSince(first)
            speed = elapsed > 0 ? Double(aggregate) / elapsed : 0
        } else {
            speed = 0
        }
        return DownloadProgressUpdate(
            bytesReceived: aggregate,
            totalBytes: totalBytes,
            bytesPerSecond: speed.isFinite ? speed : 0
        )
    }
}

/// Wraps a progress callback with a byte-count floor so progress
/// stays monotonic when a segmented attempt falls back to a fresh
/// sequential download (which restarts its own count at zero).
///
/// `@unchecked Sendable` justification: `floor` is guarded by `lock`.
final class ProgressFloor: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var floor: Int64
    private let progress: (@Sendable (DownloadProgressUpdate) -> Void)?

    init(
        floor: Int64,
        progress: (@Sendable (DownloadProgressUpdate) -> Void)?
    ) {
        self.floor = floor
        self.progress = progress
    }

    func report(_ update: DownloadProgressUpdate) {
        // Phase 32: callback under the (recursive) lock
        // so floored updates cannot be delivered out of
        // order by concurrent reporters.
        lock.lock()
        defer { lock.unlock() }
        floor = max(floor, update.bytesReceived)
        progress?(DownloadProgressUpdate(
            bytesReceived: floor,
            totalBytes: update.totalBytes,
            bytesPerSecond: update.bytesPerSecond
        ))
    }
}

// MARK: - Per-part transfer delegate

/// URLSession delegate streaming one work part's range into the
/// shared partial file at the part's offset, with bounded memory.
/// A part is initially a whole segment; after a steal it may be a
/// segment prefix or a stolen tail (see WorkStealing.swift).
///
/// Validation happens in `didReceive response`, BEFORE any byte is
/// written: status must be 206, Content-Range must exactly match
/// the requested range and the probed total, Content-Length (when
/// present) must equal the requested length, and a present ETag
/// must match the probed ETag. A 200 body is never written at an
/// offset.
///
/// If this part is stolen from mid-transfer, the coordinator
/// shrinks its effective end; the next data chunk is truncated at
/// that end (bytes past it are discarded, never written), the
/// task is cancelled, and the attempt reports success for the
/// truncated part. The chunk write itself happens under the
/// coordinator lock, so a split can never interleave with a write
/// and two workers can never write the same offset.
///
/// Each attempt owns its own FileHandle (seek + write), so
/// concurrent parts never share a file position. The partial file
/// itself is owned by the engine and is never deleted here.
///
/// `@unchecked Sendable` justification: every mutable property is
/// accessed only under `lock`, except the immutable configuration.
/// Delegate callbacks arrive on a serial queue. Lock order is
/// always delegate lock, then coordinator lock.
final class SegmentTransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// URL segment requests are issued against (the probed
    /// final URL); redirect hops are validated against its
    /// host class (Phase 22, M3). The probe already validated
    /// the chain from the user's original URL.
    private let initialURL: URL
    private let item: SegmentWorkItem
    /// Absolute offset this attempt's request starts at (the part
    /// cursor when the attempt began; retries resume mid-part).
    private let requestStart: Int64
    /// Absolute offset this attempt's request ends at (exclusive).
    /// The part's effective end may shrink below this after a
    /// steal; the response is still validated against this range.
    private let requestEnd: Int64
    private let totalBytes: Int64
    private let expectedETag: String?
    private let partialURL: URL
    private let handle: DownloadHandle
    private let tracker: SegmentProgressTracker
    private let coordinator: WorkStealingCoordinator
    /// Shared global speed limiter (Phase 15); nil = unthrottled.
    private let rateLimiter: RateLimiter?
    /// False once pause/cancel/sibling-abort makes waiting
    /// pointless; checked every wait slice.
    private let throttleShouldContinue: @Sendable () -> Bool

    private let lock = NSLock()
    /// Phase 34 (C1): gate, not a bare continuation —
    /// didComplete can beat setContinuation.
    private let continuationGate = TransferContinuationGate()
    private var finished = false
    private var failure: SegmentFailure?
    /// Set when writing stopped exactly at a steal split point:
    /// the part is complete even though the task was cancelled
    /// and fewer bytes arrived than the original request asked for.
    private var stoppedAtSplit = false

    private var fileHandle: FileHandle?
    private var bytesReceived: Int64 = 0
    /// Phase 24: `Retry-After` from a failing response.
    private var retryAfter: TimeInterval?
    /// Phase 32 drip-feed guard (see TransferDelegate).
    private var dripGuard = DripFeedGuard()

    private var requestLength: Int64 { requestEnd - requestStart }

    init(
        initialURL: URL,
        item: SegmentWorkItem,
        requestStart: Int64,
        requestEnd: Int64,
        totalBytes: Int64,
        expectedETag: String?,
        partialURL: URL,
        handle: DownloadHandle,
        tracker: SegmentProgressTracker,
        coordinator: WorkStealingCoordinator,
        rateLimiter: RateLimiter? = nil,
        throttleShouldContinue: @escaping @Sendable () -> Bool = { true }
    ) {
        self.initialURL = initialURL
        self.item = item
        self.requestStart = requestStart
        self.requestEnd = requestEnd
        self.totalBytes = totalBytes
        self.expectedETag = expectedETag
        self.partialURL = partialURL
        self.handle = handle
        self.tracker = tracker
        self.coordinator = coordinator
        self.rateLimiter = rateLimiter
        self.throttleShouldContinue = throttleShouldContinue
        super.init()
    }

    func setContinuation(_ continuation: CheckedContinuation<Void, Error>) {
        continuationGate.set(continuation)
    }

    // Phase 22 (M3): revalidate every redirect hop.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirectDecision(
            response: response, task: task,
            newRequest: request, initialURL: initialURL,
            completionHandler: completionHandler
        )
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }

        guard let http = response as? HTTPURLResponse else {
            failure = .download(.invalidResponse("non-HTTP response for segment \(item.segmentIndex)"))
            completionHandler(.cancel)
            return
        }

        if handle.isCancelled {
            failure = .download(.cancelled)
            completionHandler(.cancel)
            return
        }
        // Phase 34 (M4): mirror the resumable
        // delegate — pause is .paused, not .cancelled.
        if handle.isPaused {
            failure = .paused
            completionHandler(.cancel)
            return
        }

        switch http.statusCode {
        case 200:
            // Range ignored, or If-Range validator rejected because
            // the representation changed. Never write this body at
            // an offset; the engine falls back to sequential.
            failure = .rangeIgnored
            completionHandler(.cancel)
            return
        case 416:
            // Range no longer satisfiable: size/representation
            // changed since probing. Safe response is a fresh
            // sequential download.
            failure = .representationChanged
            completionHandler(.cancel)
            return
        case 206:
            break // validated below
        case 200...299:
            failure = .download(.invalidResponse(
                "unexpected HTTP \(http.statusCode) for segment \(item.segmentIndex)"
            ))
            completionHandler(.cancel)
            return
        default:
            // Phase 24: capture Retry-After for the
            // part/queue backoff; also noted on the
            // handle so the queue layer can honor it
            // when this failure bubbles up (403, or a
            // wait longer than a worker should hold).
            retryAfter = HTTPFailureClassifier
                .parseRetryAfter(
                    http.value(
                        forHTTPHeaderField: "Retry-After"
                    )
                )
            handle.noteRetryAfter(retryAfter)
            failure = .download(.httpStatus(http.statusCode))
            completionHandler(.cancel)
            return
        }

        // Content-Range must be present and exactly match the
        // request and the probed total. A mismatch means the server
        // is lying about ranges: fail, do not fall back.
        guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              let parsed = Self.parseContentRange(contentRange)
        else {
            failure = .download(.invalidResponse(
                "segment \(item.segmentIndex): 206 without a valid Content-Range"
            ))
            completionHandler(.cancel)
            return
        }
        guard parsed.start == requestStart,
              parsed.end == requestEnd - 1,
              parsed.total == totalBytes
        else {
            failure = .download(.invalidResponse(
                "segment \(item.segmentIndex): Content-Range \(contentRange) "
                    + "does not match requested bytes=\(requestStart)-\(requestEnd - 1) "
                    + "of \(totalBytes)"
            ))
            completionHandler(.cancel)
            return
        }

        // Declared length, when sent, must be exact.
        if let header = http.value(forHTTPHeaderField: "Content-Length"),
           let value = Int64(header.trimmingCharacters(in: .whitespaces)),
           value != requestLength {
            failure = .download(.invalidResponse(
                "segment \(item.segmentIndex): Content-Length \(value) "
                    + "does not match requested length \(requestLength)"
            ))
            completionHandler(.cancel)
            return
        }

        // Phase 32: identity encoding was requested; a
        // content coding invalidates range semantics.
        if let encodingFailure = ContentEncodingValidator
            .failure(
                for: http.value(
                    forHTTPHeaderField: "Content-Encoding"
                ),
                context: "segment \(item.segmentIndex)"
            ) {
            failure = .download(encodingFailure)
            completionHandler(.cancel)
            return
        }

        // Phase 32 (H2): segmentation only runs under a
        // strong ETag (SegmentationGate), and every 206
        // must carry that exact ETag. A missing or
        // different ETag means this part cannot be proven
        // to belong to the probed representation — the
        // old "absent is fine, If-Range implies match"
        // reasoning trusted servers that ignore If-Range
        // while honoring Range.
        if let expectedETag {
            guard http.value(forHTTPHeaderField: "ETag")
                == expectedETag
            else {
                failure = .representationChanged
                completionHandler(.cancel)
                return
            }
        }

        // Validation passed; only now open the partial at our offset.
        do {
            // Phase 22 (M2): O_NOFOLLOW + regular-file check.
            let file = try PartialFile.openExistingForWriting(
                at: partialURL
            )
            try file.seek(toOffset: UInt64(requestStart))
            fileHandle = file
        } catch {
            failure = .download(.filesystem(
                "segment \(item.segmentIndex): could not open partial file: \(error.localizedDescription)"
            ))
            completionHandler(.cancel)
            return
        }

        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        lock.lock()
        if failure != nil || finished {
            lock.unlock()
            return
        }

        let cursor = requestStart + bytesReceived
        // Hold the coordinator lock across check + write + cursor
        // update so a steal split cannot interleave with this
        // chunk: either the split already happened (effectiveEnd
        // is the split point and we truncate there) or it happens
        // after, computed from the updated cursor.
        let effectiveEnd = coordinator.beginWrite(partID: item.partID)

        // Overlong body relative to the original request can never
        // be correct. Fail fast before writing any of the excess.
        // (Bytes past a steal split point but inside the request
        // are expected and simply discarded below.)
        if cursor + Int64(data.count) > requestEnd {
            failure = .download(.unexpectedSize(
                expected: requestLength,
                received: bytesReceived + Int64(data.count)
            ))
            coordinator.endWrite(partID: item.partID, cursor: cursor)
            lock.unlock()
            dataTask.cancel()
            return
        }

        let allowed = min(
            Int64(data.count),
            max(0, effectiveEnd - cursor)
        )
        do {
            if allowed > 0 {
                try fileHandle?.write(contentsOf: data.prefix(Int(allowed)))
            }
        } catch {
            failure = .download(DownloadError.writeFailure(
                error,
                context: "segment \(item.segmentIndex): "
                    + "write to partial file failed",
                required: totalBytes
            ))
            coordinator.endWrite(partID: item.partID, cursor: cursor)
            lock.unlock()
            dataTask.cancel()
            return
        }
        bytesReceived += allowed
        let newCursor = requestStart + bytesReceived
        let reachedSplit = effectiveEnd < requestEnd && newCursor >= effectiveEnd
        if reachedSplit {
            stoppedAtSplit = true
        }
        coordinator.endWrite(partID: item.partID, cursor: newCursor)
        // Phase 32 drip-feed guard (skipped under an
        // actual user rate limit, and once the part is
        // complete). The limiter object is always
        // injected by AppModel, so test its limit, not
        // its presence, or the guard is inert.
        let dripping =
            rateLimiter?.currentLimitBytesPerSecond == nil
            && !reachedSplit && newCursor < requestEnd
            && dripGuard.isDripping(
                totalBytes: bytesReceived, now: Date()
            )
        if dripping {
            failure = .download(.network(
                "segment \(item.segmentIndex) stalled: "
                    + "drip-feed below usable rate"
            ))
        }
        lock.unlock()
        if dripping {
            dataTask.cancel()
            return
        }

        tracker.record(
            segmentIndex: item.segmentIndex,
            attemptBytes: coordinator.totalWritten(
                segmentIndex: item.segmentIndex
            )
        )
        if reachedSplit {
            // Our part is complete; the tail belongs to the thief.
            dataTask.cancel()
        }

        // Phase 15 throttle: charge the bytes actually written
        // (discarded past-split bytes are not charged), then
        // wait with NO lock held — neither the delegate lock nor
        // the coordinator lock — so sibling segments keep
        // writing and this part can still be stolen from while
        // we wait. Blocking this part's serial delegate queue
        // back-pressures only this connection. A chunk that
        // finishes the part (or stopped at a split) is charged
        // but not waited out, so completion is never delayed.
        if let rateLimiter, allowed > 0 {
            if reachedSplit || newCursor >= requestEnd {
                rateLimiter.charge(forBytes: Int(allowed))
            } else {
                rateLimiter.waitBlocking(
                    forBytes: Int(allowed),
                    shouldContinue: throttleShouldContinue
                )
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true

        var flushFailed = false
        if let fileHandle {
            // Phase 22 (M14): synchronize() failure at attempt
            // end is fatal, not swallowed.
            do {
                try fileHandle.synchronize()
            } catch let syncError {
                flushFailed = true
                if failure == nil {
                    failure = .download(
                        DownloadError.writeFailure(
                            syncError,
                            context: "segment "
                                + "\(item.segmentIndex): could "
                                + "not flush partial file",
                            required: totalBytes
                        )
                    )
                }
            }
            try? fileHandle.close()
            self.fileHandle = nil
        }

        let failure = self.failure
        // BUG-05: unflushed bytes are not durable progress.
        let received = flushFailed ? 0 : bytesReceived
        let stoppedAtSplit = self.stoppedAtSplit
        let retryAfter = self.retryAfter
        lock.unlock()

        func fail(_ failure: SegmentFailure) {
            continuationGate.deliver(.failure(
                SegmentAttemptError(
                    failure: failure,
                    receivedThisAttempt: received,
                    retryAfter: retryAfter
                )
            ))
        }

        if let failure {
            fail(failure)
            return
        }

        // Stopped exactly at a steal split point: this part is
        // complete. The cancellation error is our own doing.
        if stoppedAtSplit {
            continuationGate.deliver(.success(()))
            return
        }

        if let error {
            // Phase 34 (M4): pause cancels the task, so
            // URLError.cancelled alone cannot tell pause
            // from cancel — check the handle first,
            // exactly like the resumable delegate.
            if handle.isCancelled
                || ((error as? URLError)?.code == .cancelled
                    && !handle.isPaused) {
                fail(.download(.cancelled))
            } else if handle.isPaused {
                fail(.paused)
            } else if received < requestLength {
                // Connection dropped / closed early mid-part.
                fail(.download(.truncated(
                    expected: requestLength, received: received
                )))
            } else {
                fail(.download(.network(error.localizedDescription)))
            }
            return
        }

        // Transport completed; byte count must be exact. (If a
        // steal split landed after the final chunk, received may
        // be short of the request but cover the effective end;
        // the worker's retry loop sees cursor >= effectiveEnd and
        // treats the part as done.)
        if received < requestLength {
            fail(.download(.truncated(
                expected: requestLength, received: received
            )))
        } else if received > requestLength {
            fail(.download(.unexpectedSize(
                expected: requestLength, received: received
            )))
        } else {
            continuationGate.deliver(.success(()))
        }
    }

    /// Parses `bytes <start>-<end>/<total>` strictly. A `*` total
    /// is rejected: without the total we cannot verify the part
    /// belongs to the representation probing described.
    static func parseContentRange(
        _ header: String
    ) -> (start: Int64, end: Int64, total: Int64)? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("bytes ") else { return nil }
        let spec = String(trimmed.dropFirst("bytes ".count))
        let slashParts = spec.split(separator: "/", omittingEmptySubsequences: false)
        guard slashParts.count == 2,
              let total = Int64(slashParts[1].trimmingCharacters(in: .whitespaces)),
              total >= 0
        else { return nil }
        let rangeParts = slashParts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard rangeParts.count == 2,
              let start = Int64(rangeParts[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(rangeParts[1].trimmingCharacters(in: .whitespaces)),
              start >= 0, end >= start
        else { return nil }
        return (start, end, total)
    }
}

// MARK: - Segmented engine

/// Phase 4 segmented download engine, with Phase 14 dynamic
/// work-stealing and faster probing, and Phase 20 adaptive
/// segment counts plus per-host probe hints.
///
/// Probes with HEAD, backed up by a ranged GET probe when HEAD
/// fails (`SequentialDownloadEngine.probeForSegmentation`), and,
/// when ranges are usable, the size is known, and the file is
/// large enough, downloads segments concurrently
/// with `Range` + `If-Range` requests into a preallocated partial
/// file. Every segment response is validated before any byte is
/// written. Otherwise — and whenever a segment answer shows the
/// plan is invalid but a fresh download is safe (200 instead of
/// 206, representation change) — it falls back transparently to
/// the Phase 3 sequential engine. When a worker finishes its part
/// while another part still has a large remainder, it steals the
/// tail half of the largest remainder and fetches it in parallel
/// (see WorkStealing.swift); with no steal, requests are exactly
/// the static plan's. Incorrect responses never
/// produce a final file; the partial is deleted on every failure
/// and on cancellation (pause/resume persistence is Phase 5).
///
/// The engine is stateless and `Sendable`; concurrent calls are
/// independent. Segment bodies stream through per-segment delegates
/// with bounded memory, exactly like the sequential engine.
public struct SegmentedDownloadEngine: Sendable {
    /// Minimum bytes per segment for the segmented path. Files
    /// smaller than `segments * minSegmentBytes` download
    /// sequentially. Default 1 MiB.
    public var minSegmentBytes: Int64
    /// Additional attempts per part after a retryable failure
    /// (truncation, transport error, HTTP 408/429/5xx). Default 2,
    /// i.e. up to 3 attempts per part. Retries resume from the
    /// bytes already written, not from the part start.
    public var maxSegmentRetries: Int
    /// Timeout for probing (HEAD / ranged GET probe). Default 3s.
    public var headTimeoutSeconds: TimeInterval
    /// Per-request inactivity timeout for segment transfers.
    public var requestTimeoutSeconds: TimeInterval
    /// Minimum size of each half when stealing: a remainder is
    /// split only when it is at least `2 * minStealBytes`.
    /// Default 1 MiB, so stealing only engages on genuinely large
    /// stragglers and small downloads keep the static plan.
    public var minStealBytes: Int64
    /// Shared global speed limiter (Phase 15), passed through to
    /// the sequential fallback so a fallback download is capped
    /// by the same aggregate limit. Nil = unthrottled (default).
    public var rateLimiter: RateLimiter?
    /// Shared per-host probe hint cache (Phase 20), also passed
    /// to the sequential fallback. Hints only choose probe
    /// strategy; validation is unchanged (see ProbeCache.swift).
    /// Nil = no caching (default; zero behavior change).
    public var probeCache: ProbeCache?

    public init(
        minSegmentBytes: Int64 = 1_048_576,
        maxSegmentRetries: Int = 2,
        headTimeoutSeconds: TimeInterval = 3,
        requestTimeoutSeconds: TimeInterval = 60,
        minStealBytes: Int64 = 1_048_576,
        rateLimiter: RateLimiter? = nil,
        probeCache: ProbeCache? = nil
    ) {
        self.minSegmentBytes = minSegmentBytes
        self.maxSegmentRetries = maxSegmentRetries
        self.headTimeoutSeconds = headTimeoutSeconds
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.minStealBytes = minStealBytes
        self.rateLimiter = rateLimiter
        self.probeCache = probeCache
    }

    private var sequentialEngine: SequentialDownloadEngine {
        SequentialDownloadEngine(
            headTimeoutSeconds: headTimeoutSeconds,
            requestTimeoutSeconds: requestTimeoutSeconds,
            rateLimiter: rateLimiter,
            probeCache: probeCache
        )
    }

    /// Downloads `url` into `directory`, using parallel range
    /// requests when that is safe and worthwhile, and the
    /// sequential engine otherwise. The result's `segmentsUsed`
    /// reports what actually happened (1 = sequential, including
    /// fallback).
    ///
    /// `segments` (Phase 20): `nil`, the default, is adaptive —
    /// the count is chosen from the probed size by
    /// `SegmentPlanner.adaptiveSegmentCount(forSize:)` (1 below
    /// 4 MiB, then 4/8/16). An explicit count is honored as
    /// before, clamped to `1...SegmentPlanner.maxSegments`; `1`
    /// forces the sequential path. Either way the planner's
    /// min-segment cap can only reduce the count. Callers that
    /// pass an explicit count (including a hard-coded 4) keep
    /// their exact previous behavior.
    ///
    /// Cancellation, checksum verification, collision-safe naming
    /// and no-final-file-on-failure behave exactly as in Phase 3.
    public func download(
        url: URL,
        toDirectory directory: URL,
        segments: Int? = nil,
        expectedSHA256: String? = nil,
        handle: DownloadHandle = DownloadHandle(),
        progress: (@Sendable (DownloadProgressUpdate) -> Void)? = nil
    ) async throws -> DownloadResult {
        try await withTaskCancellationHandler {
            try await performDownload(
                url: url,
                toDirectory: directory,
                segments: segments,
                expectedSHA256: expectedSHA256,
                handle: handle,
                progress: progress
            )
        } onCancel: {
            handle.cancel()
        }
    }

    private func performDownload(
        url: URL,
        toDirectory directory: URL,
        segments requestedSegments: Int?,
        expectedSHA256: String?,
        handle: DownloadHandle,
        progress: (@Sendable (DownloadProgressUpdate) -> Void)?
    ) async throws -> DownloadResult {
        try SequentialDownloadEngine.validate(url: url)
        let expected = try SequentialDownloadEngine.validateExpectedSHA256(expectedSHA256)
        if handle.isCancelled {
            throw DownloadError.cancelled
        }
        // Phase 34 (M4): a pre-paused handle surfaces
        // .paused, never .cancelled.
        if handle.isPaused {
            throw DownloadError.paused
        }

        let sequential = sequentialEngine
        // HEAD with a ranged GET probe behind it (Phase 14). This
        // supersedes the old retry-HEAD-once behavior: a transient
        // HEAD failure or a server without HEAD recovers through
        // the GET probe instead of silently downgrading to
        // sequential, and probing is bounded by two short timeouts.
        let metadata = try await sequential.probeForSegmentation(url: url)
        if handle.isCancelled {
            throw DownloadError.cancelled
        }
        if handle.isPaused {
            throw DownloadError.paused
        }

        // Segmented path only when every precondition holds.
        // Anything else is a transparent sequential download,
        // reusing this probe's metadata instead of paying a
        // second HEAD (Phase 20; the GET stays authoritative).
        // Phase 32 (H2): strong ETag required for
        // segmentation (see SegmentationGate) — weak or
        // absent validators fall back to sequential,
        // where one stream cannot mix representations
        // across parts.
        guard SegmentationGate.canSegment(metadata: metadata),
              let totalBytes = metadata.contentLength
        else {
            return try await sequential.download(
                url: url,
                toDirectory: directory,
                expectedSHA256: expectedSHA256,
                handle: handle,
                progress: progress,
                prefetchedMetadata: metadata
            )
        }

        // Resolve the count now that the size is known: explicit
        // request clamped, nil adaptive (Phase 20). The planner
        // then caps by min-segment size, so e.g. 16 requested
        // segments on a 3 MiB file at a 1 MiB minimum plans 3
        // segments rather than giving up to sequential (the
        // resumable engine has always planned this way; the old
        // `totalBytes / segments >= minSegmentBytes` gate here
        // discarded usable parallelism). A one-segment plan —
        // explicit 1, adaptive small file, or capped down to 1 —
        // is the sequential path.
        let segments = SegmentPlanner.resolvedSegmentCount(
            requested: requestedSegments,
            totalBytes: totalBytes
        )
        let plan = SegmentPlanner.plan(
            totalBytes: totalBytes,
            requestedSegments: segments,
            minSegmentBytes: minSegmentBytes
        )
        guard plan.count > 1 else {
            return try await sequential.download(
                url: url,
                toDirectory: directory,
                expectedSHA256: expectedSHA256,
                handle: handle,
                progress: progress,
                prefetchedMetadata: metadata
            )
        }

        // Destination directory + disk-space precheck, mirroring
        // the sequential engine.
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            throw DownloadError.filesystem(
                "could not create destination directory \(directory.path): \(error.localizedDescription)"
            )
        }
        if let available = availableCapacity(at: directory),
           totalBytes > available {
            throw DownloadError.insufficientSpace(
                required: totalBytes,
                available: available
            )
        }

        let filename = FilenameSanitizer.determineFilename(
            contentDisposition: metadata.contentDisposition,
            finalURL: metadata.finalURL
        )
        let partialName = ".\(filename).fluxora-partial-\(UUID().uuidString)"
        let partialURL = directory.appendingPathComponent(partialName)

        // Preallocate the partial to the full size so segment
        // writes at offsets never extend the file racily. The
        // final name only becomes visible after verification.
        do {
            // Phase 22 (M2): O_CREAT|O_EXCL|O_NOFOLLOW.
            // Phase 24: best-effort F_PREALLOCATE before
            // the truncate (silent fallback; see
            // PartialFile.preallocateBestEffort).
            let file = try PartialFile.createNew(at: partialURL)
            try PartialFile.truncatePreallocating(
                file: file, totalBytes: totalBytes
            )
            try file.close()
        } catch let error as DownloadError {
            try? FileManager.default.removeItem(at: partialURL)
            throw error
        } catch {
            try? FileManager.default.removeItem(at: partialURL)
            throw DownloadError.filesystem(
                "could not preallocate partial file: \(error.localizedDescription)"
            )
        }

        let tracker = SegmentProgressTracker(
            totalBytes: totalBytes,
            progress: progress
        )
        let controller = SegmentAbortController()

        do {
            try await runSegments(
                plan: plan,
                url: metadata.finalURL,
                totalBytes: totalBytes,
                etag: metadata.etag,
                partialURL: partialURL,
                handle: handle,
                tracker: tracker,
                controller: controller
            )
        } catch {
            // Segment phase failed: the partial is always deleted.
            try? FileManager.default.removeItem(at: partialURL)
            if handle.isCancelled {
                throw DownloadError.cancelled
            }
            // Phase 34 (M4): user pause wins over a
            // sibling's .cancelled primary (pause cancels
            // every part task; whichever worker aborted
            // first must not relabel the pause).
            if handle.isPaused {
                throw DownloadError.paused
            }
            // Classify by the primary failure, not by whichever
            // sibling observed the abort first.
            let primary = controller.primaryFailure
                ?? (error as? SegmentAttemptError)?.failure
                ?? .download(.network("\(error)"))
            switch primary {
            case .paused:
                throw DownloadError.paused
            case .rangeIgnored, .representationChanged:
                // Phase 20: a 200 answer to a Range request that
                // carried no If-Range validator proves this host
                // ignores ranges; remember it so the next download
                // does not waste a segment attempt. With If-Range
                // sent, 200 is ambiguous (representation changed)
                // and proves nothing, so it is not recorded.
                if case .rangeIgnored = primary,
                   !ETagValidator.isStrong(metadata.etag) {
                    probeCache?.recordRangesProvenIgnored(url: url)
                }
                // The plan is invalid but the current representation
                // can be fetched whole: fall back to a fresh
                // sequential download. Progress keeps a floor at
                // whatever was already reported, so it never
                // rewinds. If the fallback fails, its error surfaces.
                // No prefetched metadata here: it describes the
                // representation/plan that just proved invalid, so
                // the fallback re-probes with its own HEAD.
                let floor = ProgressFloor(
                    floor: tracker.maxReportedBytes,
                    progress: progress
                )
                return try await sequential.download(
                    url: url,
                    toDirectory: directory,
                    expectedSHA256: expectedSHA256,
                    handle: handle,
                    progress: { floor.report($0) }
                )
            case .download(let downloadError):
                throw downloadError
            }
        }

        // All segments complete: ranges are proven on this host
        // (Phase 20), clearing any proven-ignored mark.
        probeCache?.recordRangesProven(url: url)

        // Verify the assembled file before it becomes visible
        // under its final name.
        do {
            if handle.isCancelled {
                throw DownloadError.cancelled
            }
            if handle.isPaused {
                throw DownloadError.paused
            }
            // Phase 32: final size assertion before hash.
            guard PartialFile.regularFileSize(at: partialURL)
                == totalBytes
            else {
                throw DownloadError.invalidResponse(
                    "assembled partial size does not match "
                        + "declared total \(totalBytes)"
                )
            }
            tracker.finish()
            let fileSHA = try SequentialDownloadEngine.sha256Hex(
                ofFileAt: partialURL, handle: handle
            )
            if let expected, fileSHA != expected {
                throw DownloadError.checksumMismatch(
                    expected: expected,
                    actual: fileSHA
                )
            }
            if handle.isCancelled {
                throw DownloadError.cancelled
            }
            if handle.isPaused {
                throw DownloadError.paused
            }
            let finalURL = try finalize(
                partialURL: partialURL,
                filename: filename,
                directory: directory
            )
            return DownloadResult(
                fileURL: finalURL,
                filename: finalURL.lastPathComponent,
                byteCount: totalBytes,
                sha256Hex: fileSHA,
                finalURL: metadata.finalURL,
                metadata: metadata,
                segmentsUsed: plan.count
            )
        } catch let error as DownloadError {
            try? FileManager.default.removeItem(at: partialURL)
            throw error
        } catch {
            try? FileManager.default.removeItem(at: partialURL)
            throw DownloadError.filesystem(error.localizedDescription)
        }
    }

    // MARK: Segment execution

    private func runSegments(
        plan: [SegmentRange],
        url: URL,
        totalBytes: Int64,
        etag: String?,
        partialURL: URL,
        handle: DownloadHandle,
        tracker: SegmentProgressTracker,
        controller: SegmentAbortController
    ) async throws {
        // If-Range only with a strong ETag: weak validators must
        // never be used for range requests (RFC 9110), and a date
        // validator is not tracked.
        let ifRangeETag: String?
        if ETagValidator.isStrong(etag) {
            ifRangeETag = etag
        } else {
            ifRangeETag = nil
        }

        let coordinator = WorkStealingCoordinator(
            segments: plan.map {
                WorkStealingCoordinator.SegmentInput(
                    index: $0.index, start: $0.start, end: $0.end,
                    initialCompleted: 0
                )
            }
        )

        // One worker per planned segment. Workers claim initial
        // parts first (identical requests to the static plan),
        // then steal tails while large remainders exist.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in plan {
                group.addTask {
                    try await self.workLoop(
                        url: url,
                        totalBytes: totalBytes,
                        ifRangeETag: ifRangeETag,
                        expectedETag: etag,
                        partialURL: partialURL,
                        handle: handle,
                        tracker: tracker,
                        controller: controller,
                        coordinator: coordinator
                    )
                }
            }
            // First thrown error exits the group scope, which
            // cancels remaining children; the abort controller has
            // already cancelled their URLSession tasks, so they
            // finish promptly instead of stalling the group.
            for try await _ in group {}
        }
    }

    /// One worker: claim a part (initial, else stolen tail),
    /// download it, repeat. Exits when nothing is claimable or
    /// stealable — remainders only shrink, so nothing becomes
    /// stealable later, and the workers still running own the
    /// remaining parts.
    private func workLoop(
        url: URL,
        totalBytes: Int64,
        ifRangeETag: String?,
        expectedETag: String?,
        partialURL: URL,
        handle: DownloadHandle,
        tracker: SegmentProgressTracker,
        controller: SegmentAbortController,
        coordinator: WorkStealingCoordinator
    ) async throws {
        while true {
            if handle.isCancelled {
                throw SegmentAttemptError(
                    failure: .download(.cancelled),
                    receivedThisAttempt: 0
                )
            }
            if handle.isPaused {
                controller.abort(with: .paused)
                throw SegmentAttemptError(
                    failure: .paused, receivedThisAttempt: 0
                )
            }
            if controller.isAborted {
                throw SegmentAttemptError(
                    failure: controller.primaryFailure
                        ?? .download(.cancelled),
                    receivedThisAttempt: 0
                )
            }
            guard let item = coordinator.claimInitial()
                ?? coordinator.trySteal(minStealBytes: minStealBytes)
            else { return }
            try await downloadPart(
                item: item,
                url: url,
                totalBytes: totalBytes,
                ifRangeETag: ifRangeETag,
                expectedETag: expectedETag,
                partialURL: partialURL,
                handle: handle,
                tracker: tracker,
                controller: controller,
                coordinator: coordinator
            )
            coordinator.markDone(partID: item.partID)
        }
    }

    /// Downloads one part, retrying transient failures up to
    /// `maxSegmentRetries` additional attempts, resuming each
    /// attempt from the bytes already written. The part's
    /// effective end is re-read before every attempt: a steal
    /// during backoff shrinks what this worker still owes.
    /// Terminal failures abort all sibling workers.
    private func downloadPart(
        item: SegmentWorkItem,
        url: URL,
        totalBytes: Int64,
        ifRangeETag: String?,
        expectedETag: String?,
        partialURL: URL,
        handle: DownloadHandle,
        tracker: SegmentProgressTracker,
        controller: SegmentAbortController,
        coordinator: WorkStealingCoordinator
    ) async throws {
        var cursor = item.start
        var attempt = 0
        while true {
            let effectiveEnd = coordinator.effectiveEnd(partID: item.partID)
            if cursor >= effectiveEnd {
                return
            }
            attempt += 1
            if handle.isCancelled {
                throw SegmentAttemptError(
                    failure: .download(.cancelled),
                    receivedThisAttempt: 0
                )
            }
            // Phase 34 (M4): mirror resumable downloadPart.
            if handle.isPaused {
                controller.abort(with: .paused)
                throw SegmentAttemptError(
                    failure: .paused, receivedThisAttempt: 0
                )
            }
            if controller.isAborted {
                throw SegmentAttemptError(
                    failure: controller.primaryFailure
                        ?? .download(.cancelled),
                    receivedThisAttempt: 0
                )
            }
            do {
                try await transferPartOnce(
                    item: item,
                    requestStart: cursor,
                    requestEnd: effectiveEnd,
                    url: url,
                    totalBytes: totalBytes,
                    ifRangeETag: ifRangeETag,
                    expectedETag: expectedETag,
                    partialURL: partialURL,
                    handle: handle,
                    tracker: tracker,
                    controller: controller,
                    coordinator: coordinator
                )
                return
            } catch let attemptError as SegmentAttemptError {
                // Bytes this attempt wrote are valid; a retry
                // resumes after them.
                cursor = min(
                    effectiveEnd,
                    cursor + attemptError.receivedThisAttempt
                )
                // BUG-05: see resumable engine — only benign
                // transport endings complete a fully-received part.
                if cursor >= coordinator.effectiveEnd(partID: item.partID),
                   case .download(let error) = attemptError.failure,
                   partCompletionIsBenign(error) {
                    return
                }
                if handle.isCancelled {
                    throw SegmentAttemptError(
                        failure: .download(.cancelled),
                        receivedThisAttempt: 0
                    )
                }
                // Phase 34 (M4): pause during the attempt
                // surfaces .paused even when the attempt
                // itself reported .cancelled (its task was
                // cancelled by the pause).
                if handle.isPaused {
                    controller.abort(with: .paused)
                    throw SegmentAttemptError(
                        failure: .paused,
                        receivedThisAttempt:
                            attemptError.receivedThisAttempt
                    )
                }
                switch attemptError.failure {
                case .paused, .rangeIgnored, .representationChanged:
                    controller.abort(with: attemptError.failure)
                    throw attemptError
                case .download(let error):
                    // Phase 24: classifier owns the part
                    // decision — transient set only (never
                    // 403 in place), linear-backoff floor,
                    // Retry-After honored up to the segment
                    // cap; a longer server wait bubbles to
                    // the queue instead of parking a worker.
                    if let delay = HTTPFailureClassifier
                        .segmentRetryDelay(
                            error: error,
                            retryAfter: attemptError.retryAfter,
                            attempt: attempt
                        ),
                       attempt <= maxSegmentRetries,
                       !controller.isAborted {
                        // Phase 32: pause/cancel/abort
                        // interrupt the backoff instead of
                        // waiting it out (up to 30s).
                        let slept = await sleepInterruptibly(
                            seconds: delay
                        ) {
                            !handle.isCancelled
                                && !handle.isPaused
                                && !controller.isAborted
                        }
                        if slept {
                            continue
                        }
                        if handle.isCancelled {
                            throw SegmentAttemptError(
                                failure: .download(.cancelled),
                                receivedThisAttempt: 0
                            )
                        }
                        if handle.isPaused {
                            controller.abort(with: .paused)
                            throw SegmentAttemptError(
                                failure: .paused,
                                receivedThisAttempt: 0
                            )
                        }
                        controller.abort(
                            with: controller.primaryFailure
                                ?? attemptError.failure
                        )
                        throw attemptError
                    }
                    controller.abort(with: attemptError.failure)
                    throw attemptError
                }
            }
        }
    }

    /// Transient failures worth a part retry. Wrong-range and
    /// other invalid responses are never retried: the server's
    /// answer will not become more truthful on a second ask.
    /// Phase 24: delegates to `HTTPFailureClassifier` (403
    /// is excluded here; it gets one queue-layer retry).
    static func isRetryable(_ error: DownloadError) -> Bool {
        HTTPFailureClassifier.segmentRetryDelay(
            error: error, retryAfter: nil, attempt: 1
        ) != nil
    }

    /// One part attempt: a dedicated session + delegate, like the
    /// sequential engine's single transfer. Bounded memory.
    private func transferPartOnce(
        item: SegmentWorkItem,
        requestStart: Int64,
        requestEnd: Int64,
        url: URL,
        totalBytes: Int64,
        ifRangeETag: String?,
        expectedETag: String?,
        partialURL: URL,
        handle: DownloadHandle,
        tracker: SegmentProgressTracker,
        controller: SegmentAbortController,
        coordinator: WorkStealingCoordinator
    ) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = requestTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(
            "bytes=\(requestStart)-\(requestEnd - 1)",
            forHTTPHeaderField: "Range"
        )
        if let ifRangeETag {
            request.setValue(ifRangeETag, forHTTPHeaderField: "If-Range")
        }

        let delegate = SegmentTransferDelegate(
            initialURL: url,
            item: item,
            requestStart: requestStart,
            requestEnd: requestEnd,
            totalBytes: totalBytes,
            expectedETag: expectedETag,
            partialURL: partialURL,
            handle: handle,
            tracker: tracker,
            coordinator: coordinator,
            rateLimiter: rateLimiter,
            throttleShouldContinue: {
                !handle.isCancelled && !handle.isPaused
                    && !controller.isAborted
            }
        )
        let delegateQueue = OperationQueue()
        delegateQueue.name = "FluxoraEngine.segment-\(item.segmentIndex)-part-\(item.partID)"
        delegateQueue.maxConcurrentOperationCount = 1

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeoutSeconds
        configuration.waitsForConnectivity = false
        // Phase 24 (HTTP/2 check): nothing here disables
        // HTTP/2 — ephemeral config, no TLS/protocol
        // restriction. Each part has its own session, so
        // this per-session cap is not the aggregate; h2
        // multiplexing across parts is simply not used,
        // by design (independent Range requests).
        // Phase 32: one task per session; cap is 1 (the
        // aggregate per-host bound is HostConnectionLimiter).
        configuration.httpMaximumConnectionsPerHost = 1
        let session = URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: delegateQueue
        )
        defer { session.finishTasksAndInvalidate() }

        // Phase 32: aggregate per-host part cap across
        // downloads (see HostConnectionLimiter).
        // Phase 34 (C1): acquire BEFORE creating /
        // registering the task (see the resumable
        // engine); the delegate's
        // TransferContinuationGate covers the residual
        // race after registration. Phase 34 (M4):
        // pause also abandons the wait, as .paused.
        let acquired = await HostConnectionLimiter.shared
            .acquire(url: url) {
                !handle.isCancelled && !handle.isPaused
                    && !controller.isAborted
            }
        guard acquired else {
            if handle.isPaused, !handle.isCancelled {
                controller.abort(with: .paused)
                throw SegmentAttemptError(
                    failure: .paused, receivedThisAttempt: 0
                )
            }
            throw SegmentAttemptError(
                failure: controller.primaryFailure
                    ?? .download(.cancelled),
                receivedThisAttempt: 0
            )
        }
        defer { HostConnectionLimiter.shared.release(url: url) }

        // Phase 34 (H2): re-validate the resolved
        // host immediately before connecting (see
        // the resumable engine). .invalidURL is
        // never segment-retried; resolution failure
        // is .network (transient).
        do {
            try await RedirectValidator.requireResolvedHost(
                url: url, initialURL: url
            )
        } catch let error as DownloadError {
            throw SegmentAttemptError(
                failure: .download(error),
                receivedThisAttempt: 0
            )
        }

        let task = session.dataTask(with: request)
        handle.register(task: task)
        controller.register(task: task)
        defer {
            handle.unregister(task: task)
            controller.unregister(task: task)
        }

        try await withCheckedThrowingContinuation { continuation in
            delegate.setContinuation(continuation)
            task.resume()
        }
    }

    // MARK: Helpers duplicated from SequentialDownloadEngine
    //
    // `finalize` and `availableCapacity` are private to
    // SequentialDownloadEngine, which Phase 4 does not modify, so
    // the small helpers are duplicated here verbatim in behavior.
    // (`validate`, `validateExpectedSHA256`, `inspect` and
    // `sha256Hex(ofFileAt:)` are internal/public and reused.)

    /// Atomically moves the partial file to a collision-safe final
    /// name in the same directory. Never overwrites.
    private func finalize(
        partialURL: URL,
        filename: String,
        directory: URL
    ) throws -> URL {
        // Phase 23: re-sanitize at finalize and never
        // overwrite/follow an existing entry, dangling
        // symlink included (FinalizeMove).
        let filename = FilenameSanitizer
            .sanitizedOrDefault(filename)
        let (stem, ext) = FilenameSanitizer.splitExtension(filename)
        for attempt in 0...10_000 {
            let candidateName = attempt == 0
                ? filename
                : "\(stem) (\(attempt))\(ext)"
            let candidate = directory.appendingPathComponent(candidateName)
            if FinalizeMove.existsIncludingDanglingSymlink(
                at: candidate
            ) {
                continue
            }
            if try FinalizeMove.moveWithoutOverwriting(
                partialURL: partialURL, candidateURL: candidate
            ) {
                // Phase 22 (H1): quarantine-mark on finalize.
                Quarantine.apply(to: candidate)
                return candidate
            }
            // Lost a race with another creator: next suffix.
        }
        throw DownloadError.filesystem(
            "could not find an unused destination name for \(filename)"
        )
    }

    private func availableCapacity(at directory: URL) -> Int64? {
        let values = try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        )
        return values?.volumeAvailableCapacityForImportantUsage
    }
}
