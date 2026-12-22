import FluxoraEngine
import FluxoraHTTPFixtureSupport
import FluxoraStore
import Foundation
import Testing

// Phase 5 resumable engine tests: persistence, pause/resume, and
// crash recovery against the Phase 2 loopback fixture server.
// Helpers (withTimeout, makeTempDirectory, directoryContents,
// expectDirectoryEmpty, ProgressCollector) are shared with
// EngineDownloadTests.swift in this target.
//
// Ordinal reminder: HEAD is request 1 for a path, segment GETs
// follow concurrently, pause/resume and fallbacks add their own
// HEAD + GETs. Switch-behavior tests are written so the final
// bytes are deterministic whichever safe path is taken.

/// Polls the journal briefly (entries land just after bodies are
/// written server-side).
func resumableJournalEntries(
    _ server: HTTPFixtureServer,
    atLeast count: Int
) async -> [JournalEntry] {
    for _ in 0..<200 where server.journal.all.count < count {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return server.journal.all
}

/// Parses `bytes=<start>-<end>` journal range headers.
func rangeStart(_ header: String?) -> Int64? {
    guard let header, header.hasPrefix("bytes=") else { return nil }
    let spec = header.dropFirst("bytes=".count)
    guard let dash = spec.firstIndex(of: "-") else { return nil }
    return Int64(spec[spec.startIndex..<dash])
}

@Suite("Resumable download engine")
struct ResumableEngineTests {
    /// One test environment: destination dir + separate db dir, so
    /// "directory empty" assertions are about downloads only.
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

        /// A fresh store+engine on the same database file, as
        /// after a relaunch. Caller closes the returned store.
        func relaunched() throws -> (DownloadStore, ResumableDownloadEngine) {
            let store = try DownloadStore(url: databaseURL)
            return (store, ResumableDownloadEngine(
                store: store, minSegmentBytes: 1024
            ))
        }
    }

    private func makeEnvironment() throws -> Environment {
        let destination = try makeTempDirectory()
        let dbDirectory = try makeTempDirectory()
        let databaseURL = dbDirectory.appendingPathComponent("fluxora.sqlite3")
        let store = try DownloadStore(url: databaseURL)
        return Environment(
            destination: destination,
            databaseURL: databaseURL,
            store: store,
            engine: ResumableDownloadEngine(
                store: store, minSegmentBytes: 1024
            )
        )
    }

    /// Downloads expecting a pause at >= `pauseAtFraction` of the
    /// total, driven from the progress callback.
    private func downloadExpectingPause(
        engine: ResumableDownloadEngine,
        server: HTTPFixtureServer,
        path: String = "/file",
        directory: URL,
        id: UUID,
        segments: Int = 4,
        totalBytes: Int64,
        pauseAtFraction: Double = 0.1
    ) async throws {
        let handle = DownloadHandle()
        let threshold = Int64(Double(totalBytes) * pauseAtFraction)
        do {
            _ = try await withTimeout(seconds: 30) {
                try await engine.download(
                    id: id,
                    url: server.url(forPath: path),
                    toDirectory: directory,
                    segments: segments,
                    handle: handle,
                    progress: { update in
                        if update.bytesReceived >= threshold {
                            handle.pause()
                        }
                    }
                )
            }
            Issue.record("paused download must not complete")
        } catch let error as DownloadError {
            if error != .paused {
                Issue.record("expected paused error, got \(error)")
            }
            #expect(error == .paused)
        }
    }

    @Test func segmentedDownloadCompletesAndRecords() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1_048_576)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        let result = try await withTimeout {
            try await env.engine.download(
                id: id,
                url: server.url(forPath: "/file"),
                toDirectory: env.destination,
                segments: 4,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 4)
        #expect(result.downloadID == id)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(try directoryContents(env.destination) == ["file"])

        let record = try env.store.download(id: id)
        #expect(record?.state == .completed)
        #expect(record?.sha256Hex == fixture.sha256())
        #expect(record?.totalBytes == 1_048_576)
        #expect(record?.partialPath == nil)
        #expect(record?.finalPath == result.fileURL.path)
        let segments = try env.store.segments(downloadID: id)
        #expect(segments.count == 4)
        #expect(segments.allSatisfy { $0.isComplete })
        #expect(try env.store.recordedProgress(downloadID: id) == 1_048_576)
    }

    @Test func pauseThenResumeWithNewInstance() async throws {
        // 16 MiB / 4 segments; pause at 10% from progress. Resume
        // through a brand-new store+engine on the same database,
        // as after quitting and relaunching the app.
        let total: Int64 = 16_777_216
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        try await downloadExpectingPause(
            engine: env.engine, server: server,
            directory: env.destination, id: id, totalBytes: total
        )

        let paused = try env.store.download(id: id)
        #expect(paused?.state == .paused)
        let recorded = try env.store.recordedProgress(downloadID: id)
        #expect(recorded > 0)
        #expect(recorded < total)
        // Partial kept, no final file.
        let contents = try directoryContents(env.destination)
        #expect(contents.count == 1)
        #expect(contents.first?.contains("fluxora-partial") == true)
        if let partialPath = paused?.partialPath {
            #expect(FileManager.default.fileExists(atPath: partialPath))
        } else {
            Issue.record("paused record must keep partialPath")
        }

        let journalBefore = await resumableJournalEntries(server, atLeast: 1)
        let sequenceBefore = journalBefore.map(\.sequence).max() ?? 0

        let (store2, engine2) = try env.relaunched()
        defer { store2.close() }
        let collector = ProgressCollector()
        let result = try await withTimeout(seconds: 30) {
            try await engine2.resume(
                id: id, progress: { collector.append($0) }
            )
        }
        #expect(result.sha256Hex == fixture.sha256())
        #expect(result.byteCount == total)
        #expect(try directoryContents(env.destination) == ["file"])
        #expect(try store2.download(id: id)?.state == .completed)

        // Progress started at (or above) the recorded position and
        // never rewound.
        let updates = collector.updates
        #expect((updates.first?.bytesReceived ?? 0) >= recorded)
        for (previous, next) in zip(updates, updates.dropFirst()) {
            #expect(next.bytesReceived >= previous.bytesReceived)
        }
        #expect(updates.last?.bytesReceived == total)

        // Resume fetched only missing sub-ranges: at least one
        // range GET started strictly inside its segment, or the
        // total range bytes requested were less than the file.
        let journalAfter = await resumableJournalEntries(
            server, atLeast: journalBefore.count + 1
        )
        let resumeRangeGets = journalAfter.filter {
            $0.sequence > sequenceBefore && $0.method == "GET" && $0.range != nil
        }
        #expect(!resumeRangeGets.isEmpty)
        let segmentStarts: Set<Int64> = [0, 4_194_304, 8_388_608, 12_582_912]
        let startsInsideSegment = resumeRangeGets.contains {
            guard let start = rangeStart($0.range) else { return false }
            return !segmentStarts.contains(start)
        }
        let resumedBytes = resumeRangeGets.reduce(Int64(0)) {
            $0 + $1.bodyBytesSubmitted
        }
        #expect(startsInsideSegment || resumedBytes < total)
        #expect(resumeRangeGets.allSatisfy { $0.statusCode == 206 })
    }

    @Test func crashRecoveryThenResume() async throws {
        let total: Int64 = 8_388_608
        let fixture = FixtureDescriptor(seed: 7, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        try await downloadExpectingPause(
            engine: env.engine, server: server,
            directory: env.destination, id: id, totalBytes: total
        )

        // Simulate a crash: the record is left `downloading`, as
        // if the process died mid-transfer.
        var crashed = try #require(try env.store.download(id: id))
        crashed.state = .downloading
        try env.store.updateDownload(crashed)

        let (store2, engine2) = try env.relaunched()
        defer { store2.close() }
        let recovered = try engine2.recoverInterrupted()
        #expect(recovered.map(\.id) == [id])
        #expect(try store2.download(id: id)?.state == .paused)

        let result = try await withTimeout(seconds: 30) {
            try await engine2.resume(id: id)
        }
        #expect(result.sha256Hex == fixture.sha256())
        #expect(try store2.download(id: id)?.state == .completed)
    }

    @Test func versionSwitchWhilePausedRestartsClean() async throws {
        // HEAD + 4 segment GETs = 5 requests of v1; everything
        // after serves v2. Resume revalidation sees a new ETag and
        // must restart from scratch: final file is exactly v2,
        // never a v1/v2 mix. (If pause raced a segment GET, the
        // If-Range rejection path also lands on exact v2.)
        let total: Int64 = 8_388_608
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .versionSwitch(afterRequests: 5)
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        try await downloadExpectingPause(
            engine: env.engine, server: server,
            directory: env.destination, id: id, totalBytes: total
        )
        #expect(try env.store.download(id: id)?.state == .paused)

        let result = try await withTimeout(seconds: 30) {
            try await env.engine.resume(id: id)
        }
        let v2 = FixtureDescriptor(seed: 42, version: 2, size: total)
        #expect(result.sha256Hex == v2.sha256())
        #expect(result.sha256Hex != fixture.sha256())
        #expect(try directoryContents(env.destination) == ["file"])
        #expect(try env.store.download(id: id)?.state == .completed)
    }

    @Test func sizeSwitchWhilePausedRestartsClean() async throws {
        let total: Int64 = 8_388_608
        let newTotal: Int64 = 4_194_304
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .sizeSwitch(afterRequests: 5, newSize: newTotal)
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        try await downloadExpectingPause(
            engine: env.engine, server: server,
            directory: env.destination, id: id, totalBytes: total
        )

        let result = try await withTimeout(seconds: 30) {
            try await env.engine.resume(id: id)
        }
        let resized = FixtureDescriptor(seed: 42, version: 1, size: newTotal)
        #expect(result.byteCount == newTotal)
        #expect(result.sha256Hex == resized.sha256())
        #expect(try env.store.download(id: id)?.totalBytes == newTotal)
        #expect(try env.store.download(id: id)?.state == .completed)
    }

    @Test func cancelPausedDeletesPartialAndBlocksResume() async throws {
        let total: Int64 = 8_388_608
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        try await downloadExpectingPause(
            engine: env.engine, server: server,
            directory: env.destination, id: id, totalBytes: total
        )
        #expect(try directoryContents(env.destination).count == 1)

        try env.engine.cancel(id: id)
        #expect(try env.store.download(id: id)?.state == .cancelled)
        try expectDirectoryEmpty(env.destination)

        do {
            _ = try await env.engine.resume(id: id)
            Issue.record("cancelled download must not resume")
        } catch let error as DownloadError {
            guard case .invalidState = error else {
                Issue.record("expected invalidState, got \(error)")
                return
            }
        }
    }

    @Test func resumeCompletedAndUnknownFail() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        _ = try await withTimeout {
            try await env.engine.download(
                id: id,
                url: server.url(forPath: "/file"),
                toDirectory: env.destination,
                segments: 4
            )
        }
        do {
            _ = try await env.engine.resume(id: id)
            Issue.record("completed download must not resume")
        } catch let error as DownloadError {
            guard case .invalidState = error else {
                Issue.record("expected invalidState, got \(error)")
                return
            }
        }
        do {
            _ = try await env.engine.resume(id: UUID())
            Issue.record("unknown download must not resume")
        } catch let error as DownloadError {
            guard case .downloadNotFound = error else {
                Issue.record("expected downloadNotFound, got \(error)")
                return
            }
        }
    }

    @Test func checksumMismatchFailsHard() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 262_144)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        let wrong = String(repeating: "0", count: 64)
        do {
            _ = try await withTimeout {
                try await env.engine.download(
                    id: id,
                    url: server.url(forPath: "/file"),
                    toDirectory: env.destination,
                    segments: 4,
                    expectedSHA256: wrong
                )
            }
            Issue.record("checksum mismatch must not succeed")
        } catch let error as DownloadError {
            #expect(error == .checksumMismatch(
                expected: wrong, actual: fixture.sha256()
            ))
        }
        #expect(try env.store.download(id: id)?.state == .failed)
        try expectDirectoryEmpty(env.destination)
    }

    @Test func wrongRangeFailsHardAndDeletesPartial() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 262_144)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .wrongRangeStart
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        do {
            _ = try await withTimeout {
                try await env.engine.download(
                    id: id,
                    url: server.url(forPath: "/file"),
                    toDirectory: env.destination,
                    segments: 4
                )
            }
            Issue.record("wrong Content-Range must not succeed")
        } catch let error as DownloadError {
            guard case .invalidResponse = error else {
                Issue.record("expected invalidResponse, got \(error)")
                return
            }
        }
        #expect(try env.store.download(id: id)?.state == .failed)
        try expectDirectoryEmpty(env.destination)
    }

    @Test func truncatedSegmentsLeaveResumablePaused() async throws {
        // Every range response truncates: segment retries exhaust,
        // and the download is left paused/recoverable with its
        // partial kept — not failed, not silently completed.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 262_144)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .truncatedPartial(afterBytes: 1024)
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        do {
            _ = try await withTimeout {
                try await env.engine.download(
                    id: id,
                    url: server.url(forPath: "/file"),
                    toDirectory: env.destination,
                    segments: 2
                )
            }
            Issue.record("truncated download must not succeed")
        } catch let error as DownloadError {
            guard case .truncated = error else {
                Issue.record("expected truncated, got \(error)")
                return
            }
        }
        let record = try env.store.download(id: id)
        #expect(record?.state == .paused)
        #expect(record?.errorDescription != nil)
        let contents = try directoryContents(env.destination)
        #expect(contents.count == 1)
        #expect(contents.first?.contains("fluxora-partial") == true)
    }

    @Test func unknownLengthSequentialRecorded() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .unknownLength
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        let result = try await withTimeout {
            try await env.engine.download(
                id: id,
                url: server.url(forPath: "/file"),
                toDirectory: env.destination,
                segments: 4
            )
        }
        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == fixture.sha256())
        let record = try env.store.download(id: id)
        #expect(record?.state == .completed)
        #expect(record?.totalBytes == 65_536)
        #expect(try env.store.segments(downloadID: id).isEmpty)
    }

    @Test func pauseSequentialUnsupportedPauses() async throws {
        // Unknown-length = sequential = not resumable from
        // progress. BUG-03: pausing discards the partial
        // but leaves the record paused (Resume restarts),
        // instead of cancelling it terminally.
        let total: Int64 = 16_777_216
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .unknownLength
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        let handle = DownloadHandle()
        do {
            _ = try await withTimeout(seconds: 30) {
                try await env.engine.download(
                    id: id,
                    url: server.url(forPath: "/file"),
                    toDirectory: env.destination,
                    segments: 4,
                    handle: handle,
                    progress: { _ in handle.pause() }
                )
            }
            Issue.record("pause-unsupported download must not complete")
        } catch let error as DownloadError {
            guard case .pauseUnsupported = error else {
                Issue.record("expected pauseUnsupported, got \(error)")
                return
            }
        }
        let paused = try env.store.download(id: id)
        #expect(paused?.state == .paused)
        #expect(paused?.errorDescription?
            .contains("Resume restarts") == true)
        try expectDirectoryEmpty(env.destination)
        // Resume restarts fresh under the same record.
        let result = try await withTimeout(seconds: 30) {
            try await env.engine.resume(id: id)
        }
        #expect(result.sha256Hex == fixture.sha256())
        #expect(try env.store.download(id: id)?.state
            == .completed)
    }

    @Test func rangeIgnoredSequentialFallbackRecorded() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 262_144)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .rangeAdvertisedButIgnored
            ),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        let result = try await withTimeout {
            try await env.engine.download(
                id: id,
                url: server.url(forPath: "/file"),
                toDirectory: env.destination,
                segments: 4,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(try env.store.download(id: id)?.state == .completed)
        #expect(try directoryContents(env.destination) == ["file"])
    }

    @Test func singleSegmentPlanIsResumable() async throws {
        // --segments 1 with known size + ranges plans one segment,
        // which still pauses/resumes.
        let total: Int64 = 8_388_608
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        try await downloadExpectingPause(
            engine: env.engine, server: server,
            directory: env.destination, id: id,
            segments: 1, totalBytes: total
        )
        #expect(try env.store.segments(downloadID: id).count == 1)
        let recorded = try env.store.recordedProgress(downloadID: id)
        #expect(recorded > 0 && recorded < total)

        let result = try await withTimeout(seconds: 30) {
            try await env.engine.resume(id: id)
        }
        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == fixture.sha256())
    }

    @Test func listResolveAndRemove() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        let result = try await withTimeout {
            try await env.engine.download(
                id: id,
                url: server.url(forPath: "/file"),
                toDirectory: env.destination,
                segments: 4
            )
        }
        #expect(try env.engine.list().map(\.id) == [id])
        let resolved = try env.engine.resolve(
            idOrPrefix: String(id.uuidString.prefix(8))
        )
        #expect(resolved.id == id)

        // Remove deletes the record, keeps the completed file.
        try env.engine.remove(id: id)
        #expect(try env.engine.list().isEmpty)
        #expect(FileManager.default.fileExists(atPath: result.fileURL.path))

        do {
            _ = try env.engine.resolve(idOrPrefix: "deadbeef")
            Issue.record("unknown prefix must not resolve")
        } catch let error as DownloadError {
            guard case .downloadNotFound = error else {
                Issue.record("expected downloadNotFound, got \(error)")
                return
            }
        }
    }

    @Test func removePausedRefused() async throws {
        let total: Int64 = 8_388_608
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: total)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let env = try makeEnvironment()
        defer { env.cleanup() }

        let id = UUID()
        try await downloadExpectingPause(
            engine: env.engine, server: server,
            directory: env.destination, id: id, totalBytes: total
        )
        do {
            try env.engine.remove(id: id)
            Issue.record("paused download must not be removable")
        } catch let error as DownloadError {
            guard case .invalidState = error else {
                Issue.record("expected invalidState, got \(error)")
                return
            }
        }
        // Still there, still resumable after cancel-then-remove.
        try env.engine.cancel(id: id)
        try env.engine.remove(id: id)
        #expect(try env.engine.list().isEmpty)
        try expectDirectoryEmpty(env.destination)
    }
}
