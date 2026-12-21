import FluxoraEngine
import FluxoraStore
import Foundation
import Testing

@testable import FluxoraEngine

// Phase 32 — audit Tests gap (queue pause-before-start
// regression missing), Low (stale Retry-After,
// rate-limiter debt).
//
// Base API verified by grep:
//   DownloadQueue.enqueue  DownloadQueue.swift:160 (p24)
//   DownloadQueue.start    DownloadQueue.swift:238 (p24)
//   DownloadQueue.pause    DownloadQueue.swift:306 (p24)
//   DownloadQueue.resume   DownloadQueue.swift:340 (p24)
//   DownloadQueue.pauseAll DownloadQueue.swift:389 (p24)
//   DownloadHandle.suggestedRetryDelay
//                          DownloadTypes.swift:318 (p24)
//   DownloadHandle.noteRetryAfter / takeRetryAfter
//                     DownloadTypes.swift:329,345 (p24)
//   RateLimiter(bytesPerSecond:now:), reserve, charge,
//   setLimit, waitBlocking
//        fluxora-phase15 Sources/FluxoraEngine/
//        RateLimiter.swift (file absent from the p24
//        snapshot composite; existing RateLimiterTests
//        in that target use the same @testable surface)
//   ResumableDownloadEngine(store:) / DownloadStore(url:)
//        ResumableDownloadEngine.swift:797 (p24),
//        DownloadStore.swift:54 (p22)
// No network: queue tests pause before start (that is
// the point) and use a loopback URL that must never be
// fetched; enqueue's DNS prewarm is resolve-only and a
// numeric host needs no resolution.
// Phase 32 integrator: both originally-red tests are
// now expected GREEN — B implemented nil-clears
// (DownloadTypes.noteRetryAfter(nil) clears the
// capture, verified in tree) and the integrator
// included RateLimiter.swift (phase15 copy, diff
// against Mac before install) with a 600 s debt cap.

private final class Phase32EventCollector:
    @unchecked Sendable
{
    private let lock = NSLock()
    private var startedStorage: [UUID] = []

    func record(_ event: QueueEvent) {
        guard case .started(let id) = event else { return }
        lock.lock()
        startedStorage.append(id)
        lock.unlock()
    }

    var started: [UUID] {
        lock.lock()
        defer { lock.unlock() }
        return startedStorage
    }
}

private final class Phase32FakeClock: @unchecked Sendable {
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

private struct Phase32QueueEnvironment {
    let directory: URL
    let store: DownloadStore
    let queue: DownloadQueue
    let collector: Phase32EventCollector

    func cleanup() {
        store.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

private func phase32MakeQueue() throws
    -> Phase32QueueEnvironment
{
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "fluxora-phase32-engine-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true
    )
    let store = try DownloadStore(
        url: directory.appendingPathComponent(
            "fluxora.sqlite3"
        )
    )
    let engine = ResumableDownloadEngine(store: store)
    let collector = Phase32EventCollector()
    let queue = DownloadQueue(
        engine: engine,
        maxConcurrent: 2,
        maxRetries: 0,
        retryBaseDelay: 0.1,
        maxRetryDelay: 1,
        eventHandler: { event in
            collector.record(event)
        }
    )
    return Phase32QueueEnvironment(
        directory: directory,
        store: store,
        queue: queue,
        collector: collector
    )
}

private func phase32LoopbackURL() throws -> URL {
    try #require(
        URL(string: "https://127.0.0.1:9/file.bin")
    )
}

@Suite("Phase 32 queue pause-before-start")
struct Phase32QueuePauseBeforeStartTests {
    @Test func pauseBeforeStartNeverStarts() async throws {
        // Regression: a record paused while still queued
        // (scheduler not yet running) must not be started
        // when the scheduler later starts — the settled
        // Phase 6 invariant the audit found untested.
        let env = try phase32MakeQueue()
        defer { env.cleanup() }
        let id = try await env.queue.enqueue(
            url: phase32LoopbackURL(),
            toDirectory: env.directory
        )
        try await env.queue.pause(id: id)
        await env.queue.start()
        await env.queue.waitUntilIdle()
        let record = try env.store.download(id: id)
        let state: StoredDownloadState? = record?.state
        #expect(state == .paused)
        let active = await env.queue.activeIDs()
        #expect(active.isEmpty)
        #expect(env.collector.started.isEmpty)
        await env.queue.stop()
    }

