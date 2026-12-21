import Foundation
import Testing

@testable import FluxoraEngine

// Phase 15: global regular-download rate limiter.
//
// Pure bucket tests with an injected fake clock (no sleeping, no
// network): charge-after-write debt, refill, quarter-second burst
// capacity, live limit changes, unlimited passthrough, and the
// shared-across-callers property that makes the cap global.
// Two real-time tests cover only the early-exit paths of the
// blocking wait (shouldContinue false / limit turned off), which
// must return promptly regardless of debt; they assert an upper
// bound, not a duration, so they cannot flake on a slow machine.

/// Mutable monotonic clock for bucket tests.
/// `@unchecked Sendable` justification: guarded by `lock`.
final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TimeInterval = 1_000

    var now: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        value += seconds
        lock.unlock()
    }
}

@Suite("Rate limiter (pure bucket)")
struct RateLimiterTests {
    @Test func unlimitedIsPassthrough() {
        let clock = FakeClock()
        let limiter = RateLimiter(bytesPerSecond: nil, now: { clock.now })
        #expect(limiter.currentLimitBytesPerSecond == nil)
        #expect(limiter.reserve(forBytes: 10_000_000) == 0)
        clock.advance(by: 60)
        #expect(limiter.reserve(forBytes: 10_000_000) == 0)
        // Non-positive limits are off, never a divide-by-zero.
        let zero = RateLimiter(bytesPerSecond: 0, now: { clock.now })
        #expect(zero.currentLimitBytesPerSecond == nil)
        #expect(zero.reserve(forBytes: 1_000) == 0)
        let negative = RateLimiter(bytesPerSecond: -5, now: { clock.now })
        #expect(negative.currentLimitBytesPerSecond == nil)
        #expect(negative.reserve(forBytes: 1_000) == 0)
    }

    @Test func nonPositiveBytesNeverCharge() {
        let clock = FakeClock()
        let limiter = RateLimiter(bytesPerSecond: 1_000, now: { clock.now })
        #expect(limiter.reserve(forBytes: 0) == 0)
        #expect(limiter.reserve(forBytes: -100) == 0)
        // Bucket untouched: a full second of bytes still costs
        // exactly one second of wait from empty.
        #expect(limiter.reserve(forBytes: 1_000) == 1.0)
    }

    @Test func bucketStartsEmptyAndDebtPricesTheWait() {
        let clock = FakeClock()
        let limiter = RateLimiter(bytesPerSecond: 1_000, now: { clock.now })
        // First chunk: written immediately, paid for after.
        #expect(limiter.reserve(forBytes: 500) == 0.5)
        // No time passed: debt accumulates across chunks/callers.
        #expect(limiter.reserve(forBytes: 500) == 1.0)
        // Half the debt repaid by elapsed time.
        clock.advance(by: 0.5)
        #expect(limiter.reserve(forBytes: 0) == 0) // no-op charge
        // Tokens are now -500; charging 250 deepens to -750.
        #expect(limiter.reserve(forBytes: 250) == 0.75)
        // Wait out the whole debt: back to exactly zero tokens.
        clock.advance(by: 0.75)
        #expect(limiter.reserve(forBytes: 250) == 0.25)
    }

    @Test func idleBurstIsCappedAtQuarterSecond() {
        let clock = FakeClock()
        let limiter = RateLimiter(bytesPerSecond: 1_000, now: { clock.now })
        // Long idle: capacity is 250 tokens, not unbounded.
        clock.advance(by: 3_600)
        #expect(limiter.reserve(forBytes: 250) == 0)
        #expect(limiter.reserve(forBytes: 250) == 0.25)
        // Capacity scales with the limit.
        #expect(RateLimiter.capacity(forLimit: 524_288) == 131_072)
    }

    @Test func sustainedRateMatchesLimit() {
        let clock = FakeClock()
        let limiter = RateLimiter(
            bytesPerSecond: 524_288, now: { clock.now }
        )
        // Simulate 8 chunks of 64 KiB, each waited out in full:
        // total wait is exactly bytes / limit = 1 second.
        var totalWait: TimeInterval = 0
        for _ in 0..<8 {
            let wait = limiter.reserve(forBytes: 65_536)
            totalWait += wait
            clock.advance(by: wait)
        }
        #expect(abs(totalWait - 1.0) < 0.000_001)
    }

