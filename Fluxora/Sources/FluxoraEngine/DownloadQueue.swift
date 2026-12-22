import FluxoraStore
import Foundation

/// Events emitted by `DownloadQueue` for UI/CLI reporting.
///
/// Delivery is synchronous on whichever thread produced the event
/// (queue actor or a download's progress callback); handlers must
/// be cheap and thread-safe.
public enum QueueEvent: Sendable {
    /// Record created in `queued` state; no network yet.
    case queued(UUID)
    /// A slot freed and this download started transferring.
    case started(UUID)
    /// Live progress from the engine (throttled by the engine).
    case progress(UUID, DownloadProgressUpdate)
    /// Verified and finalized.
    case completed(UUID, DownloadResult)
    /// Hard failure, or transient failure with the retry budget
    /// exhausted (record then stays `paused`, resumable manually).
    /// Associated value is a human-readable description.
    case failed(UUID, String)
    /// Paused by the user (or queue stop); never auto-retried.
    case paused(UUID)
    /// Cancelled by the user; partial deleted by the engine.
    case cancelled(UUID)
    /// Transient failure; automatic retry scheduled. `attempt`
    /// is the 1-based retry number about to be waited for.
    case retryScheduled(UUID, attempt: Int, at: Date)
    /// BUG-06: the store could not be read while scheduling.
    /// Queued work is NOT idle and not abandoned: the scheduler
    /// retries with bounded backoff. Emitted once per failure
    /// streak; associated value describes the storage error.
    case storageError(String)
}