    @Test func pauseAllBeforeStartNeverStarts() async throws {
        let env = try phase32MakeQueue()
        defer { env.cleanup() }
        let first = try await env.queue.enqueue(
            url: phase32LoopbackURL(),
            toDirectory: env.directory
        )
        let second = try await env.queue.enqueue(
            url: phase32LoopbackURL(),
            toDirectory: env.directory
        )
        try await env.queue.pauseAll()
        await env.queue.start()
        await env.queue.waitUntilIdle()
        for id in [first, second] {
            let record = try env.store.download(id: id)
            let state: StoredDownloadState? = record?.state
            #expect(state == .paused, "\(id)")
        }
        #expect(env.collector.started.isEmpty)
        await env.queue.stop()
    }

    @Test func resumeKeepsFutureSchedule() async throws {
        // Pause-before-start, then resume: an explicit
        // future schedule still gates the start, so no
        // transfer begins (and no network is touched).
        let env = try phase32MakeQueue()
        defer { env.cleanup() }
        let id = try await env.queue.enqueue(
            url: phase32LoopbackURL(),
            toDirectory: env.directory,
            scheduledStartAt: Date()
                .addingTimeInterval(3_600)
        )
        try await env.queue.pause(id: id)
        try await env.queue.resume(id: id)
        await env.queue.start()
        let active = await env.queue.activeIDs()
        #expect(active.isEmpty)
        #expect(env.collector.started.isEmpty)
        let record = try env.store.download(id: id)
        let state: StoredDownloadState? = record?.state
        #expect(state == .queued)
        // Leave nothing eligible behind.
        try await env.queue.pause(id: id)
        await env.queue.stop()
    }
}

@Suite("Phase 32 stale Retry-After")
struct Phase32RetryAfterStaleTests {
    @Test func takeRetryAfterClearsValue() {
        let handle = DownloadHandle()
        handle.noteRetryAfter(30)
        let first: TimeInterval? = handle.takeRetryAfter()
        #expect(first == 30)
        let second: TimeInterval? = handle.takeRetryAfter()
        #expect(second == nil)
        let suggested: TimeInterval? =
            handle.suggestedRetryDelay
        #expect(suggested == nil)
    }

    @Test func retryAfterNilKeepsSiblingValue() {
        // Phase 34 (L2): a later failing response with
        // NO Retry-After header must NOT clear a sibling
        // part's capture — parts fail concurrently and
        // the server's longest requested wait is the
        // floor. (Was retryAfterNilClearsStaleValue.)
        let handle = DownloadHandle()
        handle.noteRetryAfter(120)
        handle.noteRetryAfter(nil)
        let suggested: TimeInterval? =
            handle.suggestedRetryDelay
        #expect(suggested == 120)
        let taken: TimeInterval? = handle.takeRetryAfter()
        #expect(taken == 120)
    }

    @Test func retryAfterClampedToCap() {
        let handle = DownloadHandle()
        handle.noteRetryAfter(86_400)
        let suggested: TimeInterval? =
            handle.suggestedRetryDelay
        let cap: TimeInterval =
            HTTPFailureClassifier.maxRetryAfterDelay
        #expect(suggested == cap)
        // Phase 34 (L2): max-keep against a fresh
        // capture — a smaller later value (clamped
        // to 0) does not lower the floor.
        handle.noteRetryAfter(-5)
        let clampedLow: TimeInterval? =
            handle.suggestedRetryDelay
        #expect(clampedLow == cap)
    }
}

@Suite("Phase 32 rate limiter debt")
struct Phase32RateLimiterDebtTests {
    @Test func debtCarriesToNextCharge() {
        // Documented behaviour: a charged-but-not-waited
        // final chunk slows the next download sharing the
        // limiter instead of being forgiven.
        let clock = Phase32FakeClock()
        let limiter = RateLimiter(
            bytesPerSecond: 1_000,
            now: { clock.now }
        )
        limiter.charge(forBytes: 1_000)
        let delay: TimeInterval = limiter.reserve(
            forBytes: 1_000
        )
        #expect(delay == 2)
        clock.advance(by: 2.25)
        let afterWait: TimeInterval = limiter.reserve(
            forBytes: 250
        )
        // Quarter-second burst capacity (250 tokens)
        // covers this exactly after the debt is repaid.
        #expect(afterWait == 0)
    }

