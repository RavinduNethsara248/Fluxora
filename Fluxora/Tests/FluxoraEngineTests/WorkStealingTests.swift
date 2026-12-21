import FluxoraHTTPFixtureSupport
import FluxoraStore
import Foundation
import Testing

@testable import FluxoraEngine

// Phase 14: dynamic work-stealing + faster probing.
//
// Pure tests cover the steal decision logic and the coordinator's
// disjointness / contiguous-prefix persistence accounting.
// Integration tests force a steal deterministically: one segment
// GET draws a 500 and its worker backs off for 200 ms while the
// other workers finish their segments and steal the straggler's
// tail (recursively) instead of idling. Helpers (withTimeout,
// makeTempDirectory, directoryContents, ProgressCollector) are
// shared with EngineDownloadTests.swift in this target.

/// Polls the journal briefly (entries land just after bodies are
/// written server-side).
func workStealingJournalEntries(
    _ server: HTTPFixtureServer,
    atLeast count: Int
) async -> [JournalEntry] {
    for _ in 0..<200 where server.journal.all.count < count {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return server.journal.all
}

@Suite("Work-stealing planner (pure)")
struct StealPlannerTests {
    @Test func splitPointIsRemainderMidpoint() {
        #expect(StealPlanner.splitPoint(
            cursor: 0, end: 1000, minStealBytes: 100
        ) == 500)
        #expect(StealPlanner.splitPoint(
            cursor: 300, end: 1000, minStealBytes: 100
        ) == 650)
        // Odd remainder: tail is never smaller than the kept half.
        #expect(StealPlanner.splitPoint(
            cursor: 0, end: 1001, minStealBytes: 100
        ) == 500)
    }

    @Test func splitPointRefusesSmallRemainders() {
        // Remaining must be at least 2 * minStealBytes so both
        // halves are worth a request.
        #expect(StealPlanner.splitPoint(
            cursor: 0, end: 199, minStealBytes: 100
        ) == nil)
        #expect(StealPlanner.splitPoint(
            cursor: 0, end: 200, minStealBytes: 100
        ) == 100)
        #expect(StealPlanner.splitPoint(
            cursor: 1000, end: 1000, minStealBytes: 100
        ) == nil)
        // Degenerate minimum is clamped, never traps.
        #expect(StealPlanner.splitPoint(
            cursor: 0, end: 10, minStealBytes: 0
        ) == 5)
    }

    @Test func victimIsLargestRemainderWithDeterministicTieBreak() {
        let candidates: [(index: Int, remaining: Int64)] = [
            (index: 3, remaining: 500),
            (index: 1, remaining: 900),
            (index: 2, remaining: 900),
            (index: 0, remaining: 150),
        ]
        #expect(StealPlanner.victimPartID(
            candidates: candidates, minStealBytes: 100
        ) == 1)
        #expect(StealPlanner.victimPartID(
            candidates: [(index: 0, remaining: 199)],
            minStealBytes: 100
        ) == nil)
        #expect(StealPlanner.victimPartID(
            candidates: [], minStealBytes: 100
        ) == nil)
    }
}

@Suite("Work-stealing coordinator")
struct WorkStealingCoordinatorTests {
    private func coordinator(
        _ segments: [(Int, Int64, Int64, Int64)]
    ) -> WorkStealingCoordinator {
        WorkStealingCoordinator(segments: segments.map {
            WorkStealingCoordinator.SegmentInput(
                index: $0.0, start: $0.1, end: $0.2,
                initialCompleted: $0.3
            )
        })
    }

    @Test func initialClaimsTileRemainingRangesInOrder() {
        let coordinator = coordinator([
            (0, 0, 1000, 0),
            (1, 1000, 2000, 500), // resumed: prefix already recorded
            (2, 2000, 3000, 1000), // already complete: no part
        ])
        let first = coordinator.claimInitial()
        #expect(first?.segmentIndex == 0)
        #expect(first?.start == 0)
        #expect(first?.end == 1000)
        let second = coordinator.claimInitial()
        #expect(second?.segmentIndex == 1)
        #expect(second?.start == 1500)
        #expect(second?.end == 2000)
        #expect(coordinator.claimInitial() == nil)
        #expect(!coordinator.allComplete)
    }

