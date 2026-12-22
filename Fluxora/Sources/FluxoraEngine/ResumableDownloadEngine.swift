import FluxoraStore
import Foundation

// MARK: - Internal segment failure classification

/// Internal failure of one segment attempt in the resumable engine.
/// Mirrors Phase 4's classification, plus `paused`.
enum ResumableSegmentFailure: Error, Sendable {
    /// Segment GET answered 200 instead of 206 (range ignored or
    /// If-Range rejected). Body never written at an offset; the
    /// engine falls back to a fresh sequential download.
    case rangeIgnored
    /// ETag changed or range unsatisfiable mid-transfer. Same safe
    /// response as `rangeIgnored`.
    case representationChanged
    /// Pause requested via the handle. Partial and recorded
    /// progress are kept; not a failure.
    case paused
    /// A real failure. Wrong Content-Range lands here as
    /// `.invalidResponse` and fails hard (no fallback, partial
    /// deleted, record failed).
    case download(DownloadError)
}

/// One segment attempt's failure plus how many bytes that attempt
/// wrote (and persisted) before failing, so a retry resumes from
/// the right offset instead of restarting the segment.
struct ResumableSegmentAttemptError: Error, Sendable {
    let failure: ResumableSegmentFailure
    let receivedThisAttempt: Int64
    /// Phase 24: parsed `Retry-After` seconds from the
    /// failing response, when one was sent.
    var retryAfter: TimeInterval? = nil
}

// MARK: - Abort coordination (duplicated from Phase 4, which is
// not modified; its controller is private to that file)