    @Test func turningLimitOffClearsDebt() {
        let clock = Phase32FakeClock()
        let limiter = RateLimiter(
            bytesPerSecond: 1_000,
            now: { clock.now }
        )
        limiter.charge(forBytes: 100_000)
        limiter.setLimit(bytesPerSecond: nil)
        let delay: TimeInterval = limiter.reserve(
            forBytes: 100_000
        )
        #expect(delay == 0)
        let limit: Int? = limiter.currentLimitBytesPerSecond
        #expect(limit == nil)
    }

    @Test func rateLimiterDebtIsBounded() {
        // One huge charged chunk (e.g. a final chunk far
        // larger than the limit) must not park every
        // later download for hours: debt is capped at a
        // sane bound. 3,600s is deliberately generous —
        // any reasonable cap passes; unbounded debt at
        // 1,000 B/s after 100 MB is ~100,000s.
        let clock = Phase32FakeClock()
        let limiter = RateLimiter(
            bytesPerSecond: 1_000,
            now: { clock.now }
        )
        limiter.charge(forBytes: 100_000_000)
        let delay: TimeInterval = limiter.reserve(
            forBytes: 1_000
        )
        #expect(delay <= 3_600, "delay \(delay)")
    }

    @Test func waitBlockingExitsWhenToldToStop() {
        // Pause/cancel responsiveness: even with large
        // debt, shouldContinue == false returns promptly
        // (upper bound only, cannot flake slow).
        let limiter = RateLimiter(bytesPerSecond: 1_000)
        limiter.charge(forBytes: 1_000_000)
        let start = Date()
        limiter.waitBlocking(forBytes: 1_000) { false }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 2, "elapsed \(elapsed)")
    }
}

// MARK: - Specialist B additions (H2/H3 + mediums/lows)

private func phase32BMetadata(
    probeSucceeded: Bool = true,
    contentLength: Int64? = 1_000_000,
    etag: String? = "\"v1\"",
    acceptsRanges: Bool = true
) -> DownloadMetadata {
    DownloadMetadata(
        finalURL: URL(string: "https://example.com/file.bin")!,
        headStatus: probeSucceeded ? 200 : nil,
        headSucceeded: probeSucceeded,
        contentLength: contentLength,
        etag: etag,
        acceptsRanges: acceptsRanges,
        contentDisposition: nil,
        contentType: nil,
        probeSucceeded: probeSucceeded
    )
}

@Suite("Phase 32 H2 strong-ETag segmentation gate")
struct Phase32BSegmentationGateTests {
    @Test func strongETagSegments() {
        #expect(SegmentationGate.canSegment(
            metadata: phase32BMetadata()
        ))
    }

    @Test func weakOrAbsentETagFallsBack() {
        #expect(!SegmentationGate.canSegment(
            metadata: phase32BMetadata(etag: "W/\"v1\"")
        ))
        #expect(!SegmentationGate.canSegment(
            metadata: phase32BMetadata(etag: nil)
        ))
        #expect(!SegmentationGate.canSegment(
            metadata: phase32BMetadata(etag: "v1")
        ))
    }

    @Test func otherPreconditionsStillRequired() {
        #expect(!SegmentationGate.canSegment(
            metadata: phase32BMetadata(probeSucceeded: false)
        ))
        #expect(!SegmentationGate.canSegment(
            metadata: phase32BMetadata(acceptsRanges: false)
        ))
        #expect(!SegmentationGate.canSegment(
            metadata: phase32BMetadata(contentLength: nil)
        ))
        #expect(!SegmentationGate.canSegment(
            metadata: phase32BMetadata(contentLength: 0)
        ))
    }
}

