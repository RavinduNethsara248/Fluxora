import FluxoraEngine
import FluxoraHTTPFixtureSupport
import FluxoraStore
import Foundation
import Testing

// BUG-03 regression test: pausing an active sequential
// (weak-ETag) download through the queue leaves the record
// paused — not cancelled — capability is reported while
// active, and Resume completes under the same ID.

@Suite("BUG-03 non-resumable pause")
struct Bug03NonResumablePauseTests {
    @Test func queuePauseWeakETagPausesAndResumes()
        async throws
    {
        let fixture = FixtureDescriptor(
            seed: 42, version: 1, size: 262_144
        )
        var scenario = FixtureScenario(
            path: "/file",
            fixture: fixture,
            behavior: .stall(
                afterBytes: 65_536, delayMS: 3_000
            )
        )
        scenario.weakETag = "W/\"weak-1\""
        let server = try HTTPFixtureServer(
            scenarios: [scenario]
        )
        defer { server.stop() }
        let destination = try makeTempDirectory()
        let dbDirectory = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(
                at: destination
            )
            try? FileManager.default.removeItem(
                at: dbDirectory
            )
        }
        let store = try DownloadStore(
            url: dbDirectory
                .appendingPathComponent("fluxora.sqlite3")
        )
        defer { store.close() }
        let engine = ResumableDownloadEngine(
            store: store, minSegmentBytes: 1024
        )
        let queue = DownloadQueue(
            engine: engine, maxConcurrent: 1, maxRetries: 0
        )
        let id = try await queue.enqueue(
            url: server.url(forPath: "/file"),
            toDirectory: destination,
            segments: 4,
            expectedSHA256: fixture.sha256()
        )
        await queue.start()

        // Wait until the sequential transfer is active
        // and capability is visible, then pause.
        var discards = false
        for _ in 0..<250 {
            if await queue.pauseWouldDiscardProgress(id: id) {
                discards = true
                break
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(discards)
        #expect(await queue.pauseAllWouldDiscardProgress())
        try await queue.pause(id: id)
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        let paused = try #require(try store.download(id: id))
        #expect(paused.state == .paused)
        #expect(paused.errorDescription?
            .contains("Resume restarts") == true)
        #expect(!((try directoryContents(destination))
            .contains("file")))

        try await queue.resume(id: id)
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        let completed = try #require(
            try store.download(id: id)
        )
        #expect(completed.state == .completed)
        #expect(completed.sha256Hex == fixture.sha256())
        #expect((try directoryContents(destination))
            .contains("file"))
    }
}
