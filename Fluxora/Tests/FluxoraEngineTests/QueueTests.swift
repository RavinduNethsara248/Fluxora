import FluxoraEngine
import FluxoraHTTPFixtureSupport
import FluxoraStore
import Foundation
import Testing

// Phase 6 queue/scheduler tests against the Phase 2 loopback
// fixture server. Helpers (withTimeout, makeTempDirectory,
// directoryContents) are shared with EngineDownloadTests.swift in
// this target.
//
// Determinism notes:
// - `.delayed` sleeps before serving every request (HEAD and
//   segment GETs, range-aware), giving a wide, reliable window
//   to pause/stop an active download.
// - The transient-retry test uses statusSequence([200, 500, 200])
//   with segments=2 and engine maxSegmentRetries=0: ordinal 1 is
//   the HEAD probe (200), one segment GET gets the 500 (the other
//   gets 200 or is aborted before sending), and every later
//   request repeats the final 200. Whichever segment drew the
//   500, the engine leaves the record paused with a recoverable
//   httpStatus(500), and the queue retry then completes exactly.

/// Thread-safe queue-event collector with order/active tracking.
final class QueueEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var startedOrderStorage: [UUID] = []
    private var completedOrderStorage: [UUID] = []
    private var activeIDs: Set<UUID> = []
    private var maxActiveStorage = 0
    private var retryCountStorage = 0
    private var failedStorage: [String] = []
    private var storageErrorStorage: [String] = []

    func record(_ event: QueueEvent) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case .started(let id):
            startedOrderStorage.append(id)
            activeIDs.insert(id)
            maxActiveStorage = max(maxActiveStorage, activeIDs.count)
        case .completed(let id, _):
            completedOrderStorage.append(id)
            activeIDs.remove(id)
        case .failed(let id, let reason):
            failedStorage.append(reason)
            activeIDs.remove(id)
        case .paused(let id), .cancelled(let id):
            activeIDs.remove(id)
        case .retryScheduled(let id, _, _):
            retryCountStorage += 1
            activeIDs.remove(id)
        case .storageError(let reason):
            storageErrorStorage.append(reason)
        case .queued, .progress:
            break
        }
    }

    var startedOrder: [UUID] {
        lock.lock()
        defer { lock.unlock() }
        return startedOrderStorage
    }

    var completedOrder: [UUID] {
        lock.lock()
        defer { lock.unlock() }
        return completedOrderStorage
    }

    var maxActive: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxActiveStorage
    }

    var retryEvents: Int {
        lock.lock()
        defer { lock.unlock() }
        return retryCountStorage
    }

    var storageErrors: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storageErrorStorage
    }

    var failures: [String] {
        lock.lock()
        defer { lock.unlock() }
        return failedStorage
    }
}

/// One-shot flag for "has this async wait returned yet" checks.
final class DoneBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func markDone() {
        lock.lock()
        done = true
        lock.unlock()
    }
    var isDone: Bool {
        lock.lock()
        defer { lock.unlock() }
        return done
    }
}

@Suite("Download queue")
struct QueueTests {
    struct Environment {
        let destination: URL
        let databaseURL: URL
        let store: DownloadStore
        let engine: ResumableDownloadEngine

        func cleanup() {
            store.close()
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(
                at: databaseURL.deletingLastPathComponent()
            )
        }

        func makeQueue(
            maxConcurrent: Int = 3,
            maxRetries: Int = 3,
            retryBaseDelay: TimeInterval = 0.1,
            collector: QueueEventCollector? = nil
        ) -> DownloadQueue {
            let handler: (@Sendable (QueueEvent) -> Void)?
            if let collector {
                handler = { event in collector.record(event) }
            } else {
                handler = nil
            }
            return DownloadQueue(
                engine: engine,
                maxConcurrent: maxConcurrent,
                maxRetries: maxRetries,
                retryBaseDelay: retryBaseDelay,
                maxRetryDelay: 1,
                eventHandler: handler
            )
        }
    }

