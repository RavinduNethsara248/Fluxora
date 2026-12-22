import FluxoraHTTPFixtureSupport
import FluxoraStore
import Foundation
import Testing
@testable import FluxoraEngine

// BUG-05 regression tests: a final flush failure must not be
// treated as segment completion, in either segment engine's
// shared decision or the resumable engine end to end.

@Suite("BUG-05 flush failure")
struct Bug05FlushFailureTests {
    @Test func benignCompletionDecisionMatrix() {
        #expect(partCompletionIsBenign(.network("dropped")))
        #expect(partCompletionIsBenign(
            .truncated(expected: 100, received: 100)
        ))
        #expect(!partCompletionIsBenign(.filesystem("flush")))
        #expect(!partCompletionIsBenign(
            .insufficientSpace(required: 100, available: 0)
        ))
        #expect(!partCompletionIsBenign(
            .unexpectedSize(expected: 100, received: 101)
        ))
        #expect(!partCompletionIsBenign(
            .invalidResponse("wrong range")
        ))
        #expect(!partCompletionIsBenign(.paused))
        #expect(!partCompletionIsBenign(.cancelled))
        #expect(!partCompletionIsBenign(.httpStatus(500)))
    }

    @Test func finalFlushFailurePausesWithoutFinalFile() async throws {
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
        var engine = ResumableDownloadEngine(
            store: store, minSegmentBytes: 1024
        )
        engine.fileSynchronizer = { _ in
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(ENOSPC)
            )
        }
        let id = UUID()
        await #expect(throws: DownloadError.self) {
            _ = try await engine.download(
                id: id,
                url: server.url(forPath: "/file"),
                toDirectory: destination,
                segments: 1,
                expectedSHA256: fixture.sha256()
            )
        }
        let record = try store.download(id: id)
        #expect(record?.state == .paused)
        let segments = try store.segments(downloadID: id)
        #expect(segments.allSatisfy { $0.completedBytes == 0 })
        let contents = try directoryContents(destination)
        #expect(!contents.contains("file"))
        #expect(contents.count == 1)

        // Clearing the fault lets resume complete exactly.
        engine.fileSynchronizer = { try $0.synchronize() }
        let result = try await engine.resume(id: id)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(try store.download(id: id)?.state == .completed)
    }
}