/// `@unchecked Sendable` justification: all mutable state is
/// guarded by `lock`; tasks are cancelled outside the lock.
final class ResumableAbortController: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: Set<URLSessionTask> = []
    private var abortedFlag = false
    private var primary: ResumableSegmentFailure?

    var isAborted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return abortedFlag
    }

    var primaryFailure: ResumableSegmentFailure? {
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

    func abort(with failure: ResumableSegmentFailure) {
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

/// Monotonic aggregate progress including bytes recorded by a
/// previous (paused/crashed) attempt: per-segment high-water marks
/// are seeded with the persisted `completedBytes`, so progress
/// starts at the recorded position and never rewinds.
///
/// `@unchecked Sendable` justification: mutable state under `lock`;
/// callback invoked outside the lock.
final class ResumableProgressTracker: @unchecked Sendable {
    private let totalBytes: Int64
    private let progress: (@Sendable (DownloadProgressUpdate) -> Void)?

    private let lock = NSLock()
    /// Phase 32: serializes callback delivery (see
    /// SegmentProgressTracker).
    private let callbackLock = NSRecursiveLock()
    private var highWaterBySegment: [Int: Int64]
    private var firstByteDate: Date?
    private var lastReportDate: Date?
    private var maxReported: Int64 = 0
    private var sessionStartBytes: Int64

    init(
        totalBytes: Int64,
        initialCompletedBySegment: [Int: Int64],
        progress: (@Sendable (DownloadProgressUpdate) -> Void)?
    ) {
        self.totalBytes = totalBytes
        self.highWaterBySegment = initialCompletedBySegment
        self.sessionStartBytes = initialCompletedBySegment.values.reduce(0, +)
        self.progress = progress
    }

    var maxReportedBytes: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return maxReported
    }

    /// Emits the starting position (recorded progress) once, so a
    /// resumed download's UI does not sit at zero.
    func emitCurrent() {
        callbackLock.lock()
        defer { callbackLock.unlock() }
        lock.lock()
        let aggregate = highWaterBySegment.values.reduce(0, +)
        maxReported = max(maxReported, aggregate)
        let update = makeUpdateLocked(aggregate: aggregate)
        lock.unlock()
        progress?(update)
    }

    func record(segmentIndex: Int, completedForSegment: Int64) {
        callbackLock.lock()
        defer { callbackLock.unlock() }
        lock.lock()
        if firstByteDate == nil {
            firstByteDate = Date()
        }
        let previous = highWaterBySegment[segmentIndex] ?? 0
        if completedForSegment > previous {
            highWaterBySegment[segmentIndex] = completedForSegment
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
        // Speed counts only bytes fetched in this session, not the
        // prefix recorded by a previous attempt.
        let speed: Double
        if let first = firstByteDate {
            let elapsed = Date().timeIntervalSince(first)
            let sessionBytes = max(0, aggregate - sessionStartBytes)
            speed = elapsed > 0 ? Double(sessionBytes) / elapsed : 0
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

/// Progress floor for sequential fallback (duplicated from Phase 4).
/// `@unchecked Sendable` justification: `floor` is guarded by `lock`.
final class ResumableProgressFloor: @unchecked Sendable {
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
        // Phase 32: callback under the recursive lock —
        // ordered delivery (see ProgressFloor).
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

// MARK: - Per-part transfer delegate (work-stealing aware)

/// Streams one work part's range into the partial file at that
/// offset, validating the 206 response before writing any byte
/// (exactly as Phase 5, with the part's range as expected). A part
/// is initially a stored segment's remaining range; after a steal
/// it may be a segment prefix or a stolen tail, and a part stolen
/// from mid-transfer truncates its final chunk at the split point
/// (see WorkStealing.swift for the no-overlap argument).
///
/// Persistence invariant: recorded progress is the contiguous
/// flushed prefix of the stored segment, updated only after the
/// bytes are written AND the file handle synchronized — throttled
/// to at most every 256 KiB or 250 ms per part, and always once at
/// the end of the attempt (completion, pause, cancel, or failure).
/// Tail bytes beyond a gap are written but never recorded; resume
/// re-fetches from the recorded prefix and overwrites them after
/// revalidation. A failed progress record is not fatal: it only
/// means resume re-downloads those bytes, which is safe after
/// revalidation.
///
/// `@unchecked Sendable` justification: every mutable property is
/// accessed only under `lock`, except immutable configuration.
/// Delegate callbacks arrive on a serial queue. Lock order is
/// always delegate lock, then coordinator lock.
final class ResumableSegmentDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// URL segment requests are issued against; redirect hops
    /// are validated against its host class (Phase 22, M3).
    private let initialURL: URL
    private let item: SegmentWorkItem
    /// Absolute offset this attempt's request starts at.
    private let requestStart: Int64
    /// Absolute offset this attempt's request ends at (exclusive);
    /// the part's effective end may shrink below this after a steal.
    private let requestEnd: Int64
    private let totalBytes: Int64
    private let expectedETag: String?
    private let partialURL: URL
    private let handle: DownloadHandle
    private let tracker: ResumableProgressTracker
    private let coordinator: WorkStealingCoordinator
    /// Records `(completedBytesForSegment, isComplete)` — the
    /// contiguous flushed prefix handed out by the coordinator.
    /// Called only after write + synchronize.
    private let persist: @Sendable (Int64, Bool) -> Void
    /// Shared global speed limiter (Phase 15); nil = unthrottled.
    private let rateLimiter: RateLimiter?
    /// False once pause/cancel/sibling-abort makes waiting
    /// pointless; checked every wait slice.
    private let throttleShouldContinue: @Sendable () -> Bool
    private let fileSynchronizer: @Sendable (FileHandle) throws -> Void

    private let lock = NSLock()
    /// Phase 34 (C1): gate, not a bare continuation —
    /// didComplete can beat setContinuation.
    private let continuationGate = TransferContinuationGate()
    private var finished = false
    private var failure: ResumableSegmentFailure?
    /// Set when writing stopped exactly at a steal split point.
    private var stoppedAtSplit = false

    private var fileHandle: FileHandle?
    private var bytesReceived: Int64 = 0
    /// Phase 24: `Retry-After` from a failing response.
    private var retryAfter: TimeInterval?
    private var lastFlushedCursor: Int64
    private var lastPersistDate = Date()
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
        tracker: ResumableProgressTracker,
        coordinator: WorkStealingCoordinator,
        persist: @escaping @Sendable (Int64, Bool) -> Void,
        rateLimiter: RateLimiter? = nil,
        throttleShouldContinue: @escaping @Sendable () -> Bool = { true },
        fileSynchronizer: @escaping @Sendable (FileHandle) throws -> Void = {
            try $0.synchronize()
        }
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
        self.persist = persist
        self.rateLimiter = rateLimiter
        self.throttleShouldContinue = throttleShouldContinue
        self.fileSynchronizer = fileSynchronizer
        self.lastFlushedCursor = requestStart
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

    /// Hands the coordinator's next contiguous flushed prefix (if
    /// it advanced) to the store. Call only after this part's
    /// bytes are flushed and reported; the coordinator guarantees
    /// monotonic, at-most-once values across the segment's parts.
    private func persistContiguousPrefix() {
        if let claim = coordinator.claimPersist(
            segmentIndex: item.segmentIndex
        ) {
            persist(claim.completedBytes, claim.isComplete)
        }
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
            failure = .download(.invalidResponse(
                "non-HTTP response for segment \(item.segmentIndex)"
            ))
            completionHandler(.cancel)
            return
        }

        if handle.isCancelled {
            failure = .download(.cancelled)
            completionHandler(.cancel)
            return
        }
        if handle.isPaused {
            failure = .paused
            completionHandler(.cancel)
            return
        }

        switch http.statusCode {
        case 200:
            failure = .rangeIgnored
            completionHandler(.cancel)
            return
        case 416:
            failure = .representationChanged
            completionHandler(.cancel)
            return
        case 206:
            break
        case 200...299:
            failure = .download(.invalidResponse(
                "unexpected HTTP \(http.statusCode) for segment \(item.segmentIndex)"
            ))
            completionHandler(.cancel)
            return
        default:
            // Phase 24: capture Retry-After (see the
            // segmented delegate); noted on the handle
            // for the queue layer as well.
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

        // Phase 32: identity encoding enforced.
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

        // Phase 32 (H2): every 206 must carry the exact
        // strong ETag the plan was made under; missing or
        // different means unproven representation.
        if let expectedETag {
            guard http.value(forHTTPHeaderField: "ETag")
                == expectedETag
            else {
                failure = .representationChanged
                completionHandler(.cancel)
                return
            }
        }

        do {
            // Phase 22 (M2): O_NOFOLLOW + regular-file check;
            // a symlink swapped in while paused fails the
            // attempt instead of redirecting segment bytes.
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
        // chunk (see WorkStealing.swift).
        let effectiveEnd = coordinator.beginWrite(partID: item.partID)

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

        // Throttled write-then-record: synchronize first, report
        // the flushed cursor, and only then may the coordinator
        // hand out a contiguous prefix that includes these bytes.
        let now = Date()
        let dueByBytes = newCursor - lastFlushedCursor >= 256 * 1024
        let dueByTime = now.timeIntervalSince(lastPersistDate) >= 0.25
        var flushedCursor: Int64?
        if dueByBytes || dueByTime {
            do {
                try fileHandle.map(fileSynchronizer)
                lastFlushedCursor = newCursor
                lastPersistDate = now
                flushedCursor = newCursor
            } catch {
                failure = .download(DownloadError.writeFailure(
                    error,
                    context: "segment \(item.segmentIndex): "
                        + "could not flush partial file",
                    required: totalBytes
                ))
                lock.unlock()
                dataTask.cancel()
                return
            }
        }
        lock.unlock()

        if let flushedCursor {
            coordinator.reportFlushed(
                partID: item.partID, cursor: flushedCursor
            )
            persistContiguousPrefix()
        }
        tracker.record(
            segmentIndex: item.segmentIndex,
            completedForSegment: coordinator.totalWritten(
                segmentIndex: item.segmentIndex
            )
        )
        if reachedSplit {
            dataTask.cancel()
        }
        // Phase 32 drip-feed guard (skipped under an
        // actual user rate limit / at split / at part
        // end; the limiter object is always injected by
        // AppModel, so test its limit, not its presence,
        // or the guard is inert). Progress
        // above is already flushed+recorded, so failing
        // here keeps exact resumable progress.
        if rateLimiter?.currentLimitBytesPerSecond == nil,
           !reachedSplit,
           newCursor < requestEnd {
            lock.lock()
            let dripping = failure == nil && dripGuard
                .isDripping(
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
        }

        // Phase 15 throttle: charge the bytes actually written
        // (discarded past-split bytes are not charged), then
        // wait with NO lock held — neither the delegate lock nor
        // the coordinator lock — and only after the write (and
        // any due flush/persist above), so recorded progress
        // still never exceeds written+flushed bytes. Blocking
        // this part's serial delegate queue back-pressures only
        // this connection; siblings keep writing and this part
        // can still be stolen from. Pause/cancel cancel the
        // task and queue didCompleteWithError behind this call;
        // the wait checks every 50 ms and returns promptly, so
        // the attempt-end flush/persist stays responsive. A
        // chunk that finishes the part (or stopped at a split)
        // is charged but not waited out.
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

        // Flush before recording final progress for this
        // attempt, whatever happened (pause/cancel/failure
        // included). Phase 22 (M14): if synchronize() fails,
        // the attempt is fatal and progress is NOT recorded —
        // recorded bytes must never exceed flushed bytes.
        var flushFailed = false
        if let fileHandle {
            do {
                try fileSynchronizer(fileHandle)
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
        let received = bytesReceived
        // BUG-05: a failed final flush means only bytes up to
        // the last successful flush are durable; reporting all
        // received bytes let downloadPart treat the part as
        // complete and finalize unflushed data.
        let durableReceived = flushFailed
            ? max(0, lastFlushedCursor - requestStart)
            : received
        let stoppedAtSplit = self.stoppedAtSplit
        let retryAfter = self.retryAfter
        lock.unlock()

        // Always offer exact progress at attempt end. The
        // coordinator hands out only monotonic advances of the
        // contiguous flushed prefix, so this can never rewind a
        // plan or record unflushed / beyond-a-gap bytes.
        if !flushFailed {
            coordinator.reportFlushed(
                partID: item.partID, cursor: requestStart + received
            )
            persistContiguousPrefix()
            tracker.record(
                segmentIndex: item.segmentIndex,
                completedForSegment: coordinator.totalWritten(
                    segmentIndex: item.segmentIndex
                )
            )
        }

        func fail(_ failure: ResumableSegmentFailure) {
            continuationGate.deliver(.failure(
                ResumableSegmentAttemptError(
                    failure: failure,
                    receivedThisAttempt: durableReceived,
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
        // (Pause/cancel requested at the same moment still win at
        // the engine level, which checks the handle first.)
        if stoppedAtSplit {
            continuationGate.deliver(.success(()))
            return
        }

        if let error {
            if handle.isCancelled
                || ((error as? URLError)?.code == .cancelled
                    && !handle.isPaused) {
                fail(.download(.cancelled))
            } else if handle.isPaused {
                fail(.paused)
            } else if received < requestLength {
                fail(.download(.truncated(
                    expected: requestLength, received: received
                )))
            } else {
                fail(.download(.network(error.localizedDescription)))
            }
            return
        }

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

    /// Parses `bytes <start>-<end>/<total>` strictly (duplicated
    /// from Phase 4; a `*` total is rejected).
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

// MARK: - Resumable engine

/// Phase 5 persistent download engine: pause/resume and crash
/// recovery on top of the Phase 4 segmented design.
///
/// Every download is recorded in `DownloadStore` *before* network
/// traffic starts, its segment plan is persisted before segment
/// requests, and per-segment progress is recorded only after the
/// bytes are written and flushed. Pause keeps the partial file;
/// resume revalidates the representation (size + strong ETag via
/// HEAD, then If-Range per segment) and fetches only missing
/// sub-ranges. If the representation changed while paused, the
/// partial is deleted and the download restarts from scratch —
/// bytes from two representations are never combined.
///
/// Downloads that cannot segment (unknown size, ranges not
/// advertised, weak/no ETag, HEAD unsupported) run through
/// the Phase 3 sequential engine and are still recorded
/// (history), but they cannot resume from progress:
/// pausing one discards the partial, leaves the record
/// `paused`, and throws `.pauseUnsupported` (BUG-03);
/// Resume restarts from the beginning. A single-segment plan (small file or
/// `--segments 1`) *is* resumable when size and ranges are known.
///
/// Terminal transient failures (network, truncation, HTTP
/// 408/429/5xx after segment retries, and HTTP 403 —
/// Phase 24, so the queue's one automatic retry and any
/// manual resume keep recorded progress) leave the
/// download `paused`
/// with its partial kept, so it can be resumed; hard failures
/// (wrong Content-Range, checksum mismatch, filesystem) mark it
/// `failed` and delete the partial.
///
/// One process owns the database at a time (see
/// `DownloadStore.recoverInterrupted`).
public struct ResumableDownloadEngine: Sendable {
    public let store: DownloadStore
    /// Minimum bytes per segment when planning (default 1 MiB).
    /// A file smaller than this still gets a one-segment resumable
    /// plan when size and ranges are known.
    public var minSegmentBytes: Int64
    /// Additional attempts per part after a retryable failure.
    public var maxSegmentRetries: Int
    /// Timeout for probing (HEAD / ranged GET probe). Default 3s.
    public var headTimeoutSeconds: TimeInterval
    public var requestTimeoutSeconds: TimeInterval
    /// Minimum size of each half when stealing a straggler's tail
    /// within a run (Phase 14): a remainder is split only when it
    /// is at least `2 * minStealBytes`. Default 1 MiB. Stealing
    /// never changes the stored plan; recorded progress stays the
    /// contiguous flushed prefix of each stored segment.
    public var minStealBytes: Int64
    /// Shared global speed limiter (Phase 15): one instance caps
    /// the aggregate rate of every download through this engine
    /// (all segments, all concurrent downloads, including the
    /// sequential fallback). Nil = unthrottled (default; zero
    /// behavior change). Change the cap live, including turning
    /// it off, via `RateLimiter.setLimit` on the same instance.
    public var rateLimiter: RateLimiter?
    /// Shared per-host probe hint cache (Phase 20), also passed
    /// to the sequential fallback. Hints only choose probe
    /// strategy; validation and resume revalidation are
    /// unchanged (see ProbeCache.swift). Nil = no caching
    /// (default; zero behavior change).
    public var probeCache: ProbeCache?
    /// BUG-05 test seam: how segment delegates flush the
    /// partial file. Internal; production always synchronizes.
    var fileSynchronizer: @Sendable (FileHandle) throws -> Void = {
        try $0.synchronize()
    }

    public init(
        store: DownloadStore,
        minSegmentBytes: Int64 = 1_048_576,
        maxSegmentRetries: Int = 2,
        headTimeoutSeconds: TimeInterval = 3,
        requestTimeoutSeconds: TimeInterval = 60,
        minStealBytes: Int64 = 1_048_576,
        rateLimiter: RateLimiter? = nil,
        probeCache: ProbeCache? = nil
    ) {
        self.store = store
        self.minSegmentBytes = minSegmentBytes
        self.maxSegmentRetries = maxSegmentRetries
        self.headTimeoutSeconds = headTimeoutSeconds
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.minStealBytes = minStealBytes
        self.rateLimiter = rateLimiter
        self.probeCache = probeCache
    }

    /// Opens (creating if needed) the store at `databaseURL`.
    public init(
        databaseURL: URL,
        directoryPolicy: DatabaseDirectoryPolicy = .dedicated,
        minSegmentBytes: Int64 = 1_048_576,
        maxSegmentRetries: Int = 2,
        headTimeoutSeconds: TimeInterval = 3,
        requestTimeoutSeconds: TimeInterval = 60,
        minStealBytes: Int64 = 1_048_576,
        rateLimiter: RateLimiter? = nil,
        probeCache: ProbeCache? = nil
    ) throws {
        self.init(
            store: try DownloadStore(
                url: databaseURL,
                directoryPolicy: directoryPolicy
            ),
            minSegmentBytes: minSegmentBytes,
            maxSegmentRetries: maxSegmentRetries,
            headTimeoutSeconds: headTimeoutSeconds,
            requestTimeoutSeconds: requestTimeoutSeconds,
            minStealBytes: minStealBytes,
            rateLimiter: rateLimiter,
            probeCache: probeCache
        )
    }

    private var sequentialEngine: SequentialDownloadEngine {
        SequentialDownloadEngine(
            headTimeoutSeconds: headTimeoutSeconds,
            requestTimeoutSeconds: requestTimeoutSeconds,
            rateLimiter: rateLimiter,
            probeCache: probeCache
        )
    }

    // MARK: New download

    /// Starts a new persistent download. The record exists (state
    /// `queued`) before the HEAD probe, so even a crash during
    /// inspection leaves a resumable entry.
    ///
    /// - Parameter segments: Phase 20 — `nil`, the default, is
    ///   adaptive (count chosen from the probed size by
    ///   `SegmentPlanner.adaptiveSegmentCount(forSize:)`); an
    ///   explicit count is honored as before, clamped to
    ///   `1...SegmentPlanner.maxSegments`. The store schema is
    ///   unchanged: an unresolved adaptive request is persisted
    ///   as `segmentsUsed == 0` until planning resolves it to the
    ///   actual plan count (which is what `segmentsUsed` has
    ///   always meant after planning). A restart-from-scratch
    ///   resume of a record whose plan was already resolved
    ///   reuses that count explicitly, still min-segment capped.
    /// - Parameter id: caller-chosen ID (the CLI generates one so
    ///   it can print it and the resume command immediately).
    /// - Throws: `DownloadError.paused` when paused via `handle`
    ///   (record + partial kept), `.cancelled` when cancelled
    ///   (partial deleted), `.pauseUnsupported` when pause was
    ///   requested on a non-resumable sequential download.
    public func download(
        id: UUID = UUID(),
        url: URL,
        toDirectory directory: URL,
        segments: Int? = nil,
        expectedSHA256: String? = nil,
        handle: DownloadHandle = DownloadHandle(),
        progress: (@Sendable (DownloadProgressUpdate) -> Void)? = nil
    ) async throws -> DownloadResult {
        // Phase 32: internal duplicate-run guard — the
        // same record ID must never transfer twice in
        // this process, whatever the caller does.
        guard ActiveRunRegistry.shared.claim(id) else {
            throw DownloadError.invalidState(
                "download \(id.uuidString) is already running"
            )
        }
        defer { ActiveRunRegistry.shared.release(id) }
        return try await withTaskCancellationHandler {
            try SequentialDownloadEngine.validate(url: url)
            let expected = try SequentialDownloadEngine
                .validateExpectedSHA256(expectedSHA256)
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true
                )
            } catch {
                throw DownloadError.filesystem(
                    "could not create destination directory \(directory.path): \(error.localizedDescription)"
                )
            }

            var record = DownloadRecord(
                id: id,
                url: url.absoluteString,
                filename: FilenameSanitizer.determineFilename(
                    contentDisposition: nil, finalURL: url
                ),
                destinationDirectory: directory.path,
                state: .queued,
                // 0 = adaptive, not yet resolved (Phase 20);
                // planning overwrites it with the plan count.
                segmentsUsed: segments.map {
                    min(max($0, 1), SegmentPlanner.maxSegments)
                } ?? 0,
                expectedSHA256: expected
            )
            record.partialPath = partialURL(
                directory: directory, filename: record.filename, id: id
            ).path
            try store.insertDownload(record)

            return try await startFresh(
                record: &record,
                requestedSegments: segments,
                handle: handle,
                progress: progress
            )
        } onCancel: {
            handle.cancel()
        }
    }

    /// The segment request a persisted record carries into a
    /// restart-from-scratch: `segmentsUsed == 0` is the Phase 20
    /// unresolved-adaptive sentinel and re-resolves against the
    /// newly probed size; a positive value is an explicit count
    /// (the caller's, or a previously resolved plan count).
    private func requestedSegments(
        for record: DownloadRecord
    ) -> Int? {
        record.segmentsUsed > 0 ? record.segmentsUsed : nil
    }

    // MARK: Resume

    /// Resumes a paused (or crash-recovered) download by ID.
    ///
    /// Revalidates with HEAD first: changed size or strong ETag
    /// deletes the partial and restarts from scratch; ranges no
    /// longer accepted (or HEAD failing) restarts sequentially;
    /// matching validators fetch only the missing sub-ranges.
    public func resume(
        id: UUID,
        handle: DownloadHandle = DownloadHandle(),
        progress: (@Sendable (DownloadProgressUpdate) -> Void)? = nil
    ) async throws -> DownloadResult {
        guard ActiveRunRegistry.shared.claim(id) else {
            throw DownloadError.invalidState(
                "download \(id.uuidString) is already running"
            )
        }
        defer { ActiveRunRegistry.shared.release(id) }
        return try await withTaskCancellationHandler {
            guard var record = try store.download(id: id) else {
                throw DownloadError.downloadNotFound(id.uuidString)
            }
            // A record still marked downloading/verifying belongs
            // to a dead process (single-owner contract): recover
            // it, then resume as paused.
            // Phase 34 (H6): scoped to THIS record. The
            // old global `store.recoverInterrupted()`
            // flipped every other in-flight download of
            // this process to `paused` in the store
            // while its transfer kept running. The
            // ActiveRunRegistry claim above proves no
            // other run of this ID is live here, so a
            // whole-record write of the target is safe.
            // (Global recovery remains the launch-time
            // `recoverInterrupted()`/`recoverAndRequeue()`
            // path, before anything is active.)
            if record.state == .downloading || record.state == .verifying {
                record.state = .paused
                try store.updateDownload(record)
            }
            switch record.state {
            case .paused, .queued:
                break
            case .completed:
                throw DownloadError.invalidState(
                    "download \(record.shortID) is already completed"
                )
            case .cancelled:
                throw DownloadError.invalidState(
                    "download \(record.shortID) was cancelled and cannot resume"
                )
            case .failed:
                throw DownloadError.invalidState(
                    "download \(record.shortID) failed (\(record.errorDescription ?? "unknown error")); start a new download"
                )
            case .downloading, .verifying:
                throw DownloadError.invalidState(
                    "download \(record.shortID) is still marked \(record.state.rawValue)"
                )
            }

            guard let url = URL(string: record.url) else {
                throw DownloadError.invalidURL(record.url)
            }
            try SequentialDownloadEngine.validate(url: url)
            // Phase 23: a stored filename from an older
            // build (or a tampered database) is re-sanitized
            // before it can reach finalize or the UI again.
            // The stored partialPath is independent of this
            // name and is used as recorded.
            record.filename = FilenameSanitizer
                .sanitizedOrDefault(record.filename)
            if handle.isCancelled {
                throw DownloadError.cancelled
            }
            if handle.isPaused {
                throw DownloadError.paused
            }

            let segments = try store.segments(downloadID: id)
            // Nothing recorded to resume from (queued before plan,
            // sequential history, missing partial metadata):
            // start fresh under the same record.
            // BUG-01: the queue requeues paused work as
            // `.queued` before the scheduler calls resume, so
            // restoration must accept both states; requiring
            // `.paused` here discarded valid recorded progress
            // on every queue resume, auto-retry and recovery.
            guard record.state == .paused
                    || record.state == .queued,
                  let totalBytes = record.totalBytes, totalBytes > 0,
                  let partialPath = record.partialPath,
                  !segments.isEmpty
            else {
                return try await startFresh(
                    record: &record,
                    requestedSegments: requestedSegments(for: record),
                    handle: handle,
                    progress: progress
                )
            }

            // Phase 22 (M13): the persisted plan must tile
            // [0, totalBytes) exactly, and the partial must be
            // a regular file (M2: not a symlink). A corrupted
            // or tampered plan/partial restarts clean; recorded
            // bytes at untrusted offsets are never combined
            // with fresh bytes.
            // Phase 32: a stored partialPath is trusted
            // only when it is exactly the deterministic
            // partial inside the recorded destination
            // directory. A tampered path is never read,
            // written, or deleted — the record restarts
            // fresh under a newly derived path.
            guard PartialPathValidator.isTrusted(
                      partialPath: partialPath,
                      destinationDirectory:
                          record.destinationDirectory,
                      id: id
                  ),
                  SegmentPlanValidator.isValid(
                      segments: segments,
                      totalBytes: totalBytes,
                      downloadID: id
                  ),
                  PartialFile.isRegularFile(
                      at: URL(fileURLWithPath: partialPath)
                  )
            else {
                deletePartial(record)
                return try await startFresh(
                    record: &record,
                    requestedSegments: requestedSegments(for: record),
                    handle: handle,
                    progress: progress
                )
            }

            // Revalidate the representation before trusting any
            // recorded byte. The proven-ignored hint must not
            // downgrade this probe (Phase 20): recorded progress
            // is at stake, so ranges are judged on this response.
            let metadata = try await probe(
                url: url, handle: handle,
                applyRangesIgnoredHint: false
            )
            // Phase 34 (M1): pause/cancel that landed
            // during the probe wins BEFORE any branch
            // below can delete the partial
            // (provenMismatch / rangesUnavailable) or
            // reset the plan. Pause keeps partial +
            // plan exactly as recorded; cancel is the
            // usual delete-and-mark-cancelled.
            if handle.isCancelled {
                deletePartial(record)
                record.state = .cancelled
                record.partialPath = nil
                try? store.updateDownload(record)
                throw DownloadError.cancelled
            }
            if handle.isPaused {
                record.state = .paused
                try? store.updateDownload(record)
                throw DownloadError.paused
            }
            // Phase 32 (H3): only a PROVEN mismatch
            // destroys recorded progress. An inconclusive
            // probe (network down, HEAD+range probe both
            // failing) proves nothing about the
            // representation, so the partial and plan are
            // kept, the record stays paused, and a
            // transient error is thrown for the queue's
            // retry budget / a later manual resume.
            // Phase 22 (M12) is unchanged for proven
            // answers: recorded bytes are trusted only
            // under an identical strong ETag and size.
            switch ResumeProbeDecision.classify(
                metadata: metadata,
                recordedETag: record.etag,
                totalBytes: totalBytes
            ) {
            case .inconclusive:
                if handle.isCancelled {
                    throw DownloadError.cancelled
                }
                if handle.isPaused {
                    throw DownloadError.paused
                }
                record.state = .paused
                record.errorDescription =
                    "resume probe inconclusive (network or "
                    + "server unreachable); progress kept"
                try? store.updateDownload(record)
                throw DownloadError.network(
                    "resume probe inconclusive; "
                        + "recorded progress kept"
                )
            case .provenMismatch:
                deletePartial(record)
                return try await startFresh(
                    record: &record,
                    requestedSegments: requestedSegments(for: record),
                    handle: handle,
                    progress: progress
                )
            case .rangesUnavailable:
                // Proven: ranges no longer accepted. A
                // sequential restart is the only safe
                // option; never append a full body to
                // the partial.
                deletePartial(record)
                return try await sequentialRecorded(
                    record: &record,
                    url: url,
                    handle: handle,
                    progress: progress,
                    progressFloor: 0,
                    prefetchedMetadata: metadata
                )
            case .trusted:
                break
            }

            // Validators match. The partial must exist at exactly
            // the recorded size; otherwise recorded progress is
            // untrustworthy and the plan restarts at zero (same
            // representation, so this is only lost work).
            var plan = segments
            let partialURL = URL(fileURLWithPath: partialPath)
            let partialSize = (try? FileManager.default
                .attributesOfItem(atPath: partialPath)[.size] as? NSNumber)?
                .int64Value
            if partialSize != totalBytes {
                plan = segments.map { segment in
                    var reset = segment
                    reset.completedBytes = 0
                    reset.state = .pending
                    return reset
                }
                // Phase 22 (M13): record + reset plan in one
                // transaction.
                try store.saveRecordAndPlan(record, segments: plan)
                try createPartial(at: partialURL, totalBytes: totalBytes)
            }

            record.finalURL = RedirectValidator
                .strippingUserinfo(metadata.finalURL).absoluteString
            record.etag = metadata.etag ?? record.etag
            record.state = .downloading
            record.errorDescription = nil
            try store.updateDownload(record)

            return try await runSegmented(
                record: &record,
                metadata: metadata,
                plan: plan,
                handle: handle,
                progress: progress
            )
        } onCancel: {
            handle.cancel()
        }
    }

    // MARK: Record management

    public func list() throws -> [DownloadRecord] {
        try store.allDownloads()
    }

    public func record(id: UUID) throws -> DownloadRecord? {
        try store.download(id: id)
    }

    /// Resolves a full UUID or unambiguous ID prefix.
    public func resolve(idOrPrefix: String) throws -> DownloadRecord {
        if let uuid = UUID(uuidString: idOrPrefix),
           let record = try store.download(id: uuid) {
            return record
        }
        let matches = try store.downloads(idPrefix: idOrPrefix)
        switch matches.count {
        case 1:
            return matches[0]
        case 0:
            throw DownloadError.downloadNotFound(idOrPrefix)
        default:
            throw DownloadError.invalidState(
                "id prefix \(idOrPrefix) is ambiguous (\(matches.count) downloads match)"
            )
        }
    }

    /// Crash recovery: flips interrupted downloads to `paused`.
    @discardableResult
    public func recoverInterrupted() throws -> [DownloadRecord] {
        try store.recoverInterrupted()
    }

    /// Cancels a paused/queued download: partial deleted, record
    /// marked cancelled. A download actively transferring in this
    /// process must be cancelled via its handle instead.
    public func cancel(id: UUID) throws {
        guard var record = try store.download(id: id) else {
            throw DownloadError.downloadNotFound(id.uuidString)
        }
        switch record.state {
        case .paused, .queued, .failed:
            deletePartial(record)
            record.state = .cancelled
            record.partialPath = nil
            try store.updateDownload(record)
        case .completed:
            throw DownloadError.invalidState(
                "download \(record.shortID) is already completed"
            )
        case .cancelled:
            throw DownloadError.invalidState(
                "download \(record.shortID) is already cancelled"
            )
        case .downloading, .verifying:
            throw DownloadError.invalidState(
                "download \(record.shortID) is in progress; cancel it via its handle"
            )
        }
    }

    /// Removes a terminal download's record (and any leftover
    /// partial). The completed final file is kept. Refuses
    /// paused/queued/in-progress downloads — cancel first.
    public func remove(id: UUID) throws {
        guard let record = try store.download(id: id) else {
            throw DownloadError.downloadNotFound(id.uuidString)
        }
        guard record.state.isTerminal else {
            throw DownloadError.invalidState(
                "download \(record.shortID) is \(record.state.rawValue); cancel it before removing"
            )
        }
        deletePartial(record)
        try store.deleteDownload(id: id)
    }

    // MARK: Fresh start (new download or restart-from-scratch)

    /// Inspects, plans, persists, and runs a download from byte
    /// zero under an existing record. Any previous partial/plan is
    /// discarded first.
    private func startFresh(
        record: inout DownloadRecord,
        requestedSegments: Int?,
        handle: DownloadHandle,
        progress: (@Sendable (DownloadProgressUpdate) -> Void)?
    ) async throws -> DownloadResult {
        guard let url = URL(string: record.url) else {
            throw DownloadError.invalidURL(record.url)
        }
        if handle.isCancelled {
            record.state = .cancelled
            record.partialPath = nil
            try? store.updateDownload(record)
            throw DownloadError.cancelled
        }
        if handle.isPaused {
            record.state = .paused
            try? store.updateDownload(record)
            throw DownloadError.paused
        }

        let metadata = try await probe(url: url, handle: handle)
        if handle.isCancelled {
            record.state = .cancelled
            try? store.updateDownload(record)
            throw DownloadError.cancelled
        }
        if handle.isPaused {
            record.state = .paused
            try? store.updateDownload(record)
            throw DownloadError.paused
        }

        let directory = URL(
            fileURLWithPath: record.destinationDirectory, isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
        } catch {
            throw DownloadError.filesystem(
                "could not create destination directory \(directory.path): \(error.localizedDescription)"
            )
        }

        // Segmented (resumable) whenever size + ranges +
        // a strong ETag are known (Phase 32 H2, see
        // SegmentationGate), even for a one-segment plan:
        // without a strong validator parts could mix
        // representations and pause/resume could never
        // trust recorded bytes anyway. Otherwise
        // sequential recorded history.
        guard SegmentationGate.canSegment(metadata: metadata),
              let totalBytes = metadata.contentLength
        else {
            return try await sequentialRecorded(
                record: &record,
                url: url,
                handle: handle,
                progress: progress,
                progressFloor: 0,
                prefetchedMetadata: metadata
            )
        }

        if let available = availableCapacity(at: directory),
           totalBytes > available {
            // Phase 32: insufficient space is resumable,
            // not a hard failure — freeing space and
            // resuming (or the queue's delayed retry) is
            // the fix, and no partial exists yet to lose.
            record.state = .paused
            record.errorDescription = DownloadError.insufficientSpace(
                required: totalBytes, available: available
            ).description
            try? store.updateDownload(record)
            throw DownloadError.insufficientSpace(
                required: totalBytes, available: available
            )
        }

        let filename = FilenameSanitizer.determineFilename(
            contentDisposition: metadata.contentDisposition,
            finalURL: metadata.finalURL
        )
        // Resolve explicit-vs-adaptive now that the size is
        // known (Phase 20); the planner's min-segment cap still
        // applies, and `record.segmentsUsed` below persists the
        // actual plan count as before.
        let planRanges = SegmentPlanner.plan(
            totalBytes: totalBytes,
            requestedSegments: SegmentPlanner.resolvedSegmentCount(
                requested: requestedSegments,
                totalBytes: totalBytes
            ),
            minSegmentBytes: minSegmentBytes
        )
        let plan = planRanges.map { range in
            SegmentRecord(
                downloadID: record.id,
                index: range.index,
                start: range.start,
                end: range.end
            )
        }

        // Discard any previous partial, then persist record + plan
        // BEFORE creating the partial or making segment requests,
        // so a crash at any later point recovers consistently.
        deletePartial(record)
        record.finalURL = RedirectValidator
            .strippingUserinfo(metadata.finalURL).absoluteString
        record.filename = filename
        record.partialPath = partialURL(
            directory: directory, filename: filename, id: record.id
        ).path
        record.finalPath = nil
        record.totalBytes = totalBytes
        record.etag = metadata.etag
        record.state = .downloading
        record.segmentsUsed = plan.count
        record.sha256Hex = nil
        record.errorDescription = nil
        // Phase 22 (M13): record + plan atomically, before
        // the partial is created or any segment requested.
        try store.saveRecordAndPlan(record, segments: plan)

        guard let partialPath = record.partialPath else {
            throw DownloadError.filesystem("partial path missing")
        }
        do {
            try createPartial(
                at: URL(fileURLWithPath: partialPath),
                totalBytes: totalBytes
            )
        } catch let error as DownloadError {
            // Phase 32: ENOSPC keeps record + plan
            // resumable; other filesystem failures are
            // hard. (createPartial truncates, so a
            // partial may exist at full sparse size with
            // zero recorded bytes — resume revalidates
            // before trusting anything.)
            if case .insufficientSpace = error {
                record.state = .paused
            } else {
                record.state = .failed
                record.partialPath = nil
            }
            record.errorDescription = error.description
            try? store.updateDownload(record)
            throw error
        } catch {
            let mapped = DownloadError.writeFailure(
                error,
                context: "could not create partial file",
                required: totalBytes
            )
            record.state = .paused
            record.errorDescription = mapped.description
            try? store.updateDownload(record)
            throw mapped
        }

        return try await runSegmented(
            record: &record,
            metadata: metadata,
            plan: plan,
            handle: handle,
            progress: progress
        )
    }

    // MARK: Segmented run

    /// Runs the persisted plan (fresh or resumed), then verifies
    /// and finalizes. Owns all state transitions for the run.
    private func runSegmented(
        record: inout DownloadRecord,
        metadata: DownloadMetadata,
        plan: [SegmentRecord],
        handle: DownloadHandle,
        progress: (@Sendable (DownloadProgressUpdate) -> Void)?
    ) async throws -> DownloadResult {
        guard let totalBytes = record.totalBytes,
              let partialPath = record.partialPath,
              let url = URL(string: record.finalURL ?? record.url)
        else {
            throw DownloadError.invalidState(
                "download \(record.shortID) has no resumable plan"
            )
        }
        let partialURL = URL(fileURLWithPath: partialPath)
        let directory = URL(
            fileURLWithPath: record.destinationDirectory, isDirectory: true
        )
        let tracker = ResumableProgressTracker(
            totalBytes: totalBytes,
            initialCompletedBySegment: Dictionary(
                uniqueKeysWithValues: plan.map { ($0.index, $0.completedBytes) }
            ),
            progress: progress
        )
        tracker.emitCurrent()
        let controller = ResumableAbortController()

        do {
            try await runSegments(
                plan: plan,
                url: url,
                totalBytes: totalBytes,
                etag: record.etag,
                downloadID: record.id,
                partialURL: partialURL,
                handle: handle,
                tracker: tracker,
                controller: controller
            )
        } catch {
            let primary = controller.primaryFailure
                ?? (error as? ResumableSegmentAttemptError)?.failure
                ?? .download(.network("\(error)"))

            if handle.isCancelled {
                deletePartial(record)
                record.state = .cancelled
                record.partialPath = nil
                try? store.updateDownload(record)
                throw DownloadError.cancelled
            }
            if handle.isPaused {
                // Segment delegates already persisted exact
                // progress at attempt end.
                record.state = .paused
                record.errorDescription = nil
                try? store.updateDownload(record)
                throw DownloadError.paused
            }
            switch primary {
            case .paused:
                record.state = .paused
                record.errorDescription = nil
                try? store.updateDownload(record)
                throw DownloadError.paused
            case .rangeIgnored, .representationChanged:
                // Phase 20: a 200 answer to a Range request that
                // carried no If-Range validator (no strong ETag)
                // proves this host ignores ranges; remember it.
                // With If-Range sent, 200 is ambiguous
                // (representation changed) and is not recorded.
                if case .rangeIgnored = primary,
                   !ETagValidator.isStrong(record.etag),
                   let recordURL = URL(string: record.url) {
                    probeCache?.recordRangesProvenIgnored(url: recordURL)
                }
                // Plan invalid but current representation fetchable
                // whole: sequential restart, progress floored.
                // No prefetched metadata: the probe metadata
                // describes the invalidated plan/representation,
                // so the fallback re-probes with its own HEAD.
                deletePartial(record)
                guard let originalURL = URL(string: record.url) else {
                    throw DownloadError.invalidURL(record.url)
                }
                return try await sequentialRecorded(
                    record: &record,
                    url: originalURL,
                    handle: handle,
                    progress: progress,
                    progressFloor: tracker.maxReportedBytes
                )
            case .download(let error) where Self.isRecoverable(error):
                // Transient: keep partial + progress, resumable.
                record.state = .paused
                record.errorDescription = error.description
                try? store.updateDownload(record)
                throw error
            case .download(let error):
                deletePartial(record)
                record.state = .failed
                record.errorDescription = error.description
                record.partialPath = nil
                try? store.updateDownload(record)
                throw error
            }
        }

        // All segments recorded complete: ranges are proven on
        // this host (Phase 20), clearing any proven-ignored mark.
        if let recordURL = URL(string: record.url) {
            probeCache?.recordRangesProven(url: recordURL)
        }

        // Verify before the file becomes visible under its
        // final name.
        do {
            if handle.isCancelled {
                throw DownloadError.cancelled
            }
            if handle.isPaused {
                throw DownloadError.paused
            }
            // Phase 32: final size assertion — assembled
            // partial must be exactly totalBytes (regular
            // file, lstat) before hashing/finalizing.
            guard PartialFile.regularFileSize(at: partialURL)
                == totalBytes
            else {
                throw DownloadError.invalidResponse(
                    "assembled partial size does not match "
                        + "declared total \(totalBytes)"
                )
            }
            record.state = .verifying
            try? store.updateDownload(record)
            tracker.finish()
            // Phase 32: pause/cancel checked per chunk.
            let fileSHA = try SequentialDownloadEngine.sha256Hex(
                ofFileAt: partialURL, handle: handle
            )
            if let expected = record.expectedSHA256, fileSHA != expected {
                throw DownloadError.checksumMismatch(
                    expected: expected, actual: fileSHA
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
                filename: record.filename,
                directory: directory
            )
            record.state = .completed
            record.filename = finalURL.lastPathComponent
            record.finalPath = finalURL.path
            record.partialPath = nil
            record.sha256Hex = fileSHA
            record.errorDescription = nil
            // Phase 32: the verified file is already
            // final under its real name. A store failure
            // here must not report failure (queue would
            // retry/mirror and duplicate the file) nor
            // delete anything: retry the write once,
            // then return the accurate success. The
            // record may stay `verifying`; recovery
            // flips it to paused and a resume restarts
            // clean (partial path no longer exists),
            // which is visible and safe, unlike a
            // silently orphaned "failed" download.
            do {
                try store.updateDownload(record)
            } catch {
                try? store.updateDownload(record)
            }
            return DownloadResult(
                fileURL: finalURL,
                filename: finalURL.lastPathComponent,
                byteCount: totalBytes,
                sha256Hex: fileSHA,
                finalURL: metadata.finalURL,
                metadata: metadata,
                segmentsUsed: plan.count,
                downloadID: record.id
            )
        } catch let error as DownloadError {
            if error == .cancelled {
                deletePartial(record)
                record.state = .cancelled
                record.partialPath = nil
            } else if error == .paused
                || Self.isRecoverable(error) {
                // Phase 32: pause in verify and ENOSPC /
                // transient verify failures keep the
                // partial + recorded plan; resume
                // revalidates and re-verifies.
                record.state = .paused
                record.errorDescription = error == .paused
                    ? nil : error.description
            } else {
                deletePartial(record)
                record.state = .failed
                record.errorDescription = error.description
                record.partialPath = nil
            }
            try? store.updateDownload(record)
            throw error
        } catch {
            let mapped = DownloadError.writeFailure(
                error,
                context: "verification failed",
                required: totalBytes
            )
            if Self.isRecoverable(mapped) {
                record.state = .paused
                record.errorDescription = mapped.description
            } else {
                deletePartial(record)
                record.state = .failed
                record.errorDescription = mapped.description
                record.partialPath = nil
            }
            try? store.updateDownload(record)
            throw mapped
        }
    }

    /// Failures that leave a resumable paused download
    /// instead of a failed one: the transient set plus
    /// HTTP 403 (Phase 24; see
    /// `HTTPFailureClassifier.leavesResumable`). Kept as
    /// the engine-facing name; the classifier is the
    /// single source of truth.
    static func isRecoverable(_ error: DownloadError) -> Bool {
        HTTPFailureClassifier.leavesResumable(error)
    }

    // MARK: Sequential recorded fallback

    /// Sequential download with history recording. Not
    /// resumable from progress: pause discards the
    /// partial, persists `.paused`, and throws
    /// `.pauseUnsupported` (BUG-03).
    /// `prefetchedMetadata` (Phase 20) is metadata probed moments
    /// earlier in this same call, reused instead of a second
    /// HEAD; nil when the caller has none or knows it is stale.
    private func sequentialRecorded(
        record: inout DownloadRecord,
        url: URL,
        handle: DownloadHandle,
        progress: (@Sendable (DownloadProgressUpdate) -> Void)?,
        progressFloor: Int64,
        prefetchedMetadata: DownloadMetadata? = nil
    ) async throws -> DownloadResult {
        record.state = .downloading
        record.segmentsUsed = 1
        record.partialPath = nil
        record.errorDescription = nil
        // Phase 22 (M13): record + cleared plan atomically.
        try store.saveRecordAndPlan(record, segments: [])
        // BUG-03: expose pause capability to the queue/UI
        // so the user can be warned before discarding.
        handle.markNonResumable()

        let directory = URL(
            fileURLWithPath: record.destinationDirectory, isDirectory: true
        )
        let floor = ResumableProgressFloor(
            floor: progressFloor, progress: progress
        )
        do {
            let result = try await sequentialEngine.download(
                url: url,
                toDirectory: directory,
                expectedSHA256: record.expectedSHA256,
                handle: handle,
                progress: { floor.report($0) },
                prefetchedMetadata: prefetchedMetadata
            )
            record.state = .completed
            record.filename = result.filename
            record.finalPath = result.fileURL.path
            record.finalURL = RedirectValidator
                .strippingUserinfo(result.finalURL).absoluteString
            record.totalBytes = result.byteCount
            record.etag = result.metadata.etag ?? record.etag
            record.sha256Hex = result.sha256Hex
            record.errorDescription = nil
            // Phase 32: file already finalized; a store
            // failure must not turn success into a
            // retry/mirror duplicate (see runSegmented).
            do {
                try store.updateDownload(record)
            } catch {
                try? store.updateDownload(record)
            }
            return DownloadResult(
                fileURL: result.fileURL,
                filename: result.filename,
                byteCount: result.byteCount,
                sha256Hex: result.sha256Hex,
                finalURL: result.finalURL,
                metadata: result.metadata,
                segmentsUsed: 1,
                downloadID: record.id
            )
        } catch let error as DownloadError {
            if handle.isPaused, !handle.isCancelled {
                // BUG-03: paused, not cancelled — Resume
                // restarts from the beginning under the
                // same record (checksum preserved).
                record.state = .paused
                record.errorDescription =
                    "this server does not support safe resume; "
                    + "the downloaded portion was discarded. "
                    + "Resume restarts from the beginning."
                try? store.updateDownload(record)
                throw DownloadError.pauseUnsupported(
                    "this download cannot resume from progress "
                        + "(unknown size, ranges unavailable, or "
                        + "weak validator); the downloaded portion "
                        + "was discarded and Resume restarts from "
                        + "the beginning"
                )
            }
            if error == .cancelled || handle.isCancelled {
                record.state = .cancelled
                try? store.updateDownload(record)
                throw DownloadError.cancelled
            }
            // Phase 24: a sequential-recorded download
            // (unknown size / no ranges) that fails
            // transiently or with 403/429 now leaves the
            // record `paused` with no plan, exactly like
            // a segmented transient failure, so the
            // queue can apply its retry classification
            // (403 once, 429/transient budget) and a
            // manual resume restarts fresh under the
            // same record. There is no partial to keep
            // (the sequential engine deleted it) and no
            // recorded bytes, so nothing can be mixed.
            // User pause above still wins
            // (.pauseUnsupported), and hard failures
            // still mark `failed` below.
            if HTTPFailureClassifier.leavesResumable(error) {
                record.state = .paused
                record.errorDescription = error.description
                try? store.updateDownload(record)
                throw error
            }
            record.state = .failed
            record.errorDescription = error.description
            try? store.updateDownload(record)
            throw error
        }
    }

    // MARK: Segment execution

    private func runSegments(
        plan: [SegmentRecord],
        url: URL,
        totalBytes: Int64,
        etag: String?,
        downloadID: UUID,
        partialURL: URL,
        handle: DownloadHandle,
        tracker: ResumableProgressTracker,
        controller: ResumableAbortController
    ) async throws {
        let ifRangeETag: String?
        if ETagValidator.isStrong(etag) {
            ifRangeETag = etag
        } else {
            ifRangeETag = nil
        }
        // Parts tile each stored segment's remaining range. The
        // stored plan never changes within a run; stealing only
        // splits parts in memory, and recorded progress stays the
        // contiguous flushed prefix (see WorkStealing.swift).
        let coordinator = WorkStealingCoordinator(
            segments: plan.map {
                WorkStealingCoordinator.SegmentInput(
                    index: $0.index, start: $0.start, end: $0.end,
                    initialCompleted: $0.completedBytes
                )
            }
        )
        let workerCount = plan.filter { !$0.isComplete }.count
        guard workerCount > 0 else { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<workerCount {
                group.addTask {
                    try await self.workLoop(
                        url: url,
                        totalBytes: totalBytes,
                        ifRangeETag: ifRangeETag,
                        expectedETag: etag,
                        downloadID: downloadID,
                        partialURL: partialURL,
                        handle: handle,
                        tracker: tracker,
                        controller: controller,
                        coordinator: coordinator
                    )
                }
            }
            for try await _ in group {}
        }
    }

    /// One worker: claim a part (initial, else stolen tail),
    /// download it, repeat. Exits when nothing is claimable or
    /// stealable — remainders only shrink, so nothing becomes
    /// stealable later.
    private func workLoop(
        url: URL,
        totalBytes: Int64,
        ifRangeETag: String?,
        expectedETag: String?,
        downloadID: UUID,
        partialURL: URL,
        handle: DownloadHandle,
        tracker: ResumableProgressTracker,
        controller: ResumableAbortController,
        coordinator: WorkStealingCoordinator
    ) async throws {
        while true {
            if handle.isCancelled {
                throw ResumableSegmentAttemptError(
                    failure: .download(.cancelled),
                    receivedThisAttempt: 0
                )
            }
            if handle.isPaused {
                controller.abort(with: .paused)
                throw ResumableSegmentAttemptError(
                    failure: .paused, receivedThisAttempt: 0
                )
            }
            if controller.isAborted {
                throw ResumableSegmentAttemptError(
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
                downloadID: downloadID,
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
    /// attempt from the bytes already written. The effective end
    /// is re-read before every attempt: a steal during backoff
    /// shrinks what this worker still owes.
    private func downloadPart(
        item: SegmentWorkItem,
        url: URL,
        totalBytes: Int64,
        ifRangeETag: String?,
        expectedETag: String?,
        downloadID: UUID,
        partialURL: URL,
        handle: DownloadHandle,
        tracker: ResumableProgressTracker,
        controller: ResumableAbortController,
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
                throw ResumableSegmentAttemptError(
                    failure: .download(.cancelled),
                    receivedThisAttempt: 0
                )
            }
            if handle.isPaused {
                controller.abort(with: .paused)
                throw ResumableSegmentAttemptError(
                    failure: .paused, receivedThisAttempt: 0
                )
            }
            if controller.isAborted {
                throw ResumableSegmentAttemptError(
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
                    downloadID: downloadID,
                    partialURL: partialURL,
                    handle: handle,
                    tracker: tracker,
                    controller: controller,
                    coordinator: coordinator
                )
                return
            } catch let attemptError as ResumableSegmentAttemptError {
                // Bytes this attempt wrote are recorded (as part of
                // the contiguous prefix) and valid; a retry resumes
                // after them.
                cursor = min(
                    effectiveEnd,
                    cursor + attemptError.receivedThisAttempt
                )
                // BUG-05: full receipt only completes the part
                // for benign transport endings; flush/filesystem
                // and other errors fall through to classification.
                if cursor >= coordinator.effectiveEnd(partID: item.partID),
                   case .download(let error) = attemptError.failure,
                   partCompletionIsBenign(error) {
                    return
                }
                if handle.isCancelled {
                    throw ResumableSegmentAttemptError(
                        failure: .download(.cancelled),
                        receivedThisAttempt: 0
                    )
                }
                if handle.isPaused {
                    controller.abort(with: .paused)
                    throw attemptError
                }
                switch attemptError.failure {
                case .paused, .rangeIgnored, .representationChanged:
                    controller.abort(with: attemptError.failure)
                    throw attemptError
                case .download(let error):
                    // Phase 24: classifier part decision
                    // (never 403 in place; Retry-After
                    // honored to the segment cap, longer
                    // waits bubble to the queue).
                    if let delay = HTTPFailureClassifier
                        .segmentRetryDelay(
                            error: error,
                            retryAfter: attemptError.retryAfter,
                            attempt: attempt
                        ),
                       attempt <= maxSegmentRetries,
                       !controller.isAborted {
                        // Phase 32: pause/cancel/abort
                        // interrupt the backoff (up to
                        // 30s) instead of waiting it out.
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
                            throw ResumableSegmentAttemptError(
                                failure: .download(.cancelled),
                                receivedThisAttempt: 0
                            )
                        }
                        if handle.isPaused {
                            controller.abort(with: .paused)
                            throw ResumableSegmentAttemptError(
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

    private func transferPartOnce(
        item: SegmentWorkItem,
        requestStart: Int64,
        requestEnd: Int64,
        url: URL,
        totalBytes: Int64,
        ifRangeETag: String?,
        expectedETag: String?,
        downloadID: UUID,
        partialURL: URL,
        handle: DownloadHandle,
        tracker: ResumableProgressTracker,
        controller: ResumableAbortController,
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

        let store = self.store
        let segmentIndex = item.segmentIndex
        let delegate = ResumableSegmentDelegate(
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
            persist: { completed, isComplete in
                // Best-effort: a failed record only costs
                // re-downloaded bytes on resume, never corruption
                // (see delegate invariant).
                try? store.updateSegmentProgress(
                    downloadID: downloadID,
                    index: segmentIndex,
                    completedBytes: completed,
                    state: isComplete ? .completed : .pending
                )
            },
            rateLimiter: rateLimiter,
            throttleShouldContinue: {
                !handle.isCancelled && !handle.isPaused
                    && !controller.isAborted
            },
            fileSynchronizer: fileSynchronizer
        )
        let delegateQueue = OperationQueue()
        delegateQueue.name = "FluxoraEngine.resumable-segment-\(item.segmentIndex)-part-\(item.partID)"
        delegateQueue.maxConcurrentOperationCount = 1

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeoutSeconds
        configuration.waitsForConnectivity = false
        // Phase 24 (HTTP/2 check): nothing disables
        // HTTP/2; per-part sessions, see segmented.
        // Phase 32: one task per session (aggregate cap
        // is HostConnectionLimiter).
        configuration.httpMaximumConnectionsPerHost = 1
        let session = URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: delegateQueue
        )
        defer { session.finishTasksAndInvalidate() }

        // Phase 32: aggregate per-host part cap.
        // Phase 34 (C1): acquire BEFORE creating /
        // registering the task. Registering first let
        // pause/cancel/abort cancel a not-yet-resumed
        // task during the (unbounded) limiter wait, so
        // didCompleteWithError could fire before the
        // continuation existed. The delegate's
        // TransferContinuationGate covers the residual
        // race after registration.
        let acquired = await HostConnectionLimiter.shared
            .acquire(url: url) {
                !handle.isCancelled && !handle.isPaused
                    && !controller.isAborted
            }
        guard acquired else {
            if handle.isPaused, !handle.isCancelled {
                controller.abort(with: .paused)
                throw ResumableSegmentAttemptError(
                    failure: .paused, receivedThisAttempt: 0
                )
            }
            throw ResumableSegmentAttemptError(
                failure: controller.primaryFailure
                    ?? .download(.cancelled),
                receivedThisAttempt: 0
            )
        }
        defer { HostConnectionLimiter.shared.release(url: url) }

        // Phase 34 (H2): re-validate the resolved
        // host immediately before connecting. The
        // probe-time gate does not cover DNS flipping
        // inward afterwards (TTL-0 rebinding, long
        // retry backoff, scheduled resume); each part
        // attempt opens a fresh connection. Literal/
        // local hosts decide synchronously. A blocked
        // host throws .invalidURL, which the segment
        // retry classifier never retries; a resolution
        // failure is .network (transient).
        do {
            try await RedirectValidator.requireResolvedHost(
                url: url, initialURL: url
            )
        } catch let error as DownloadError {
            throw ResumableSegmentAttemptError(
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

    // MARK: Helpers

    /// Probing for a segmented/resumable run: HEAD with a ranged
    /// GET probe behind it (Phase 14), superseding the Phase 5
    /// retry-HEAD-once behavior. A transient HEAD failure or a
    /// server without HEAD recovers through the GET probe instead
    /// of silently downgrading a resumable download to sequential;
    /// probing is bounded by two short timeouts. Pause/cancel
    /// during probing is honored by the caller immediately after.
    private func probe(
        url: URL,
        handle: DownloadHandle,
        applyRangesIgnoredHint: Bool = true
    ) async throws -> DownloadMetadata {
        _ = handle // checked by callers before/after probing
        return try await sequentialEngine.probeForSegmentation(
            url: url,
            applyRangesIgnoredHint: applyRangesIgnoredHint
        )
    }

    /// Deterministic partial name derived from the download ID, so
    /// recovery can always find it: `.<filename>.fluxora-partial-<id>`.
    private func partialURL(
        directory: URL,
        filename: String,
        id: UUID
    ) -> URL {
        directory.appendingPathComponent(
            ".\(FilenameSanitizer.sanitizedOrDefault(filename))"
                + ".fluxora-partial-\(id.uuidString.lowercased())"
        )
    }

    private func deletePartial(_ record: DownloadRecord) {
        // Phase 32: only ever delete the deterministic
        // partial inside the recorded destination. A
        // tampered partialPath pointing elsewhere is
        // left strictly alone.
        guard let partialPath = record.partialPath,
              PartialPathValidator.isTrusted(
                  partialPath: partialPath,
                  destinationDirectory:
                      record.destinationDirectory,
                  id: record.id
              )
        else { return }
        try? FileManager.default.removeItem(atPath: partialPath)
    }

    /// Phase 32: orphan partial sweep. Lists hidden
    /// `.fluxora-partial-` files in `directory` that no
    /// record references and that are older than
    /// `maxAge` (default 7 days), deletes them, and
    /// returns the deleted URLs. Symlinks and other
    /// non-regular entries are never touched; partials
    /// referenced by any record (paused downloads) are
    /// always kept regardless of age. Explicit-call
    /// only — the engine never sweeps on its own, so a
    /// second process's in-flight partial younger than
    /// `maxAge` is safe, and callers should still only
    /// sweep directories they own.
    @discardableResult
    public func sweepOrphanPartials(
        in directory: URL,
        maxAge: TimeInterval = 7 * 24 * 3600,
        now: Date = Date()
    ) throws -> [URL] {
        // Phase 34 (M5): canonicalize BOTH sides.
        // Recorded partialPaths and the swept
        // directory can spell the same file through
        // different symlink/standardization forms
        // (/var vs /private/var, a symlinked download
        // folder, `..` components); a raw string
        // compare then treated a referenced partial
        // as an orphan and deleted it.
        func canonicalPath(_ path: String) -> String {
            URL(fileURLWithPath: path)
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
        }
        // Phase 34 (L4): single-column query instead
        // of decoding the whole table.
        let referenced = Set(
            try store.referencedPartialPaths()
                .map(canonicalPath)
        )
        let names = try FileManager.default
            .contentsOfDirectory(atPath: directory.path)
        var deleted: [URL] = []
        for name in names
        where name.hasPrefix(".")
            && name.contains(".fluxora-partial-") {
            let url = directory.appendingPathComponent(name)
            let attributes = try? FileManager.default
                .attributesOfItem(atPath: url.path)
            guard !referenced.contains(canonicalPath(url.path)),
                  PartialFile.isRegularFile(at: url),
                  let modified = attributes?[
                      .modificationDate
                  ] as? Date,
                  now.timeIntervalSince(modified) > maxAge
            else { continue }
            try FileManager.default.removeItem(at: url)
            deleted.append(url)
        }
        return deleted
    }

    /// Creates/truncates the partial to exactly `totalBytes`
    /// (Phase 24: best-effort F_PREALLOCATE first, silent
    /// fallback; unwritten regions read as zeros and are
    /// never trusted — only recorded segment progress counts).
    private func createPartial(at url: URL, totalBytes: Int64) throws {
        // Phase 22 (M2): never follow a symlink at the
        // deterministic partial path. A regular file is
        // truncated in place; a symlink is unlinked and
        // recreated fresh (target untouched); anything else
        // is a hard failure.
        let file = try PartialFile.openOrCreateTruncating(
            at: url, totalBytes: totalBytes
        )
        try? file.close()
    }

    /// Atomic collision-safe finalize (duplicated from Phase 3/4;
    /// never overwrites).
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


// MARK: - Phase 32 resume/partial/run guards

/// Phase 32 (H3): classification of a resume probe.
/// Only proven answers may destroy recorded progress.
enum ResumeProbeDecision: Sendable, Equatable {
    /// Validators match; fetch missing sub-ranges.
    case trusted
    /// Probe produced no trustworthy answer (network /
    /// HEAD+range probe failure). Keep partial + plan,
    /// stay paused, surface a transient error.
    case inconclusive
    /// Probe answered and the representation provably
    /// differs (size changed, or ETag missing/weak/
    /// changed on a successful probe). Restart clean.
    case provenMismatch
    /// Validators match but ranges are proven
    /// unavailable now. Sequential restart.
    case rangesUnavailable

    static func classify(
        metadata: DownloadMetadata,
        recordedETag: String?,
        totalBytes: Int64
    ) -> ResumeProbeDecision {
        guard metadata.probeSucceeded else {
            return .inconclusive
        }
        if let length = metadata.contentLength,
           length != totalBytes {
            return .provenMismatch
        }
        guard ETagValidator.resumeValidatorsMatch(
            recorded: recordedETag, probe: metadata.etag
        ) else {
            return .provenMismatch
        }
        guard metadata.acceptsRanges else {
            return .rangesUnavailable
        }
        // A successful probe with matching strong ETag,
        // ranges, and no contradicting length is trusted
        // even when it omits Content-Length: every 206
        // still validates Content-Range total exactly.
        return .trusted
    }
}

/// Phase 32: a stored `partialPath` is trusted only when
/// it names the deterministic partial file directly
/// inside the recorded destination directory:
/// `.<name>.fluxora-partial-<record-id-lowercase>`.
/// Anything else (absolute escape, `..`, another
/// download's partial, a plain filename) is untrusted
/// and must never be read, written, or deleted.
enum PartialPathValidator {
    static func isTrusted(
        partialPath: String,
        destinationDirectory: String,
        id: UUID
    ) -> Bool {
        let directory = URL(
            fileURLWithPath: destinationDirectory,
            isDirectory: true
        ).standardizedFileURL.path
        let partial = URL(fileURLWithPath: partialPath)
            .standardizedFileURL
        guard partial.deletingLastPathComponent().path
            == directory
        else { return false }
        let name = partial.lastPathComponent
        return name.hasPrefix(".")
            && name.hasSuffix(
                ".fluxora-partial-"
                    + id.uuidString.lowercased()
            )
    }
}

/// Phase 32: process-wide registry of in-flight record
/// IDs, so `download`/`resume` for the same record can
/// never run twice concurrently in this process even if
/// a caller (or a second queue) asks. The queue's own
/// active registry remains the scheduler-level guard;
/// this is the engine-level backstop. Cross-process
/// exclusion stays with `DatabaseLock`.
///
/// `@unchecked Sendable` justification: the set is
/// touched only under `lock`.
final class ActiveRunRegistry: @unchecked Sendable {
    static let shared = ActiveRunRegistry()

    private let lock = NSLock()
    private var activeIDs: Set<UUID> = []

    /// Claims `id`; false when already running.
    func claim(_ id: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return activeIDs.insert(id).inserted
    }

    func release(_ id: UUID) {
        lock.lock()
        activeIDs.remove(id)
        lock.unlock()
    }
}
