import Foundation

// Phase 32 (integrator, L12): this file was absent from
// the phase24/32 snapshot composite; copied from the
// phase15 snapshot (its API matches every phase32 call
// site: init(bytesPerSecond:), setLimit, charge,
// waitBlocking, currentLimitBytesPerSecond) with ONE
// change — bounded debt (maxDebtSeconds below).
// INSTALL WARNING: diff against the Mac repo's current
// RateLimiter.swift first; if phases 16-31 changed it,
// port only the debt cap, do not overwrite.

/// Shared global rate limiter for regular downloads (Phase 15).
///
/// One instance is shared by every concurrent regular download
/// (all segments of all downloads through one engine), so the
/// limit caps the *aggregate* rate, not a per-download rate.
/// Media/torrent jobs keep their existing per-job caps; this
/// limiter is only injected into the regular-download engines.
///
/// Model: token bucket charged *after* bytes are written. The
/// delegate writes a chunk exactly as before (progress and
/// recorded/flushed state therefore never claim unwritten bytes),
/// then charges the bucket for the written byte count and waits
/// out any deficit before returning from `didReceive data`.
/// Returning late is the throttle: URLSession delivers no
/// further data to that task while its serial delegate queue is
/// occupied, which back-pressures the connection. No lock is
/// held while waiting — in particular not the work-stealing
/// coordinator lock — so sibling segments keep writing, a
/// straggler can still be stolen from, and pause/cancel (which
/// cancel the URLSession task) only have to wait for the current
/// wait slice (50 ms) before `didCompleteWithError` runs.
///
/// Bucket details:
/// - Capacity is a quarter second of the limit, so an idle
///   limiter grants at most a 250 ms burst, never a full second.
/// - The bucket starts empty: the first chunk is written
///   immediately and paid for by the wait that follows it, so
///   the sustained rate is the limit from the start.
/// - Tokens may go negative (debt). Concurrent segments that all
///   write a chunk before any of them waits create a bounded
///   burst of one chunk per segment; the shared debt is then
///   repaid by all of them waiting, keeping the aggregate rate
///   at the limit over any window longer than a chunk.
/// - A chunk that finishes a transfer is charged but not waited
///   out (`charge(forBytes:)`): completion is never delayed by
///   throttling, and the debt carries over to the next download
///   sharing this limiter instead of being forgiven.
///
/// `nil` limit means off: charging is a no-op and waiting returns
/// immediately, so an engine with no limiter (or a limiter set to
/// `nil`) behaves exactly as before Phase 15. `setLimit` applies
/// live: waiters wake within one slice and abandon a wait whose
/// terms changed, and subsequent chunks are charged at the new
/// rate.
///
/// `@unchecked Sendable` justification: all mutable state is
/// guarded by `lock`; waiting happens outside the lock.
public final class RateLimiter: @unchecked Sendable {
    /// Longest single sleep slice while waiting. Pause/cancel
    /// responsiveness and live limit changes are bounded by this.
    static let waitSliceSeconds: TimeInterval = 0.05

    /// Phase 32 (L12): debt bound, in seconds of limit.
    /// One huge charged chunk (final chunk far larger
    /// than the limit, or many segments charging at
    /// once) must not park every later download sharing
    /// this limiter for hours: tokens never go below
    /// `-maxDebtSeconds * limit`. 600 s is far beyond
    /// any legitimate burst (capacity is 0.25 s; a chunk
    /// per segment is seconds), so aggregate-rate
    /// fidelity is unaffected in practice; beyond it,
    /// the excess is forgiven rather than owed.
    static let maxDebtSeconds: Double = 600

    private let lock = NSLock()
    private let now: @Sendable () -> TimeInterval
    private var limitBytesPerSecond: Int?
    private var tokens: Double = 0
    private var lastRefill: TimeInterval
    /// Bumped whenever the limit actually changes, so waiters
    /// sleeping under the old terms wake and re-evaluate.
    private var generation: UInt64 = 0

    /// Creates a limiter. `bytesPerSecond` nil (or <= 0) is off.
    public init(bytesPerSecond: Int?) {
        self.now = { ProcessInfo.processInfo.systemUptime }
        self.limitBytesPerSecond = Self.sanitized(bytesPerSecond)
        self.lastRefill = ProcessInfo.processInfo.systemUptime
    }

    /// Test-only clock injection: `now` must be monotonic seconds.
    init(
        bytesPerSecond: Int?,
        now: @escaping @Sendable () -> TimeInterval
    ) {
        self.now = now
        self.limitBytesPerSecond = Self.sanitized(bytesPerSecond)
        self.lastRefill = now()
    }