@Suite("Phase 32 H3 inconclusive probe classification")
struct Phase32BResumeProbeTests {
    @Test func silentProbeIsInconclusive() {
        #expect(ResumeProbeDecision.classify(
            metadata: phase32BMetadata(
                probeSucceeded: false,
                contentLength: nil, etag: nil,
                acceptsRanges: false
            ),
            recordedETag: "\"v1\"",
            totalBytes: 1_000_000
        ) == .inconclusive)
    }

    @Test func matchingValidatorsTrusted() {
        #expect(ResumeProbeDecision.classify(
            metadata: phase32BMetadata(),
            recordedETag: "\"v1\"",
            totalBytes: 1_000_000
        ) == .trusted)
        #expect(ResumeProbeDecision.classify(
            metadata: phase32BMetadata(contentLength: nil),
            recordedETag: "\"v1\"",
            totalBytes: 1_000_000
        ) == .trusted)
    }

    @Test func provenMismatchRestarts() {
        #expect(ResumeProbeDecision.classify(
            metadata: phase32BMetadata(etag: "\"v2\""),
            recordedETag: "\"v1\"",
            totalBytes: 1_000_000
        ) == .provenMismatch)
        #expect(ResumeProbeDecision.classify(
            metadata: phase32BMetadata(etag: nil),
            recordedETag: "\"v1\"",
            totalBytes: 1_000_000
        ) == .provenMismatch)
        #expect(ResumeProbeDecision.classify(
            metadata: phase32BMetadata(contentLength: 999),
            recordedETag: "\"v1\"",
            totalBytes: 1_000_000
        ) == .provenMismatch)
    }

    @Test func rangesProvenGoneIsSequentialRestart() {
        #expect(ResumeProbeDecision.classify(
            metadata: phase32BMetadata(acceptsRanges: false),
            recordedETag: "\"v1\"",
            totalBytes: 1_000_000
        ) == .rangesUnavailable)
    }
}

@Suite("Phase 32 transfer guards")
struct Phase32BTransferGuardTests {
    @Test func contentEncodingIdentityOnly() {
        #expect(ContentEncodingValidator.isIdentity(nil))
        #expect(ContentEncodingValidator.isIdentity("identity"))
        #expect(ContentEncodingValidator.isIdentity(" Identity "))
        #expect(!ContentEncodingValidator.isIdentity("gzip"))
        #expect(!ContentEncodingValidator.isIdentity("br"))
    }

    @Test func enospcClassifiedResumable() {
        let posix = NSError(
            domain: NSPOSIXErrorDomain, code: Int(ENOSPC)
        )
        #expect(DownloadError.isNoSpace(posix))
        let wrapped = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileWriteOutOfSpaceError,
            userInfo: [NSUnderlyingErrorKey: posix]
        )
        #expect(DownloadError.isNoSpace(wrapped))
        #expect(DownloadError.writeFailure(
            posix, context: "write", required: 10
        ) == .insufficientSpace(required: 10, available: 0))
        #expect(HTTPFailureClassifier.leavesResumable(
            .insufficientSpace(required: 10, available: 0)
        ))
        #expect(HTTPFailureClassifier.queueDecision(
            error: .insufficientSpace(required: 10, available: 0),
            retryAfter: nil,
            forbiddenAlreadyRetried: false,
            baseDelay: 5
        ) == .transient(minimumDelay: 60))
        let other = NSError(
            domain: NSPOSIXErrorDomain, code: Int(EACCES)
        )
        #expect(!DownloadError.isNoSpace(other))
    }

    @Test func dripFeedGuardWindows() {
        var drip = DripFeedGuard()
        let start = Date(timeIntervalSince1970: 1_000)
        let d1 = drip.isDripping(totalBytes: 100, now: start)
        #expect(!d1)
        let d2 = drip.isDripping(
            totalBytes: 101,
            now: start.addingTimeInterval(10)
        )
        #expect(!d2)
        let d3 = drip.isDripping(
            totalBytes: 200,
            now: start.addingTimeInterval(
                DripFeedGuard.windowSeconds + 1
            )
        )
        #expect(d3)
        var healthy = DripFeedGuard()
        _ = healthy.isDripping(totalBytes: 0, now: start)
        let h1 = healthy.isDripping(
            totalBytes: DripFeedGuard.minimumBytesPerWindow,
            now: start.addingTimeInterval(
                DripFeedGuard.windowSeconds + 1
            )
        )
        #expect(!h1)
    }
}