    private func makeEnvironment(
        maxSegmentRetries: Int = 2
    ) throws -> Environment {
        let destination = try makeTempDirectory()
        let dbDirectory = try makeTempDirectory()
        let databaseURL = dbDirectory.appendingPathComponent(
            "fluxora.sqlite3"
        )
        let store = try DownloadStore(url: databaseURL)
        return Environment(
            destination: destination,
            databaseURL: databaseURL,
            store: store,
            engine: ResumableDownloadEngine(
                store: store,
                minSegmentBytes: 1024,
                maxSegmentRetries: maxSegmentRetries
            )
        )
    }

    /// Polls a condition (store/event state) with a deadline.
    private func waitUntil(
        seconds: Double = 10,
        _ condition: @Sendable () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func state(
        _ env: Environment, _ id: UUID
    ) -> StoredDownloadState? {
        (try? env.store.download(id: id))??.state
    }

    @Test func fifoOrderWithOneSlot() async throws {
        let fixtures = (0..<3).map {
            FixtureDescriptor(seed: UInt64(10 + $0), version: 1, size: 65_536)
        }
        let server = try HTTPFixtureServer(scenarios: fixtures.enumerated().map {
            FixtureScenario(path: "/file\($0.offset)", fixture: $0.element)
        })
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(maxConcurrent: 1, collector: collector)

        var ids: [UUID] = []
        for index in fixtures.indices {
            ids.append(try await queue.enqueue(
                url: server.url(forPath: "/file\(index)"),
                toDirectory: env.destination,
                segments: 2,
                expectedSHA256: fixtures[index].sha256()
            ))
        }
        // Enqueue alone starts no network activity.
        #expect(server.journal.all.isEmpty)
        #expect(ids.allSatisfy { state(env, $0) == .queued })

        await queue.start()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(collector.completedOrder == ids)
        for (index, id) in ids.enumerated() {
            let record = try env.store.download(id: id)
            #expect(record?.state == .completed)
            #expect(record?.sha256Hex == fixtures[index].sha256())
        }
        #expect(try directoryContents(env.destination)
            == ["file0", "file1", "file2"])
    }