/// Persistent download queue + scheduler (Phase 6).
///
/// Model: every download is a `DownloadRecord` in the Phase 5
/// store. `queued` records wait; at most `maxConcurrent` transfer
/// at once through `ResumableDownloadEngine.resume(id:)`, which
/// handles both fresh queued records (start-from-scratch path)
/// and paused ones (validator-checked sub-range resume). Start
/// order is priority descending, then FIFO `queueSequence`.
/// A queued record is eligible only at/after
/// `max(scheduledStartAt, nextRetryAt)`; ineligible records never
/// block eligible lower-priority work.
///
/// Transient failures (engine leaves the record `paused` and
/// throws the original recoverable error) are retried by the
/// queue with exponential backoff up to `maxRetries`; user pauses
/// are tracked explicitly and never auto-retried. The distinction
/// is reliable because a user pause always goes through this
/// queue's handle registry (`userPausedIDs`), while a transient
/// pause throws a recoverable `DownloadError` with no user
/// request recorded.
///
/// Phase 24 additions (see RetryMirror.swift for the full
/// layering): HTTP 403 gets exactly one automatic retry
/// (separate budget, `Retry-After` honored capped); 429 and
/// other transient delays honor `Retry-After` as a floor;
/// an optional per-download mirror URL is tried once, as a
/// NEW record, only after hard failure or exhausted
/// budgets. Mirror/forbidden-retry state is in-memory in
/// this actor (no store schema change in this phase): an
/// app restart before the failure loses the mirror, which
/// is safe (primary behavior unchanged) but means the
/// Add-sheet mirror is best-effort until a store column
/// persists it — see NOTES-B.md for the contract.
///
/// Download state lives in the store (Phase 24 mirror /
/// 403-budget state above is the in-memory exception), so
/// a new queue instance
/// over the same database picks up exactly where the old one left
/// off. `recoverAndRequeue()` flips crash-interrupted downloads
/// back to `queued`; user-paused downloads stay paused.
///
/// Concurrency: an actor owns the active-task registry; downloads
/// run in detached tasks reporting back to the actor, so
/// `pause`/`cancel`/`enqueue` stay responsive while transfers
/// run. The engine and store are `Sendable`/serialized.
public actor DownloadQueue {
    /// Engine performing the transfers (also owns the store).
    public nonisolated let engine: ResumableDownloadEngine
    /// Maximum simultaneous downloads, clamped to 1...8.
    public nonisolated let maxConcurrent: Int
    /// Queue-level transient retries per download (default 3).
    /// After exhaustion the record stays `paused`.
    public nonisolated let maxRetries: Int
    /// First retry delay; doubles per attempt.
    public nonisolated let retryBaseDelay: TimeInterval
    /// Retry delay cap.
    public nonisolated let maxRetryDelay: TimeInterval

    private var eventHandler: (@Sendable (QueueEvent) -> Void)?
    /// BUG-06: consecutive schedule() store-read failures.
    private var storageFailureStreak = 0

    private struct ActiveDownload {
        let handle: DownloadHandle
        let task: Task<Void, Never>
    }

    private var running = false
    private var active: [UUID: ActiveDownload] = [:]
    /// IDs the user explicitly paused (active or via stop/pauseAll).
    /// Their `.paused` outcome must not be treated as transient.
    private var userPausedIDs: Set<UUID> = []
    private var userCancelledIDs: Set<UUID> = []
    /// Priority changes requested while active. The engine writes
    /// whole records from its own copy, so an active priority
    /// change is re-applied when the download finishes instead of
    /// being silently overwritten.
    private var pendingPriorities: [UUID: Int] = [:]
    /// Phase 24: IDs that already consumed their one
    /// automatic HTTP 403 retry. Cleared by manual
    /// resume (a fresh user decision, like `retryCount`).
    private var forbiddenRetriedIDs: Set<UUID> = []
    /// Phase 24: mirror URL per download ID, supplied at
    /// enqueue. Removed when spawned, cancelled, or
    /// completed. In-memory only (see header note).
    private var mirrorURLs: [UUID: URL] = [:]
    /// Phase 24: original ID -> spawned mirror record
    /// ID, so the app can link the two rows.
    private var mirrorSpawnedIDs: [UUID: UUID] = [:]
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var timerTask: Task<Void, Never>?
    /// Phase 32: resume requested while the download was
    /// active-but-pausing. The engine handle cannot be
    /// un-paused (its tasks are cancelled), so the resume
    /// is honored by requeueing in `finish` instead of
    /// being silently dropped (the old `resume` returned
    /// immediately for active downloads).
    private var resumeAfterPauseIDs: Set<UUID> = []
    /// Phase 32: `stop()` awaits active tasks on an
    /// actor, which is reentrant — `start()`/`schedule()`
    /// during that await must not restart downloads the
    /// stop is pausing. While `stopping` is true,
    /// scheduling is deferred; `stop` re-schedules at
    /// the end if `start` was requested meanwhile.
    private var stopping = false

    public init(
        engine: ResumableDownloadEngine,
        maxConcurrent: Int = 3,
        maxRetries: Int = 3,
        retryBaseDelay: TimeInterval = 5,
        maxRetryDelay: TimeInterval = 300,
        eventHandler: (@Sendable (QueueEvent) -> Void)? = nil
    ) {
        self.engine = engine
        self.maxConcurrent = min(max(maxConcurrent, 1), 8)
        self.maxRetries = max(maxRetries, 0)
        self.retryBaseDelay = max(retryBaseDelay, 0.01)
        self.maxRetryDelay = max(maxRetryDelay, retryBaseDelay)
        self.eventHandler = eventHandler
    }

    private var store: DownloadStore { engine.store }

    /// Installs/replaces the event handler (BUG-06: lets the
    /// app wire storage-error alerts after model init, when a
    /// weak self capture becomes possible).
    public func setEventHandler(
        _ handler: (@Sendable (QueueEvent) -> Void)?
    ) {
        eventHandler = handler
    }

    // MARK: Enqueue

    /// Creates a `queued` record without starting any network
    /// activity and returns its ID. If the queue is running and a
    /// slot is free, the download may start immediately after.
    ///
    /// Record creation mirrors `ResumableDownloadEngine.download`'s
    /// initial record (same filename determination and
    /// deterministic partial path) because the engine has no
    /// create-only API; when the scheduler later calls
    /// `engine.resume(id:)`, a queued record with no plan takes
    /// the engine's start-fresh path, which re-derives filename
    /// and partial path identically. Keep the two in sync.
    /// Phase 24: `mirrorURL` is the optional fallback
    /// tried once, as a new record, if this download
    /// hard-fails (see `MirrorPolicy`). It is validated
    /// exactly like the primary and must differ from it.
    /// Enqueueing also fire-and-forget DNS-prewarms the
    /// primary (and mirror) host — resolve-only, no
    /// request; see `DNSPrewarm` for the contract.
    @discardableResult
    public func enqueue(
        url: URL,
        toDirectory directory: URL,
        segments: Int? = nil,
        expectedSHA256: String? = nil,
        priority: Int = 0,
        scheduledStartAt: Date? = nil,
        mirrorURL: URL? = nil
    ) throws -> UUID {
        try SequentialDownloadEngine.validate(url: url)
        let mirror = try MirrorPolicy.validatedMirror(
            primary: url, mirror: mirrorURL
        )
        let expected = try SequentialDownloadEngine
            .validateExpectedSHA256(expectedSHA256)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
        } catch {
            throw DownloadError.filesystem(
                "could not create destination directory "
                    + "\(directory.path): \(error.localizedDescription)"
            )
        }
        let id = UUID()
        let filename = FilenameSanitizer.determineFilename(
            contentDisposition: nil, finalURL: url
        )
        var record = DownloadRecord(
            id: id,
            url: url.absoluteString,
            filename: filename,
            destinationDirectory: directory.path,
            state: .queued,
            // nil = adaptive (Phase 20): 0 sentinel
            // until the engine plans and overwrites.
            segmentsUsed: segments.map {
                min(max($0, 1), SegmentPlanner.maxSegments)
            } ?? 0,
            expectedSHA256: expected,
            priority: priority,
            scheduledStartAt: scheduledStartAt
        )
        record.partialPath = directory
            .appendingPathComponent(
                ".\(filename).fluxora-partial-"
                    + id.uuidString.lowercased()
            ).path
        try store.insertDownload(record)
        if let mirror {
            mirrorURLs[id] = mirror
        }
        DNSPrewarm.prewarmInBackground(
            urls: [url, mirror].compactMap { $0 }
        )
        emit(.queued(id))
        schedule()
        return id
    }

    /// Phase 24: mirror record spawned for `id`, if the
    /// primary hard-failed and its mirror was started.
    public func mirrorRecordID(for id: UUID) -> UUID? {
        mirrorSpawnedIDs[id]
    }

    /// Phase 24: mirror still pending for `id` (not yet
    /// spawned), for Add-sheet/list display.
    public func pendingMirrorURL(for id: UUID) -> URL? {
        mirrorURLs[id]
    }

    /// Phase 32: insecure-mirror warning for `id`, for
    /// the UI to show next to the pending mirror (see
    /// `MirrorPolicy.insecureMirrorWarning`). Nil when
    /// no mirror is pending or it raises no warning.
    public func pendingMirrorWarning(for id: UUID) -> String? {
        guard let mirror = mirrorURLs[id],
              let record = try? store.download(id: id),
              let primary = URL(string: record.url)
        else { return nil }
        return MirrorPolicy.insecureMirrorWarning(
            primary: primary, mirror: mirror,
            filename: record.filename
        )
    }

    // MARK: Lifecycle

    /// Begins processing: eligible queued downloads start up to
    /// the concurrency limit, and a timer wakes the scheduler for
    /// future scheduled/retry eligibility. Idempotent.
    public func start() {
        running = true
        schedule()
    }

    /// Stops the scheduler and pauses active downloads (records
    /// stay `paused`, partials kept, resumable via `resume(id:)`
    /// or `resumeAll()`). Queued downloads stay queued. Returns
    /// after active transfers have actually stopped.
    public func stop() async {
        // Phase 34 (M3): clear `running` FIRST, before
        // the reentrancy guard. stop -> start -> stop
        // previously restarted the queue: the second
        // stop joined the first without clearing the
        // `running` the intervening start had set, so
        // the first stop honored that start at its end
        // even though stop was the last word.
        running = false
        // Phase 32: reentrant stop() calls join the
        // in-progress stop instead of double-pausing.
        guard !stopping else {
            let tasks = active.values.map(\.task)
            for task in tasks { await task.value }
            return
        }
        stopping = true
        timerTask?.cancel()
        timerTask = nil
        let tasks = active.values.map(\.task)
        for (id, download) in active {
            userPausedIDs.insert(id)
            resumeAfterPauseIDs.remove(id)
            download.handle.pause()
        }
        for task in tasks {
            await task.value
        }
        stopping = false
        // A start() that arrived during the await set
        // `running` but could not schedule; honor it now.
        if running {
            schedule()
        }
        notifyWaitersIfIdle()
    }

    public var isRunning: Bool { running }

    /// IDs currently transferring through this queue instance.
    public func activeIDs() -> [UUID] {
        Array(active.keys)
    }

    /// Waits until the queue is idle: nothing active and — while
    /// running — no queued downloads left, including ones waiting
    /// for a scheduled start or retry backoff (the scheduler
    /// timer will start those, so they are pending work, not
    /// idle). Paused/terminal records never block. If the queue
    /// is not running, returns once nothing is active (queued
    /// work remains for a later `start()`).
    public func waitUntilIdle() async {
        if isIdle { return }
        await withCheckedContinuation { continuation in
            idleWaiters.append(continuation)
        }
    }

    private var isIdle: Bool {
        guard active.isEmpty else { return false }
        guard running else { return true }
        // BUG-06: a failed store read is not an empty queue.
        guard let queued = try? store.queuedDownloads()
        else { return false }
        return queued.isEmpty
    }

    /// Earliest future eligibility among queued downloads, for
    /// CLI reporting. Nil when nothing is waiting on a timer.
    public func nextEligibilityDate() throws -> Date? {
        let now = Date()
        return try store.queuedDownloads()
            .compactMap(\.queueEligibleAt)
            .filter { $0 > now }
            .min()
    }

    // MARK: Per-download control

    /// Pauses a queued or active download. Paused downloads are
    /// never auto-retried or auto-started; `resume(id:)` or
    /// `resumeAll()` requeues them. Pausing an already-paused
    /// download is a no-op.
    public func pause(id: UUID) throws {
        if let download = active[id] {
            userPausedIDs.insert(id)
            resumeAfterPauseIDs.remove(id)
            download.handle.pause()
            return
        }
        guard var record = try store.download(id: id) else {
            throw DownloadError.downloadNotFound(id.uuidString)
        }
        switch record.state {
        case .queued:
            record.state = .paused
            record.nextRetryAt = nil
            try store.updateDownload(record)
            emit(.paused(id))
            schedule()
        case .paused:
            return
        case .downloading, .verifying:
            throw DownloadError.invalidState(
                "download \(record.shortID) is active outside this queue"
            )
        case .completed, .failed, .cancelled:
            throw DownloadError.invalidState(
                "download \(record.shortID) is \(record.state.rawValue)"
            )
        }
    }

    /// BUG-03: whether pausing this download now would
    /// discard downloaded bytes. True only for an active
    /// sequential (non-resumable) transfer; queued and
    /// segmented downloads pause safely.
    public func pauseWouldDiscardProgress(id: UUID) -> Bool {
        active[id]?.handle.isNonResumable ?? false
    }

    /// BUG-03: whether any active download would discard
    /// progress on Pause All.
    public func pauseAllWouldDiscardProgress() -> Bool {
        active.values.contains {
            $0.handle.isNonResumable
        }
    }

    /// Requeues a paused download (resetting its retry budget —
    /// a manual resume is a fresh decision) or nudges a queued
    /// one eligible immediately, clearing any retry backoff. A
    /// future `scheduledStartAt` is kept: resume does not
    /// override an explicit schedule.
    public func resume(id: UUID) throws {
        if active[id] != nil {
            // Phase 32: pause-then-resume while active
            // must not be lost. If a pause is in flight,
            // remember to requeue when it lands; if the
            // download is simply running, resume is a
            // no-op as before.
            if userPausedIDs.contains(id) {
                resumeAfterPauseIDs.insert(id)
            }
            return
        }
        guard var record = try store.download(id: id) else {
            throw DownloadError.downloadNotFound(id.uuidString)
        }
        switch record.state {
        case .paused, .queued:
            record.state = .queued
            record.nextRetryAt = nil
            record.retryCount = 0
            record.errorDescription = nil
            try store.updateDownload(record)
            userPausedIDs.remove(id)
            // Phase 24: manual resume is a fresh decision;
            // the one-403-retry budget resets with
            // `retryCount` above.
            forbiddenRetriedIDs.remove(id)
            schedule()
        case .downloading, .verifying:
            throw DownloadError.invalidState(
                "download \(record.shortID) is active outside this queue"
            )
        case .completed, .failed, .cancelled:
            throw DownloadError.invalidState(
                "download \(record.shortID) is \(record.state.rawValue) "
                    + "and cannot resume"
            )
        }
    }

    /// Cancels a queued, paused, or active download. The partial
    /// file is deleted by the engine; the record stays as
    /// `cancelled` history.
    public func cancel(id: UUID) throws {
        resumeAfterPauseIDs.remove(id)
        if let download = active[id] {
            userCancelledIDs.insert(id)
            download.handle.cancel()
            return
        }
        try engine.cancel(id: id)
        // Phase 24: user cancel never spawns a mirror.
        mirrorURLs[id] = nil
        forbiddenRetriedIDs.remove(id)
        emit(.cancelled(id))
        schedule()
    }

    /// Pauses every active and queued download. Scheduled items
    /// keep their schedule for when they are resumed.
    public func pauseAll() throws {
        for (id, download) in active {
            userPausedIDs.insert(id)
            resumeAfterPauseIDs.remove(id)
            download.handle.pause()
        }
        for var record in try store.queuedDownloads() {
            record.state = .paused
            record.nextRetryAt = nil
            try store.updateDownload(record)
            emit(.paused(record.id))
        }
        schedule()
    }

    /// Requeues every paused download (retry budgets reset).
    /// Does not start the scheduler; call `start()` if needed.
    public func resumeAll() throws {
        // Phase 32: active-but-pausing downloads get the
        // same resume-after-pause treatment as resume(id:).
        for id in active.keys where userPausedIDs.contains(id) {
            resumeAfterPauseIDs.insert(id)
        }
        // Phase 34 (L4): indexed state query, not a
        // full-table scan.
        for var record in try store.downloads(
            inStates: [.paused]
        ) {
            record.state = .queued
            record.nextRetryAt = nil
            record.retryCount = 0
            record.errorDescription = nil
            try store.updateDownload(record)
            userPausedIDs.remove(record.id)
            forbiddenRetriedIDs.remove(record.id)
        }
        schedule()
    }

    /// Changes queue priority. Takes effect at the next scheduling
    /// decision; for an active download it is re-applied on
    /// finish (the engine's whole-record writes would otherwise
    /// overwrite it).
    public func setPriority(id: UUID, priority: Int) throws {
        guard var record = try store.download(id: id) else {
            throw DownloadError.downloadNotFound(id.uuidString)
        }
        // Phase 34 (H4): an ACTIVE download gets NO
        // store write here. The old code wrote the
        // whole record it had just read; the engine
        // writes whole records from its own copy
        // concurrently, so that write could land after
        // the engine's `.completed` write and clobber
        // it back to `downloading` (likewise
        // finalPath/sha256Hex). The pending priority is
        // re-applied in `finish`, after the engine's
        // last write. (Residual: a download running
        // outside this queue is not in `active`; its
        // priority write can still race that engine —
        // noted in NOTES-A.md.)
        if active[id] != nil {
            pendingPriorities[id] = priority
            return
        }
        record.priority = priority
        try store.updateDownload(record)
        schedule()
    }

    /// Crash recovery for queue use: downloads left
    /// `downloading`/`verifying` by a dead process are flipped to
    /// `paused` by the store, then immediately requeued here —
    /// they were interrupted, not user-paused. Downloads the user
    /// paused before the crash stay paused. Returns the recovered
    /// records (now `queued`).
    @discardableResult
    public func recoverAndRequeue() throws -> [DownloadRecord] {
        let recovered = try engine.recoverInterrupted()
        var requeued: [DownloadRecord] = []
        for var record in recovered {
            record.state = .queued
            record.nextRetryAt = nil
            try store.updateDownload(record)
            requeued.append(record)
        }
        if !requeued.isEmpty {
            schedule()
        }
        return requeued
    }

    // MARK: Scheduler

    /// Starts eligible downloads while slots are free and arms
    /// the wakeup timer for the next future eligibility. Safe to
    /// call on every state change; it recomputes from the store.
    private func schedule() {
        timerTask?.cancel()
        timerTask = nil
        // Phase 32: never start work while stop() is
        // pausing active downloads (actor reentrancy).
        guard running, !stopping else {
            notifyWaitersIfIdle()
            return
        }
        let queued: [DownloadRecord]
        do {
            queued = try store.queuedDownloads()
            storageFailureStreak = 0
        } catch {
            // BUG-06: surface once per streak and retry with
            // bounded backoff instead of silently stalling.
            storageFailureStreak += 1
            if storageFailureStreak == 1 {
                emit(.storageError(
                    "could not read the download queue: \(error)"
                ))
            }
            let delay = min(
                30.0,
                pow(2.0, Double(min(storageFailureStreak, 5)) - 1)
            )
            armTimer(at: Date().addingTimeInterval(delay))
            return
        }
        let now = Date()
        for record in queued {
            guard active.count < maxConcurrent else { break }
            guard active[record.id] == nil,
                  record.isQueueEligible(at: now)
            else { continue }
            startDownload(record)
        }
        if let next = queued
            .filter({ active[$0.id] == nil })
            .compactMap(\.queueEligibleAt)
            .filter({ $0 > now })
            .min() {
            armTimer(at: next)
        }
        notifyWaitersIfIdle()
    }

    private func armTimer(at date: Date) {
        // Cap each sleep at a day and re-arm via schedule(), so
        // far-future schedules cannot overflow the nanosecond
        // conversion. No polling: one wakeup per eligibility.
        let delay = min(max(date.timeIntervalSinceNow, 0.05), 86_400)
        timerTask = Task.detached { [weak self] in
            try? await Task.sleep(
                nanoseconds: UInt64(delay * 1_000_000_000)
            )
            guard !Task.isCancelled else { return }
            await self?.schedule()
        }
    }

    private func startDownload(_ record: DownloadRecord) {
        let id = record.id
        // Clear the retry marker before the engine reads the
        // record, so its whole-record writes keep it cleared.
        if record.nextRetryAt != nil {
            var cleared = record
            cleared.nextRetryAt = nil
            try? store.updateDownload(cleared)
        }
        userPausedIDs.remove(id)
        userCancelledIDs.remove(id)
        resumeAfterPauseIDs.remove(id)
        let handle = DownloadHandle()
        handle.clearRetryAfter()
        let engine = self.engine
        let eventHandler = self.eventHandler
        let task = Task.detached { [weak self] in
            do {
                let result = try await engine.resume(
                    id: id,
                    handle: handle,
                    progress: { update in
                        eventHandler?(.progress(id, update))
                    }
                )
                await self?.finish(id: id, outcome: .completed(result))
            } catch let error as DownloadError {
                await self?.finish(id: id, outcome: .downloadError(error))
            } catch {
                await self?.finish(
                    id: id,
                    outcome: .downloadError(.network("\(error)"))
                )
            }
        }
        active[id] = ActiveDownload(handle: handle, task: task)
        emit(.started(id))
    }

    private enum Outcome {
        case completed(DownloadResult)
        case downloadError(DownloadError)
    }

    private func finish(id: UUID, outcome: Outcome) {
        // Phase 24: capture the delegate-noted
        // Retry-After before dropping the active entry.
        let retryAfter = active[id]?.handle.takeRetryAfter()
        active[id] = nil
        let wasUserPaused = userPausedIDs.remove(id) != nil
        let wasUserCancelled = userCancelledIDs.remove(id) != nil
        // Phase 32: resume requested while pausing.
        let resumeAfterPause =
            resumeAfterPauseIDs.remove(id) != nil
            && !wasUserCancelled

        // Pause/cancel can land before the detached engine task
        // first runs: `engine.resume` then throws `.paused` /
        // `.cancelled` without writing the record, leaving it
        // `queued` — and `schedule()` below would immediately
        // restart it with a fresh handle, silently undoing the
        // user's pause/cancel. Settle the record here, where the
        // user's intent is known, before scheduling anything.
        var record = try? store.download(id: id)
        if wasUserPaused, var current = record,
           current.state == .queued {
            current.state = .paused
            current.nextRetryAt = nil
            try? store.updateDownload(current)
            record = current
        }
        if wasUserCancelled, let current = record,
           current.state == .queued {
            try? engine.cancel(id: id)
            record = try? store.download(id: id)
        }

        // Re-apply any priority change made while active, merged
        // into whatever record write happens below.
        if let priority = pendingPriorities.removeValue(forKey: id),
           var current = record {
            current.priority = priority
            record = current
            // Persisted below or immediately for terminal outcomes.
            try? store.updateDownload(current)
        }

        switch outcome {
        case .completed(let result):
            // Phase 24: mirror/forbidden state dies with
            // the download it belonged to.
            mirrorURLs[id] = nil
            forbiddenRetriedIDs.remove(id)
            emit(.completed(id, result))
        case .downloadError(let error):
            if wasUserCancelled || error == .cancelled {
                // User cancel: never retry, never mirror.
                mirrorURLs[id] = nil
                forbiddenRetriedIDs.remove(id)
                emit(.cancelled(id))
            } else if case .pauseUnsupported = error {
                if resumeAfterPause, var current = record {
                    // Phase 32: user already asked to
                    // resume; restart fresh under the
                    // same record instead of reporting a
                    // failure they superseded.
                    current.state = .queued
                    current.nextRetryAt = nil
                    current.retryCount = 0
                    current.errorDescription = nil
                    try? store.updateDownload(current)
                } else {
                    // BUG-03: sequential fallback could
                    // not resume from progress; the
                    // engine left the record paused.
                    // Report a pause (errorDescription on
                    // the record explains the restart),
                    // never auto-retry, keep any mirror
                    // pending for manual resume.
                    emit(.paused(id))
                }
            } else if (wasUserPaused || error == .paused)
                && record?.state != .failed
                && (error == .paused
                    || HTTPFailureClassifier
                        .leavesResumable(error)) {
                // Phase 34 (M2): the paused branch is
                // only for an actual pause / resumable
                // outcome. A hard failure that raced a
                // user pause (record `.failed`, or a
                // non-resumable error) must fall through
                // to handleFailure — failed event, mirror
                // policy — not be swallowed as `.paused`.
                // A transient/resumable error under a
                // user pause still lands here: user
                // intent wins, no auto-retry, mirror
                // stays pending for a manual resume.
                if resumeAfterPause, var current = record,
                   current.state == .paused
                       || current.state == .queued {
                    // Phase 32: honor pause-then-resume:
                    // requeue immediately (fresh retry
                    // budget, like a manual resume);
                    // schedule() below restarts it.
                    current.state = .queued
                    current.nextRetryAt = nil
                    current.retryCount = 0
                    current.errorDescription = nil
                    try? store.updateDownload(current)
                    forbiddenRetriedIDs.remove(id)
                } else {
                    // User pause: never auto-retried.
                    // Mirror and forbidden budget stay
                    // pending for whenever the user
                    // resumes.
                    emit(.paused(id))
                }
            } else {
                handleFailure(
                    id: id,
                    record: record,
                    error: error,
                    retryAfter: retryAfter
                )
            }
        }
        schedule()
    }

    /// Phase 24: classify a non-user failure and act:
    /// 403 once-retry, transient budget retry, or hard
    /// failure with optional mirror spawn. The record
    /// may be `paused` (engine kept it resumable),
    /// `failed` (hard failure), or — when probing threw
    /// before the engine wrote state (e.g. Phase 23
    /// resolution failure from a queued record) —
    /// still `queued`/`downloading`; retryable outcomes
    /// settle it to `queued` with a future
    /// `nextRetryAt` here, which also prevents
    /// `schedule()` from immediately restarting it in a
    /// tight loop.
    private func handleFailure(
        id: UUID,
        record: DownloadRecord?,
        error: DownloadError,
        retryAfter: TimeInterval?
    ) {
        let decision = HTTPFailureClassifier.queueDecision(
            error: error,
            retryAfter: retryAfter,
            forbiddenAlreadyRetried:
                forbiddenRetriedIDs.contains(id),
            baseDelay: retryBaseDelay
        )
        let retryableState = record.map {
            $0.state == .paused || $0.state == .queued
                || $0.state == .downloading
                || $0.state == .verifying
        } ?? false

        switch decision {
        case .retryOnce(let delay) where retryableState:
            guard let current = record else { break }
            forbiddenRetriedIDs.insert(id)
            requeue(
                record: current,
                error: error,
                delay: min(delay, maxRetryDelay),
                attempt: 1,
                consumeTransientBudget: false
            )
            return
        case .transient(let minimumDelay)
            where retryableState:
            guard let current = record else { break }
            if current.retryCount < maxRetries {
                scheduleRetry(
                    record: current,
                    error: error,
                    minimumDelay: minimumDelay
                )
            } else {
                // Settle a record the engine never wrote
                // state for (probe threw) to `paused`, or
                // schedule() would restart it at once.
                settle(record: current, to: .paused,
                       error: error)
                emit(.failed(
                    id,
                    "\(error.description) "
                        + "(retry budget exhausted; "
                        + "left paused)"
                ))
                spawnMirrorIfPolicyAllows(
                    id: id,
                    record: current,
                    decision: decision,
                    transientBudgetExhausted: true,
                    error: error
                )
            }
            return
        case .retryOnce, .transient, .hardFailure:
            break
        }

        // Hard failure (including a second 403, and a
        // retryable error whose record is already in a
        // terminal state the engine chose — the mirror
        // policy sees the effective hard outcome, not
        // the retry that can no longer happen).
        if let current = record {
            settle(record: current, to: .failed,
                   error: error)
        }
        emit(.failed(id, error.description))
        if let current = record {
            spawnMirrorIfPolicyAllows(
                id: id,
                record: current,
                decision: .hardFailure,
                transientBudgetExhausted: false,
                error: error
            )
        } else {
            mirrorURLs[id] = nil
        }
    }

    /// Phase 24: if the engine threw before writing a
    /// terminal/paused state (record still queued /
    /// downloading / verifying), write the settled state
    /// the queue is about to report. Records already
    /// `paused`/`failed`/`cancelled`/`completed` are the
    /// engine's word and are left untouched — in
    /// particular a hard failure that left the record
    /// `paused` (second 403) stays manually resumable.
    private func settle(
        record: DownloadRecord,
        to state: StoredDownloadState,
        error: DownloadError
    ) {
        guard record.state == .queued
                || record.state == .downloading
                || record.state == .verifying
        else { return }
        var updated = record
        updated.state = state
        updated.nextRetryAt = nil
        updated.errorDescription = error.description
        try? store.updateDownload(updated)
    }

    /// Phase 24: spawn the mirror as a NEW record when
    /// `MirrorPolicy` allows (see its doc for why a new
    /// record, never a URL rewrite). Emits the mirror's
    /// `.queued` event after the primary's `.failed`;
    /// the app links rows via `mirrorRecordID(for:)`.
    /// A spawn failure is reported as a second `.failed`
    /// for the primary with the reason, never swallowed
    /// silently and never retried in a loop (the mirror
    /// entry is removed first).
    private func spawnMirrorIfPolicyAllows(
        id: UUID,
        record: DownloadRecord,
        decision: HTTPFailureClassifier.QueueDecision,
        transientBudgetExhausted: Bool,
        error: DownloadError
    ) {
        // Phase 34 (H5): peek, do not consume. When the
        // policy says no (primary has real resumable
        // progress, insufficient space), the mirror
        // stays pending: a later manual resume that
        // then hard-fails can still spawn it. It is
        // consumed only on an actual spawn attempt, a
        // duplicate, or when one already spawned.
        guard let mirror = mirrorURLs[id] else { return }
        if mirrorSpawnedIDs[id] != nil {
            mirrorURLs[id] = nil
            return
        }
        // Phase 34 (H5): actual resumable progress,
        // not `state == .paused` — every
        // leavesResumable failure persists `.paused`,
        // so the state-only check made exhausted
        // transient budgets and second 403s never
        // mirror. Insufficient space blocks explicitly
        // (same full destination).
        let segments = (try? store.segments(downloadID: id)) ?? []
        let recordedBytes = segments.reduce(Int64(0)) {
            $0 + $1.completedBytes
        }
        let primaryResumable = MirrorPolicy
            .hasResumableProgress(
                isPaused: record.state == .paused,
                recordedBytes: recordedBytes,
                hasPlan: !segments.isEmpty
                    && (record.totalBytes ?? 0) > 0,
                hasPartial: record.partialPath != nil
            )
        let insufficientSpace: Bool
        if case .insufficientSpace = error {
            insufficientSpace = true
        } else {
            insufficientSpace = false
        }
        guard case .tryMirror(let mirrorURL) =
            MirrorPolicy.decision(
                queueDecision: decision,
                transientBudgetExhausted:
                    transientBudgetExhausted,
                userInitiated: false,
                mirror: mirror,
                alreadyTriedMirror: false,
                primaryResumable: primaryResumable,
                blockedByInsufficientSpace: insufficientSpace
            )
        else { return }
        mirrorURLs[id] = nil
        // Phase 32 duplicate guard, Phase 34 (L1):
        // filename alone no longer blocks — see
        // MirrorPolicy.isMirrorDuplicate.
        // Phase 34 (L4): only states the duplicate
        // guard can match (active + completed).
        let existing = (try? store.downloads(
            inStates: [
                .queued, .paused, .downloading,
                .verifying, .completed,
            ]
        )) ?? []
        let duplicate = existing.contains { other in
            other.id != id
                && other.destinationDirectory
                    == record.destinationDirectory
                && MirrorPolicy.isMirrorDuplicate(
                    existingURL: other.url,
                    existingFilename: other.filename,
                    existingIsActive: other.state == .queued
                        || other.state == .paused
                        || other.state == .downloading
                        || other.state == .verifying,
                    existingIsCompleted:
                        other.state == .completed,
                    existingChecksum: other.sha256Hex
                        ?? other.expectedSHA256,
                    mirrorURL: mirrorURL,
                    primaryFilename: record.filename,
                    expectedSHA256: record.expectedSHA256
                )
        }
        guard !duplicate else { return }
        do {
            let mirrorID = try enqueue(
                url: mirrorURL,
                toDirectory: URL(
                    fileURLWithPath:
                        record.destinationDirectory,
                    isDirectory: true
                ),
                segments: record.segmentsUsed > 0
                    ? record.segmentsUsed : nil,
                expectedSHA256: record.expectedSHA256,
                priority: record.priority
            )
            mirrorSpawnedIDs[id] = mirrorID
        } catch {
            emit(.failed(
                id,
                "mirror could not be started: "
                    + "\(error)"
            ))
        }
    }

    /// Transient failure: requeue with exponential backoff
    /// while the retry budget lasts. Phase 24:
    /// `minimumDelay` is the capped `Retry-After` floor;
    /// the actual delay is the max of the exponential
    /// schedule and that floor, capped at `maxRetryDelay`
    /// (so a server asking for an hour is honored up to
    /// the queue cap, never beyond it).
    private func scheduleRetry(
        record: DownloadRecord,
        error: DownloadError,
        minimumDelay: TimeInterval = 0
    ) {
        let exponent = Double(record.retryCount)
        let delay = min(
            maxRetryDelay,
            max(
                retryBaseDelay * pow(2.0, exponent),
                minimumDelay
            )
        )
        requeue(
            record: record,
            error: error,
            delay: delay,
            attempt: record.retryCount + 1,
            consumeTransientBudget: true
        )
    }

    /// Shared requeue write for transient and 403-once
    /// retries. The 403 retry does not consume the
    /// transient budget (`retryCount` unchanged), so a
    /// download that 403s once and then hits transient
    /// failures still gets its full transient budget.
    private func requeue(
        record: DownloadRecord,
        error: DownloadError,
        delay: TimeInterval,
        attempt: Int,
        consumeTransientBudget: Bool
    ) {
        var updated = record
        if consumeTransientBudget {
            updated.retryCount += 1
        }
        let retryAt = Date().addingTimeInterval(
            max(delay, 0.01)
        )
        updated.state = .queued
        updated.nextRetryAt = retryAt
        updated.errorDescription = error.description
        do {
            try store.updateDownload(updated)
        } catch {
            emit(.failed(record.id, "\(error)"))
            return
        }
        emit(.retryScheduled(
            record.id, attempt: attempt, at: retryAt
        ))
    }

    private func notifyWaitersIfIdle() {
        guard isIdle, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func emit(_ event: QueueEvent) {
        eventHandler?(event)
    }
}