    private static func sanitized(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    /// The current limit in bytes/second; nil means off.
    public var currentLimitBytesPerSecond: Int? {
        lock.lock()
        defer { lock.unlock() }
        return limitBytesPerSecond
    }

    /// Changes the limit live. Running downloads pick the new
    /// rate up from their next chunk; a wait already in progress
    /// under the old terms is abandoned within one wait slice
    /// (its debt is forgiven rather than re-priced — at most one
    /// chunk per segment, and only on a user-initiated change).
    /// Turning the limit off clears all debt.
    public func setLimit(bytesPerSecond: Int?) {
        lock.lock()
        defer { lock.unlock() }
        let newLimit = Self.sanitized(bytesPerSecond)
        guard newLimit != limitBytesPerSecond else { return }
        // Settle the bucket under the old terms first, then clamp
        // to the new capacity so raising the limit cannot grant
        // a burst larger than the new quarter-second capacity,
        // and lowering it cannot leave stale tokens behind.
        refillLocked()
        limitBytesPerSecond = newLimit
        if let newLimit {
            tokens = min(tokens, Self.capacity(forLimit: newLimit))
            // Phase 32: lowering the limit must not
            // re-price existing debt into hours.
            tokens = max(
                tokens,
                -Self.maxDebtSeconds * Double(newLimit)
            )
        } else {
            tokens = 0
        }
        generation &+= 1
    }

    /// Quarter-second burst capacity for a limit.
    static func capacity(forLimit limit: Int) -> Double {
        Double(limit) * 0.25
    }

    /// Adds tokens for elapsed time. Call with `lock` held.
    private func refillLocked() {
        let current = now()
        let elapsed = max(0, current - lastRefill)
        lastRefill = current
        guard let limit = limitBytesPerSecond, elapsed > 0 else {
            return
        }
        tokens = min(
            Self.capacity(forLimit: limit),
            tokens + elapsed * Double(limit)
        )
    }

    /// Charges `bytes` against the bucket and returns how long
    /// the caller should wait before accepting more data
    /// (0 when off, when `bytes <= 0`, or when tokens cover it).
    /// The charge stands whether or not the caller waits: debt
    /// is shared, so a caller that cannot wait (final chunk,
    /// pause/cancel) still slows the next chunk on any download
    /// sharing this limiter.
    @discardableResult
    public func reserve(forBytes bytes: Int) -> TimeInterval {
        reserveWithGeneration(forBytes: bytes).delay
    }

    /// Charges `bytes` without waiting. For a chunk that
    /// completes a transfer: completion must not be delayed by
    /// throttling, but the bytes still count against the shared
    /// rate for whatever downloads next.
    public func charge(forBytes bytes: Int) {
        _ = reserve(forBytes: bytes)
    }

    private func reserveWithGeneration(
        forBytes bytes: Int
    ) -> (delay: TimeInterval, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard let limit = limitBytesPerSecond, bytes > 0 else {
            return (0, generation)
        }
        refillLocked()
        tokens -= Double(bytes)
        // Phase 32 (L12): bound the debt (see
        // maxDebtSeconds).
        tokens = max(
            tokens,
            -Self.maxDebtSeconds * Double(limit)
        )
        guard tokens < 0 else { return (0, generation) }
        return (-tokens / Double(limit), generation)
    }

    /// Blocking wait used on URLSession delegate queues: charges
    /// `bytes`, then sleeps out the deficit in slices of at most
    /// `waitSliceSeconds`, returning early when `shouldContinue`
    /// becomes false (pause/cancel/abort — the task is already
    /// cancelled by then, and `didCompleteWithError` is queued
    /// behind this call, so returning promptly is what keeps
    /// pause/cancel responsive) or when the limit changes.
    ///
    /// Must never be called with any engine/coordinator lock
    /// held, and never on the main thread or a cooperative-pool
    /// thread: it blocks the calling thread by design. Delegate
    /// queues are serial `OperationQueue`s owned by the transfer,
    /// which is exactly the back-pressure point wanted.
    public func waitBlocking(
        forBytes bytes: Int,
        shouldContinue: @Sendable () -> Bool
    ) {
        let reservation = reserveWithGeneration(forBytes: bytes)
        var remaining = reservation.delay
        while remaining > 0 {
            guard shouldContinue() else { return }
            lock.lock()
            let limitChanged = generation != reservation.generation
            lock.unlock()
            if limitChanged { return }
            let slice = min(remaining, Self.waitSliceSeconds)
            Thread.sleep(forTimeInterval: slice)
            remaining -= slice
        }
    }

    private func generationChanged(since snapshot: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation != snapshot
    }

    /// Async variant for callers not on a delegate queue: charges
    /// `bytes`, then sleeps out the deficit in capped slices,
    /// returning early on task cancellation or a limit change.
    /// (The engines use `waitBlocking` on their delegate queues;
    /// this exists for async call sites and tests.)
    public func wait(forBytes bytes: Int) async {
        let reservation = reserveWithGeneration(forBytes: bytes)
        var remaining = reservation.delay
        while remaining > 0 {
            if Task.isCancelled { return }
            // Via a synchronous helper: NSLock.lock() is
            // unavailable from asynchronous contexts.
            if generationChanged(since: reservation.generation) {
                return
            }
            let slice = min(remaining, Self.waitSliceSeconds)
            try? await Task.sleep(
                nanoseconds: UInt64(slice * 1_000_000_000)
            )
            remaining -= slice
        }
    }
}