    @Test func stealSplitsLargestRemainderDisjointly() {
        let coordinator = coordinator([
            (0, 0, 1000, 0),
            (1, 1000, 2000, 500),
        ])
        // Unclaimed parts are never stolen from.
        #expect(coordinator.trySteal(minStealBytes: 100) == nil)
        let victim = coordinator.claimInitial()
        _ = coordinator.claimInitial()
        let tail = coordinator.trySteal(minStealBytes: 100)
        // Segment 0 remainder (1000) beats segment 1 (500).
        #expect(tail?.segmentIndex == 0)
        #expect(tail?.start == 500)
        #expect(tail?.end == 1000)
        // Victim's effective end shrank to the split point: the
        // two parts tile [0, 1000) with no overlap and no gap.
        #expect(victim.map {
            coordinator.effectiveEnd(partID: $0.partID)
        } == 500)
    }

    @Test func stealsAreRecursive() {
        let coordinator = coordinator([(0, 0, 8000, 0)])
        _ = coordinator.claimInitial()
        let tail = coordinator.trySteal(minStealBytes: 1000)
        #expect(tail?.start == 4000)
        #expect(tail?.end == 8000)
        // Prefix and tail tie at 4000 remaining; lowest part ID
        // (the prefix) is split next.
        let second = coordinator.trySteal(minStealBytes: 1000)
        #expect(second?.start == 2000)
        #expect(second?.end == 4000)
        // Now the tail (4000) is the largest remainder.
        let third = coordinator.trySteal(minStealBytes: 1000)
        #expect(third?.start == 6000)
        #expect(third?.end == 8000)
        // Four remainders of 2000 = 2 * minStealBytes remain;
        // each allows exactly one more split into 1000s, then
        // nothing is stealable.
        for _ in 0..<4 {
            #expect(
                coordinator.trySteal(minStealBytes: 1000) != nil
            )
        }
        #expect(coordinator.trySteal(minStealBytes: 1000) == nil)
    }

    @Test func recordedProgressIsContiguousFlushedPrefixOnly() {
        let coordinator = coordinator([(0, 0, 1000, 0)])
        let prefix = coordinator.claimInitial()
        let tail = coordinator.trySteal(minStealBytes: 100)
        guard let prefix, let tail else {
            Issue.record("expected prefix and stolen tail")
            return
        }
        // Tail finishes and flushes first: beyond a gap, so
        // nothing may be recorded yet.
        _ = coordinator.beginWrite(partID: tail.partID)
        coordinator.endWrite(partID: tail.partID, cursor: 1000)
        coordinator.reportFlushed(partID: tail.partID, cursor: 1000)
        #expect(coordinator.claimPersist(segmentIndex: 0) == nil)
        // Live progress still counts the tail bytes.
        #expect(coordinator.totalWritten(segmentIndex: 0) == 500)

        // Prefix writes but has not flushed: still not recordable.
        _ = coordinator.beginWrite(partID: prefix.partID)
        coordinator.endWrite(partID: prefix.partID, cursor: 500)
        #expect(coordinator.claimPersist(segmentIndex: 0) == nil)
        #expect(coordinator.totalWritten(segmentIndex: 0) == 1000)

        // Prefix flush closes the gap: the whole segment becomes
        // recordable at once, exactly once.
        coordinator.reportFlushed(partID: prefix.partID, cursor: 500)
        let claim = coordinator.claimPersist(segmentIndex: 0)
        #expect(claim?.completedBytes == 1000)
        #expect(claim?.isComplete == true)
        #expect(coordinator.claimPersist(segmentIndex: 0) == nil)
    }

    @Test func recordedProgressAdvancesMonotonicallyAcrossParts() {
        let coordinator = coordinator([(0, 0, 1000, 200)])
        let prefix = coordinator.claimInitial()
        #expect(prefix?.start == 200)
        guard let prefix else { return }
        coordinator.reportFlushed(partID: prefix.partID, cursor: 450)
        let first = coordinator.claimPersist(segmentIndex: 0)
        #expect(first?.completedBytes == 450)
        #expect(first?.isComplete == false)
        // No advance, no second hand-out of the same value.
        #expect(coordinator.claimPersist(segmentIndex: 0) == nil)
        coordinator.reportFlushed(partID: prefix.partID, cursor: 400)
        #expect(coordinator.claimPersist(segmentIndex: 0) == nil)
    }
}

