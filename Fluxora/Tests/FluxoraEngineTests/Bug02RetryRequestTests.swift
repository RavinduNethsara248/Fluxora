import FluxoraEngine
import FluxoraHTTPFixtureSupport
import FluxoraStore
import Foundation
import Testing

// BUG-02 regression tests: manual Retry must preserve the
// caller-supplied expected SHA-256. The UI previously rebuilt
// the request without it, so a checksummed download retried
// from the app completed unverified.

@Suite("BUG-02 retry preserves checksum")
struct Bug02RetryRequestTests {
    @Test func mappingPreservesIntegrityFields() {
        let digest = String(repeating: "a", count: 64)
        let record = DownloadRecord(
            url: "https://example.com/file.bin",
            filename: "file.bin",
            destinationDirectory: "/tmp/downloads",
            state: .failed,
            segmentsUsed: 4,
            expectedSHA256: digest,
            priority: 7
        )
        let request = RetryRequest(record: record)
        #expect(request.urlString == record.url)
        #expect(request.destinationDirectory.path
            == "/tmp/downloads")
        #expect(request.priority == 7)
        #expect(request.segments == 4)
        #expect(request.expectedSHA256 == digest)
    }

    @Test func adaptiveSentinelMapsToNilSegments() {
        let record = DownloadRecord(
            url: "https://example.com/file.bin",
            filename: "file.bin",
            destinationDirectory: "/tmp/downloads",
            state: .failed,
            segmentsUsed: 0,
            expectedSHA256: nil
        )
        let request = RetryRequest(record: record)
        #expect(request.segments == nil)
        #expect(request.expectedSHA256 == nil)
    }

    /// End to end through the queue, using exactly the
    /// RetryRequest fields the app forwards: a retry of a
    /// checksummed job must reject mismatching content a
    /// second time and leave no final file.
    @Test func retryWithWrongDigestFailsAgain() async throws {
        let fixture = FixtureDescriptor(
            seed: 42, version: 1, size: 65_536
        )
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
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
        let queue = DownloadQueue(
            engine: engine, maxConcurrent: 1, maxRetries: 0
        )
        let wrong = String(repeating: "0", count: 64)

        let originalID = try await queue.enqueue(
            url: server.url(forPath: "/file"),
            toDirectory: destination,
            segments: 2,
            expectedSHA256: wrong
        )
        await queue.start()
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        let original = try #require(
            try store.download(id: originalID)
        )
        #expect(original.state == .failed)
        #expect(!((try directoryContents(destination))
            .contains("file")))

        // Manual retry, as the app constructs it.
        let request = RetryRequest(record: original)
        #expect(request.expectedSHA256 == wrong)
        let retryID = try await queue.enqueue(
            url: try #require(URL(string: request.urlString)),
            toDirectory: request.destinationDirectory,
            segments: request.segments,
            expectedSHA256: request.expectedSHA256,
            priority: request.priority
        )
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        let retried = try #require(
            try store.download(id: retryID)
        )
        #expect(retried.state == .failed)
        #expect(retried.expectedSHA256 == wrong)
        #expect(retried.errorDescription?
            .contains("SHA-256 mismatch") == true)
        #expect(!((try directoryContents(destination))
            .contains("file")))

        // And a retry carrying the correct digest
        // completes verified, final file present.
        var corrected = original
        corrected.expectedSHA256 = fixture.sha256()
        let correctedRequest = RetryRequest(record: corrected)
        let correctedID = try await queue.enqueue(
            url: try #require(
                URL(string: correctedRequest.urlString)
            ),
            toDirectory: correctedRequest.destinationDirectory,
            segments: correctedRequest.segments,
            expectedSHA256: correctedRequest.expectedSHA256,
            priority: correctedRequest.priority
        )
        try await withTimeout(seconds: 30) {
            await queue.waitUntilIdle()
        }
        let completed = try #require(
            try store.download(id: correctedID)
        )
        #expect(completed.state == .completed)
        #expect(completed.sha256Hex == fixture.sha256())
        #expect((try directoryContents(destination))
            .contains("file"))
    }
}