    @Test func limitChangeAppliesLiveAndClampsTokens() {
        let clock = FakeClock()
        let limiter = RateLimiter(bytesPerSecond: 1_000, now: { clock.now })
        clock.advance(by: 10) // bucket full at capacity 250
        limiter.setLimit(bytesPerSecond: 4_000)
        #expect(limiter.currentLimitBytesPerSecond == 4_000)
        // Tokens clamped to min(old 250, new capacity 1000) = 250:
        // charging 1_250 leaves -1_000 debt = 0.25 s at new rate.
        #expect(limiter.reserve(forBytes: 1_250) == 0.25)
        // Lowering the limit re-prices new charges immediately.
        limiter.setLimit(bytesPerSecond: 500)
        // Debt -1_000 carried over; +500 charged = -1_500 at
        // 500 B/s = 3 s. (In-flight waits under old terms are
        // abandoned; only new charges see this.)
        #expect(limiter.reserve(forBytes: 500) == 3.0)
        // Turning off clears debt entirely.
        limiter.setLimit(bytesPerSecond: nil)
        #expect(limiter.currentLimitBytesPerSecond == nil)
        #expect(limiter.reserve(forBytes: 1_000_000) == 0)
        // Turning back on starts from an empty bucket: idle time
        // while off grants no burst beyond capacity, and the
        // first charge is priced from zero.
        clock.advance(by: 3_600)
        limiter.setLimit(bytesPerSecond: 1_000)
        #expect(limiter.reserve(forBytes: 1_000) == 1.0)
        // Setting the same limit is a no-op (debt preserved).
        limiter.setLimit(bytesPerSecond: 1_000)
        #expect(limiter.reserve(forBytes: 500) == 1.5)
    }

    @Test func chargeWithoutWaitStillCountsAgainstNextCaller() {
        let clock = FakeClock()
        let limiter = RateLimiter(bytesPerSecond: 1_000, now: { clock.now })
        // Final chunk of one download: charged, not waited out.
        limiter.charge(forBytes: 500)
        // The next download sharing the limiter inherits the debt.
        #expect(limiter.reserve(forBytes: 500) == 1.0)
    }

    @Test func concurrentReservationsShareOneBucket() async {
        let clock = FakeClock()
        let limiter = RateLimiter(bytesPerSecond: 1_000, now: { clock.now })
        // 10 concurrent callers x 100 bytes from an empty bucket:
        // delays are 0.1, 0.2, ..., 1.0 in some order, so the
        // sum is 5.5 s regardless of scheduling. A per-caller
        // bucket would give 0.1 s each (sum 1.0).
        let total = await withTaskGroup(of: TimeInterval.self) { group in
            for _ in 0..<10 {
                group.addTask { limiter.reserve(forBytes: 100) }
            }
            var sum: TimeInterval = 0
            for await delay in group {
                sum += delay
            }
            return sum
        }
        #expect(abs(total - 5.5) < 0.000_001)
    }

    @Test func blockingWaitReturnsPromptlyWhenStopped() {
        // Real clock: an hour of debt, but shouldContinue is
        // already false (pause/cancel), so no sleeping happens.
        let limiter = RateLimiter(bytesPerSecond: 1_000)
        let start = Date()
        limiter.waitBlocking(forBytes: 3_600_000) { false }
        #expect(Date().timeIntervalSince(start) < 25.0) // Generous bound: CI runners are heavily loaded when tests run in parallel.
    }

    @Test func blockingWaitAbandonsWaitWhenLimitTurnedOff() async {
        let limiter = RateLimiter(bytesPerSecond: 1_000)
        // Turn the limit off shortly after the wait starts; the
        // waiter must wake within a slice or two, not sleep out
        // its hour of debt.
        let turnOff = Task {
            try? await Task.sleep(nanoseconds: 100_000_000)
            limiter.setLimit(bytesPerSecond: nil)
        }
        let start = Date()
        limiter.waitBlocking(forBytes: 3_600_000) { true }
        let elapsed = Date().timeIntervalSince(start)
        _ = await turnOff.value
        #expect(elapsed < 25.0) // Generous bound: CI runners are heavily loaded when tests run in parallel.
    }

    @Test func asyncWaitUnlimitedAndCancelledReturnImmediately() async {
        let off = RateLimiter(bytesPerSecond: nil)
        await off.wait(forBytes: 10_000_000) // must not sleep
        let limiter = RateLimiter(bytesPerSecond: 1_000)
        let task = Task {
            await limiter.wait(forBytes: 3_600_000)
        }
        task.cancel()
        let start = Date()
        _ = await task.value
        #expect(Date().timeIntervalSince(start) < 25.0) // Generous bound: CI runners are heavily loaded when tests run in parallel.
    }
}