@Suite("Work-stealing integration")
struct WorkStealingIntegrationTests {
    /// Ordinal 1 = HEAD, ordinal 2 = one segment GET fails 500
    /// (its worker backs off 200 ms), the rest serve normally.
    /// The other workers finish and must steal the straggler's
    /// tail instead of idling: more range GETs than segments,
    /// exact bytes, monotonic progress.
    @Test func segmentedStealsStragglerTail() async throws {
        let total: Int64 = 4_194_304
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .statusSequence([200, 500, 200])
            ),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let engine = SegmentedDownloadEngine(
            minSegmentBytes: 1024, minStealBytes: 65_536
        )
        let collector = ProgressCollector()
        let result = try await withTimeout(seconds: 30) {
            try await engine.download(
                url: server.url(forPath: "/file"),
                toDirectory: directory,
                segments: 4,
                expectedSHA256: fixture.sha256(),
                progress: { collector.append($0) }
            )
        }
        #expect(result.segmentsUsed == 4)
        #expect(result.byteCount == total)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(try directoryContents(directory) == ["file"])

        let entries = await workStealingJournalEntries(server, atLeast: 6)
        let rangeGets = entries.filter { $0.method == "GET" && $0.range != nil }
        // 4 initial segment GETs (one 500) + stolen tails + the
        // straggler's retry of its shrunken prefix.
        #expect(rangeGets.count > 4)
        #expect(rangeGets.filter { $0.statusCode == 500 }.count == 1)
        #expect(rangeGets.filter { $0.statusCode == 206 }
            .allSatisfy { $0.ifRange != nil })

        let updates = collector.updates
        #expect(!updates.isEmpty)
        for (previous, next) in zip(updates, updates.dropFirst()) {
            #expect(next.bytesReceived >= previous.bytesReceived)
        }
        #expect(updates.allSatisfy { $0.bytesReceived <= total })
        #expect(updates.last?.bytesReceived == total)
    }

    /// Same straggler setup through the resumable engine: the
    /// stored plan stays 4 segments, every segment ends recorded
    /// complete, and recorded progress equals the total — the
    /// contiguous-prefix accounting survives stealing.
    @Test func resumableStealsAndRecordsContiguousProgress() async throws {
        let total: Int64 = 4_194_304
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .statusSequence([200, 500, 200])
            ),
        ])
        defer { server.stop() }
        let destination = try makeTempDirectory()
        let dbDirectory = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(at: dbDirectory)
        }
        let store = try DownloadStore(
            url: dbDirectory.appendingPathComponent("fluxora.sqlite3")
        )
        defer { store.close() }
        let engine = ResumableDownloadEngine(
            store: store, minSegmentBytes: 1024, minStealBytes: 65_536
        )

        let id = UUID()
        let result = try await withTimeout(seconds: 30) {
            try await engine.download(
                id: id,
                url: server.url(forPath: "/file"),
                toDirectory: destination,
                segments: 4,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 4)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(try store.download(id: id)?.state == .completed)
        let segments = try store.segments(downloadID: id)
        #expect(segments.count == 4)
        #expect(segments.allSatisfy { $0.isComplete })
        #expect(try store.recordedProgress(downloadID: id) == total)

        let entries = await workStealingJournalEntries(server, atLeast: 6)
        let rangeGets = entries.filter { $0.method == "GET" && $0.range != nil }
        #expect(rangeGets.count > 4)
    }

    /// HEAD unsupported (501): the ranged GET probe discovers
    /// size/ETag/range support, so the resumable engine segments
    /// and records instead of falling back to sequential.
    @Test func headUnsupportedSegmentsViaRangeProbe() async throws {
        let total: Int64 = 262_144
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .headUnsupported
            ),
        ])
        defer { server.stop() }
        let destination = try makeTempDirectory()
        let dbDirectory = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: destination)
            try? FileManager.default.removeItem(at: dbDirectory)
        }
        let store = try DownloadStore(
            url: dbDirectory.appendingPathComponent("fluxora.sqlite3")
        )
        defer { store.close() }
        let engine = ResumableDownloadEngine(
            store: store, minSegmentBytes: 1024
        )

        let id = UUID()
        let result = try await withTimeout(seconds: 30) {
            try await engine.download(
                id: id,
                url: server.url(forPath: "/file"),
                toDirectory: destination,
                segments: 4,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 4)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(result.metadata.headSucceeded == false)
        #expect(result.metadata.probeSucceeded == true)
        #expect(result.metadata.contentLength == total)
        #expect(result.metadata.acceptsRanges == true)
        #expect(try store.segments(downloadID: id).count == 4)
        #expect(try store.recordedProgress(downloadID: id) == total)

        // Exactly one probe GET (bytes=0-0) between HEAD and the
        // segment GETs; its body was never written anywhere.
        let entries = await workStealingJournalEntries(server, atLeast: 6)
        let probes = entries.filter { $0.range == "bytes=0-0" }
        #expect(probes.count == 1)
        #expect(probes.first?.statusCode == 206)
    }
}