@Suite("Phase 32 partial-path and run guards")
struct Phase32BGuardTests {
    @Test func partialPathTrust() {
        let id = UUID()
        let directory = "/tmp/downloads"
        let good = directory
            + "/.file.bin.fluxora-partial-"
            + id.uuidString.lowercased()
        #expect(PartialPathValidator.isTrusted(
            partialPath: good,
            destinationDirectory: directory, id: id
        ))
        #expect(!PartialPathValidator.isTrusted(
            partialPath: "/etc/passwd",
            destinationDirectory: directory, id: id
        ))
        #expect(!PartialPathValidator.isTrusted(
            partialPath: directory + "/../secret",
            destinationDirectory: directory, id: id
        ))
        #expect(!PartialPathValidator.isTrusted(
            partialPath: directory
                + "/.file.bin.fluxora-partial-"
                + UUID().uuidString.lowercased(),
            destinationDirectory: directory, id: id
        ))
    }

    @Test func duplicateRunClaim() {
        let registry = ActiveRunRegistry()
        let id = UUID()
        #expect(registry.claim(id))
        #expect(!registry.claim(id))
        registry.release(id)
        #expect(registry.claim(id))
        registry.release(id)
    }

    @Test func hostLimiterCapsAndReleases() async {
        let limiter = HostConnectionLimiter(limit: 2)
        let url = URL(string: "https://example.com/a")!
        #expect(await limiter.acquire(url: url) { true })
        #expect(await limiter.acquire(url: url) { true })
        #expect(limiter.activeCount(for: url) == 2)
        let third = await limiter.acquire(url: url) { false }
        #expect(!third)
        limiter.release(url: url)
        #expect(await limiter.acquire(url: url) { true })
        limiter.release(url: url)
        limiter.release(url: url)
        #expect(limiter.activeCount(for: url) == 0)
    }

    @Test func interruptibleSleepStopsEarly() async {
        let start = Date()
        let slept = await sleepInterruptibly(seconds: 30) {
            Date().timeIntervalSince(start) < 0.12
        }
        #expect(!slept)
        // Generous bound: CI runners are heavily loaded when tests run in parallel.
        #expect(Date().timeIntervalSince(start) < 25)
        #expect(await sleepInterruptibly(seconds: 0.01) { true })
    }
}

@Suite("Phase 32 mirror guards")
struct Phase32BMirrorTests {
    @Test func resumablePrimaryNeverMirrors() {
        let mirror = URL(string: "https://mirror.example/f")!
        #expect(MirrorPolicy.decision(
            queueDecision: .hardFailure,
            transientBudgetExhausted: false,
            userInitiated: false,
            mirror: mirror,
            alreadyTriedMirror: false,
            primaryResumable: true
        ) == .none)
        #expect(MirrorPolicy.decision(
            queueDecision: .hardFailure,
            transientBudgetExhausted: false,
            userInitiated: false,
            mirror: mirror,
            alreadyTriedMirror: false,
            primaryResumable: false
        ) == .tryMirror(mirror))
    }

    @Test func insecureMirrorWarning() {
        let https = URL(string: "https://example.com/f.dmg")!
        let http = URL(string: "http://mirror.example/f.dmg")!
        #expect(MirrorPolicy.insecureMirrorWarning(
            primary: https, mirror: http
        ) != nil)
        #expect(MirrorPolicy.insecureMirrorWarning(
            primary: https,
            mirror: URL(string: "https://mirror.example/f.dmg")!
        ) == nil)
        let httpPrimary = URL(string: "http://example.com/f.dmg")!
        #expect(MirrorPolicy.insecureMirrorWarning(
            primary: httpPrimary, mirror: http
        ) != nil)
        #expect(MirrorPolicy.insecureMirrorWarning(
            primary: URL(string: "http://example.com/f.txt")!,
            mirror: URL(string: "http://mirror.example/f.txt")!
        ) == nil)
    }
}

@Suite("Phase 32 filename scalar edges")
struct Phase32BFilenameTests {
    @Test func invisibleScalarsStripped() {
        #expect(FilenameSanitizer.sanitize(
            "re\u{00AD}port.pdf"
        ) == "report.pdf")
        #expect(FilenameSanitizer.sanitize(
            "report\u{E0041}.pdf"
        ) == "report.pdf")
        #expect(FilenameSanitizer.sanitize(
            "report\u{FFF9}.pdf"
        ) == "report.pdf")
    }

    @Test func leadingCombiningMarkStripped() {
        #expect(FilenameSanitizer.sanitize(
            "\u{0301}report.pdf"
        ) == "report.pdf")
        #expect(FilenameSanitizer.sanitize(
            "cafe\u{0301}.pdf"
        ) == "cafe\u{0301}.pdf")
    }

    @Test func reservedSuperscriptAndZero() {
        #expect(FilenameSanitizer.sanitize("COM0.txt")
            == "_COM0.txt")
        #expect(FilenameSanitizer.sanitize("com\u{00B9}.txt")
            == "_com\u{00B9}.txt")
    }
}