    @Test func priorityOrderBeforeStart() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 32_768)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/low", fixture: fixture),
            FixtureScenario(path: "/high", fixture: fixture),
            FixtureScenario(path: "/mid", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(maxConcurrent: 1, collector: collector)

        let low = try await queue.enqueue(
            url: server.url(forPath: "/low"),
            toDirectory: env.destination, segments: 1, priority: 0
        )
        let high = try await queue.enqueue(
            url: server.url(forPath: "/high"),
            toDirectory: env.destination, segments: 1, priority: 10
        )
        let mid = try await queue.enqueue(
            url: server.url(forPath: "/mid"),
            toDirectory: env.destination, segments: 1, priority: 5
        )

        await queue.start()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(collector.completedOrder == [high, mid, low])
    }

    @Test func setPriorityReordersQueued() async throws {
        let fixture = FixtureDescriptor(seed: 7, version: 1, size: 32_768)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/a", fixture: fixture),
            FixtureScenario(path: "/b", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(maxConcurrent: 1, collector: collector)

        let a = try await queue.enqueue(
            url: server.url(forPath: "/a"),
            toDirectory: env.destination, segments: 1
        )
        let b = try await queue.enqueue(
            url: server.url(forPath: "/b"),
            toDirectory: env.destination, segments: 1
        )
        try await queue.setPriority(id: b, priority: 100)

        await queue.start()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(collector.completedOrder == [b, a])
        #expect(try env.store.download(id: b)?.priority == 100)
    }

    @Test func concurrencyLimitEnforced() async throws {
        // Each request is delayed 300 ms server-side; with one
        // segment per download, request concurrency equals
        // download concurrency.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 32_768)
        let server = try HTTPFixtureServer(scenarios: (0..<4).map {
            FixtureScenario(
                path: "/slow\($0)", fixture: fixture,
                behavior: .delayed(delayMS: 300)
            )
        })
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(maxConcurrent: 2, collector: collector)

        for index in 0..<4 {
            _ = try await queue.enqueue(
                url: server.url(forPath: "/slow\(index)"),
                toDirectory: env.destination, segments: 1
            )
        }
        await queue.start()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(collector.completedOrder.count == 4)
        #expect(collector.maxActive == 2)
        #expect(server.journal.observedPeakConcurrency <= 2)
    }

    @Test func scheduledStartWaitsForEligibility() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 32_768)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/later", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let queue = env.makeQueue(maxConcurrent: 1)

        let id = try await queue.enqueue(
            url: server.url(forPath: "/later"),
            toDirectory: env.destination,
            segments: 1,
            scheduledStartAt: Date().addingTimeInterval(1.2)
        )
        await queue.start()

        // waitUntilIdle must not return while a scheduled item is
        // still pending eligibility.
        let done = DoneBox()
        let waiter = Task {
            await queue.waitUntilIdle()
            done.markDone()
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(state(env, id) == .queued)
        #expect(server.journal.all.isEmpty)
        #expect(!done.isDone)

        try await withTimeout(seconds: 30) {
            await waiter.value
        }
        #expect(done.isDone)
        #expect(state(env, id) == .completed)
        #expect(try env.store.download(id: id)?.sha256Hex
            == fixture.sha256())
    }

    // BUG-06 regression: a store read failure is not an empty
    // queue — waitUntilIdle must not return, a storageError
    // event fires once, and stop() still releases waiters.
    @Test func storageFailureIsNotIdle() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 32_768)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/later", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(
            maxConcurrent: 1, collector: collector
        )
        _ = try await queue.enqueue(
            url: server.url(forPath: "/later"),
            toDirectory: env.destination,
            segments: 1,
            scheduledStartAt: Date().addingTimeInterval(3600)
        )
        await queue.start()
        // Fault injection: every store read now throws.
        env.store.close()
        await queue.start()
        let done = DoneBox()
        let waiter = Task {
            await queue.waitUntilIdle()
            done.markDone()
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        #expect(!done.isDone)
        #expect(collector.storageErrors.count == 1)
        await queue.stop()
        try await withTimeout(seconds: 10) {
            await waiter.value
        }
        #expect(done.isDone)
    }

    @Test func transientFailureRetriesAndCompletes() async throws {
        // Ordinals: 1 = HEAD 200; segment GETs draw 500 and 200
        // (order nondeterministic); all later requests repeat 200.
        // Engine segment retries are disabled so the queue-level
        // retry is what recovers the download.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 262_144)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/flaky", fixture: fixture,
                behavior: .statusSequence([200, 500, 200])
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment(maxSegmentRetries: 0)
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(
            maxConcurrent: 1, maxRetries: 3,
            retryBaseDelay: 0.1, collector: collector
        )

        let id = try await queue.enqueue(
            url: server.url(forPath: "/flaky"),
            toDirectory: env.destination,
            segments: 2,
            expectedSHA256: fixture.sha256()
        )
        await queue.start()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        let record = try env.store.download(id: id)
        #expect(record?.state == .completed)
        #expect(record?.sha256Hex == fixture.sha256())
        #expect(record?.retryCount == 1)
        #expect(record?.nextRetryAt == nil)
        #expect(collector.retryEvents == 1)
        #expect(collector.failures.isEmpty)
    }

    @Test func retryExhaustionLeavesPaused() async throws {
        // Every segment body truncates: transient forever. With a
        // one-retry budget the queue tries twice, then leaves the
        // record paused with its partial for manual resume.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 262_144)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/truncated", fixture: fixture,
                behavior: .truncatedPartial(afterBytes: 1024)
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment(maxSegmentRetries: 0)
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(
            maxConcurrent: 1, maxRetries: 1,
            retryBaseDelay: 0.1, collector: collector
        )

        let id = try await queue.enqueue(
            url: server.url(forPath: "/truncated"),
            toDirectory: env.destination, segments: 2
        )
        await queue.start()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        let record = try env.store.download(id: id)
        #expect(record?.state == .paused)
        #expect(record?.retryCount == 1)
        #expect(record?.errorDescription != nil)
        #expect(collector.retryEvents == 1)
        #expect(collector.failures.count == 1)
        // Partial kept, no final file.
        #expect(try directoryContents(env.destination).count == 1)
        #expect(try directoryContents(env.destination)
            .first?.hasPrefix(".truncated.fluxora-partial-") == true)
    }

    @Test func userPauseIsNotAutoRetried() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1_048_576)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/slow", fixture: fixture,
                behavior: .delayed(delayMS: 4000)
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(
            maxConcurrent: 1, retryBaseDelay: 0.1, collector: collector
        )

        let id = try await queue.enqueue(
            url: server.url(forPath: "/slow"),
            toDirectory: env.destination, segments: 2
        )
        await queue.start()
        let started = await waitUntil { collector.startedOrder == [id] }
        #expect(started)
        try await queue.pause(id: id)
        let paused = await waitUntil { state(env, id) == .paused }
        if !paused {
            Issue.record(
                "pause diag: state=\(String(describing: state(env, id))) journal=\(server.journal.all.map { "\($0.method) \($0.path) \($0.statusCode) range=\($0.range ?? "-")" })"
            )
        }
        #expect(paused)

        // Well past the retry backoff: still paused, no retry.
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(state(env, id) == .paused)
        #expect(try env.store.download(id: id)?.retryCount == 0)
        #expect(collector.retryEvents == 0)

        try await queue.resume(id: id)
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(state(env, id) == .completed)
        #expect(try env.store.download(id: id)?.sha256Hex
            == fixture.sha256())
    }

    @Test func pauseAllAndResumeAll() async throws {
        let fixture = FixtureDescriptor(seed: 7, version: 1, size: 524_288)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/one", fixture: fixture,
                behavior: .delayed(delayMS: 700)
            ),
            FixtureScenario(
                path: "/two", fixture: fixture,
                behavior: .delayed(delayMS: 700)
            ),
            FixtureScenario(path: "/three", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(maxConcurrent: 2, collector: collector)

        let one = try await queue.enqueue(
            url: server.url(forPath: "/one"),
            toDirectory: env.destination, segments: 1
        )
        let two = try await queue.enqueue(
            url: server.url(forPath: "/two"),
            toDirectory: env.destination, segments: 1
        )
        let three = try await queue.enqueue(
            url: server.url(forPath: "/three"),
            toDirectory: env.destination, segments: 1
        )
        await queue.start()
        let bothStarted = await waitUntil { collector.startedOrder.count == 2 }
        #expect(bothStarted)
        try await queue.pauseAll()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(state(env, one) == .paused)
        #expect(state(env, two) == .paused)
        #expect(state(env, three) == .paused)
        #expect(server.journal.requests(for: "/three") == 0)

        try await queue.resumeAll()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(collector.completedOrder.count == 3)
        for id in [one, two, three] {
            #expect(state(env, id) == .completed)
            #expect(try env.store.download(id: id)?.sha256Hex
                == fixture.sha256())
        }
    }

    @Test func cancelQueuedNeverStarts() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 524_288)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/first", fixture: fixture,
                behavior: .delayed(delayMS: 500)
            ),
            FixtureScenario(path: "/never", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(maxConcurrent: 1, collector: collector)

        let first = try await queue.enqueue(
            url: server.url(forPath: "/first"),
            toDirectory: env.destination, segments: 1
        )
        let never = try await queue.enqueue(
            url: server.url(forPath: "/never"),
            toDirectory: env.destination, segments: 1
        )
        await queue.start()
        let firstStarted = await waitUntil { collector.startedOrder == [first] }
        #expect(firstStarted)
        try await queue.cancel(id: never)
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(state(env, first) == .completed)
        #expect(state(env, never) == .cancelled)
        #expect(server.journal.requests(for: "/never") == 0)
        #expect(try directoryContents(env.destination) == ["first"])
    }

    @Test func stopPausesActiveAndResumeCompletes() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 524_288)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/slow", fixture: fixture,
                behavior: .delayed(delayMS: 4000)
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let collector = QueueEventCollector()
        let queue = env.makeQueue(maxConcurrent: 1, collector: collector)

        let id = try await queue.enqueue(
            url: server.url(forPath: "/slow"),
            toDirectory: env.destination, segments: 2
        )
        await queue.start()
        let started = await waitUntil { collector.startedOrder == [id] }
        #expect(started)
        await queue.stop()
        let running = await queue.isRunning
        #expect(!running)
        #expect(state(env, id) == .paused)

        try await queue.resume(id: id)
        await queue.start()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(state(env, id) == .completed)
        #expect(try env.store.download(id: id)?.sha256Hex
            == fixture.sha256())
    }

    @Test func restartRecoveryRequeuesInterruptedOnly() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 262_144)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/crashed", fixture: fixture),
            FixtureScenario(path: "/held", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let queue = env.makeQueue(maxConcurrent: 2)

        let crashed = try await queue.enqueue(
            url: server.url(forPath: "/crashed"),
            toDirectory: env.destination, segments: 2
        )
        let held = try await queue.enqueue(
            url: server.url(forPath: "/held"),
            toDirectory: env.destination, segments: 2
        )
        // Simulate a crash mid-transfer plus a user pause.
        var crashedRecord = try #require(
            try env.store.download(id: crashed)
        )
        crashedRecord.state = .downloading
        try env.store.updateDownload(crashedRecord)
        var heldRecord = try #require(try env.store.download(id: held))
        heldRecord.state = .paused
        try env.store.updateDownload(heldRecord)
        env.store.close()

        // Relaunch: fresh store/engine/queue on the same database.
        let store2 = try DownloadStore(url: env.databaseURL)
        defer { store2.close() }
        let engine2 = ResumableDownloadEngine(
            store: store2, minSegmentBytes: 1024
        )
        let queue2 = DownloadQueue(engine: engine2, maxConcurrent: 2)
        let recovered = try await queue2.recoverAndRequeue()
        #expect(recovered.map(\.id) == [crashed])
        #expect(try store2.download(id: crashed)?.state == .queued)
        #expect(try store2.download(id: held)?.state == .paused)

        await queue2.start()
        try await withTimeout(seconds: 30) {
            await queue2.waitUntilIdle()
        }
        #expect(try store2.download(id: crashed)?.state == .completed)
        #expect(try store2.download(id: crashed)?.sha256Hex
            == fixture.sha256())
        // User-paused work was not auto-started.
        #expect(try store2.download(id: held)?.state == .paused)
        #expect(server.journal.requests(for: "/held") == 0)
    }

    /// Seeds a record with real recorded progress: segment 0
    /// has 100_000 of 262_144 bytes, segment 1 is complete, and
    /// the partial file holds the correct bytes at both offsets.
    private func seedPartialProgress(
        env: Environment,
        url: URL,
        fixture: FixtureDescriptor,
        scenario: FixtureScenario,
        state: StoredDownloadState,
        expectedSHA256: String
    ) throws -> UUID {
        let id = UUID()
        let filename = "seeded"
        let partialURL = env.destination.appendingPathComponent(
            ".\(filename).fluxora-partial-"
                + id.uuidString.lowercased()
        )
        _ = FileManager.default.createFile(
            atPath: partialURL.path, contents: nil
        )
        let handle = try FileHandle(forWritingTo: partialURL)
        try handle.truncate(atOffset: UInt64(fixture.size))
        try handle.seek(toOffset: 0)
        try handle.write(
            contentsOf: fixture.chunk(offset: 0, count: 100_000)
        )
        try handle.seek(toOffset: 262_144)
        try handle.write(
            contentsOf: fixture.chunk(
                offset: 262_144, count: 262_144
            )
        )
        try handle.synchronize()
        try handle.close()
        let record = DownloadRecord(
            id: id,
            url: url.absoluteString,
            filename: filename,
            destinationDirectory: env.destination.path,
            partialPath: partialURL.path,
            totalBytes: fixture.size,
            etag: scenario.effectiveETag(for: fixture),
            state: state,
            segmentsUsed: 2,
            expectedSHA256: expectedSHA256
        )
        try env.store.saveRecordAndPlan(record, segments: [
            SegmentRecord(
                downloadID: id, index: 0,
                start: 0, end: 262_144,
                completedBytes: 100_000, state: .pending
            ),
            SegmentRecord(
                downloadID: id, index: 1,
                start: 262_144, end: 524_288,
                completedBytes: 262_144, state: .completed
            ),
        ])
        return id
    }

    // BUG-01 regression: queue resume must reuse recorded
    // progress, requesting only the missing sub-range.
    @Test func queueResumeReusesRecordedProgress() async throws {
        let fixture = FixtureDescriptor(
            seed: 42, version: 1, size: 524_288
        )
        let scenario = FixtureScenario(
            path: "/seeded", fixture: fixture
        )
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let id = try seedPartialProgress(
            env: env,
            url: server.url(forPath: "/seeded"),
            fixture: fixture,
            scenario: scenario,
            state: .paused,
            expectedSHA256: fixture.sha256()
        )
        let queue = env.makeQueue(maxConcurrent: 1)
        await queue.start()
        try await queue.resume(id: id)
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(state(env, id) == .completed)
        #expect(try env.store.download(id: id)?.sha256Hex
            == fixture.sha256())
        let getRanges = server.journal.all
            .filter { $0.method == "GET" }
            .map { $0.range ?? "-" }
        #expect(getRanges == ["bytes=100000-262143"])
    }

    // BUG-01 regression, crash path: recoverAndRequeue must
    // also reuse recorded progress.
    @Test func recoveryReusesRecordedProgress() async throws {
        let fixture = FixtureDescriptor(
            seed: 42, version: 1, size: 524_288
        )
        let scenario = FixtureScenario(
            path: "/seeded", fixture: fixture
        )
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let id = try seedPartialProgress(
            env: env,
            url: server.url(forPath: "/seeded"),
            fixture: fixture,
            scenario: scenario,
            state: .downloading,
            expectedSHA256: fixture.sha256()
        )
        let queue = env.makeQueue(maxConcurrent: 1)
        let recovered = try await queue.recoverAndRequeue()
        #expect(recovered.map(\.id) == [id])
        await queue.start()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(state(env, id) == .completed)
        #expect(try env.store.download(id: id)?.sha256Hex
            == fixture.sha256())
        let getRanges = server.journal.all
            .filter { $0.method == "GET" }
            .map { $0.range ?? "-" }
        #expect(getRanges == ["bytes=100000-262143"])
    }

    // BUG-01 guard rail: a changed representation must still
    // restart clean instead of reusing stale recorded bytes.
    @Test func queueResumeChangedETagRestartsClean() async throws {
        let fixtureV1 = FixtureDescriptor(
            seed: 42, version: 1, size: 524_288
        )
        let fixtureV2 = FixtureDescriptor(
            seed: 42, version: 2, size: 524_288
        )
        let scenario = FixtureScenario(
            path: "/seeded", fixture: fixtureV1,
            behavior: .versionSwitch(afterRequests: 0)
        )
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let id = try seedPartialProgress(
            env: env,
            url: server.url(forPath: "/seeded"),
            fixture: fixtureV1,
            scenario: scenario,
            state: .paused,
            expectedSHA256: fixtureV2.sha256()
        )
        let queue = env.makeQueue(maxConcurrent: 1)
        await queue.start()
        try await queue.resume(id: id)
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        #expect(state(env, id) == .completed)
        #expect(try env.store.download(id: id)?.sha256Hex
            == fixtureV2.sha256())
        let getRanges = server.journal.all
            .filter { $0.method == "GET" }
            .map { $0.range ?? "-" }
        #expect(getRanges.contains("bytes=0-262143"))
    }

    @Test func enqueueValidationAndIdleWhenNotRunning() async throws {
        let env = try makeEnvironment()
        defer { env.cleanup() }
        let queue = env.makeQueue()

        await #expect(throws: DownloadError.self) {
            _ = try await queue.enqueue(
                url: URL(string: "ftp://example.com/file")!,
                toDirectory: env.destination
            )
        }
        #expect(try env.store.allDownloads().isEmpty)

        // Not running: waitUntilIdle returns with queued work
        // untouched (documented semantics).
        let id = try await queue.enqueue(
            url: URL(string: "https://example.com/file.zip")!,
            toDirectory: env.destination,
            priority: 3,
            scheduledStartAt: Date().addingTimeInterval(3600)
        )
        try await withTimeout(seconds: 5) {
            await queue.waitUntilIdle()
        }
        #expect(state(env, id) == .queued)
        let next = try await queue.nextEligibilityDate()
        #expect(next != nil)
    }
}
