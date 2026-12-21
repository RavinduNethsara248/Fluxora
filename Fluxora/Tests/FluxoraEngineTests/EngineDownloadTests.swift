import FluxoraEngine
import FluxoraHTTPFixtureSupport
import Foundation
import Testing

// Phase 3 engine tests: every download runs against the Phase 2
// loopback fixture server. No external network. Each test uses its
// own temporary directory and is bounded by a timeout wrapper.

struct TestTimeoutError: Error {}

/// Runs an async operation with a hard timeout so a wedged download
/// fails the test instead of hanging the suite.
func withTimeout<T: Sendable>(
    seconds: Double = 60,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw TestTimeoutError()
        }
        guard let result = try await group.next() else {
            throw TestTimeoutError()
        }
        group.cancelAll()
        return result
    }
}

func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("fluxora-engine-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func directoryContents(_ directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
}

/// Asserts the directory contains no final file and no partial file.
func expectDirectoryEmpty(_ directory: URL) throws {
    let contents = try directoryContents(directory)
    #expect(contents.isEmpty, "expected empty directory, found \(contents)")
}

/// Thread-safe progress collector.
final class ProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [DownloadProgressUpdate] = []
    func append(_ update: DownloadProgressUpdate) {
        lock.lock()
        storage.append(update)
        lock.unlock()
    }
    var updates: [DownloadProgressUpdate] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

@Suite("Sequential download engine")
struct EngineDownloadTests {
    let engine = SequentialDownloadEngine()

    private func download(
        server: HTTPFixtureServer,
        path: String = "/file",
        directory: URL,
        expectedSHA256: String? = nil,
        handle: DownloadHandle = DownloadHandle(),
        progress: (@Sendable (DownloadProgressUpdate) -> Void)? = nil
    ) async throws -> DownloadResult {
        let url = server.url(forPath: path)
        let engine = self.engine
        return try await withTimeout {
            try await engine.download(
                url: url,
                toDirectory: directory,
                expectedSHA256: expectedSHA256,
                handle: handle,
                progress: progress
            )
        }
    }

    @Test func smallFileExactBytesAndSHA() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, directory: directory)

        #expect(result.byteCount == 1024)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(result.filename == "file")
        let data = try Data(contentsOf: result.fileURL)
        #expect(data == fixture.chunk(offset: 0, count: 1024))
        #expect(try directoryContents(directory) == ["file"])
    }

    @Test func largeFileExactSHA() async throws {
        let fixture = FixtureDescriptor(seed: 7, version: 3, size: 5_000_000)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/big.bin", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(
            server: server, path: "/big.bin", directory: directory,
            expectedSHA256: fixture.sha256()
        )

        #expect(result.byteCount == 5_000_000)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(result.filename == "big.bin")
        let attributes = try FileManager.default.attributesOfItem(atPath: result.fileURL.path)
        #expect((attributes[.size] as? NSNumber)?.int64Value == 5_000_000)
    }

    @Test func zeroByteFile() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 0)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/empty", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, path: "/empty", directory: directory)

        #expect(result.byteCount == 0)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(try Data(contentsOf: result.fileURL).isEmpty)
    }

    @Test func unknownLengthCloseDelimited() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 4096)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .unknownLength),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, directory: directory)

        #expect(result.byteCount == 4096)
        #expect(result.sha256Hex == fixture.sha256())
    }

    @Test func chunkedTransfer() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 4096)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .chunked),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, directory: directory)

        #expect(result.byteCount == 4096)
        #expect(result.sha256Hex == fixture.sha256())
    }

    @Test func unicodeFilenameFromContentDisposition() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 64)
        var scenario = FixtureScenario(path: "/file", fixture: fixture)
        scenario.filename = "résumé-文件.zip"
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, directory: directory)

        #expect(result.filename == "résumé-文件.zip")
        #expect(FileManager.default.fileExists(atPath: result.fileURL.path))
    }

    @Test func sinhalaFilenameFromContentDisposition() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 64)
        var scenario = FixtureScenario(path: "/file", fixture: fixture)
        scenario.filename = "අලුත්-ගොනුව.zip"
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, directory: directory)

        #expect(result.filename == "අලුත්-ගොනුව.zip")
        #expect(FileManager.default.fileExists(atPath: result.fileURL.path))
    }

    @Test func redirectChainToFinal() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/a", fixture: fixture, behavior: .redirect(status: 302, toPath: "/b")),
            FixtureScenario(path: "/b", fixture: fixture, behavior: .redirect(status: 307, toPath: "/final.bin")),
            FixtureScenario(path: "/final.bin", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, path: "/a", directory: directory)

        #expect(result.byteCount == 1024)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(result.finalURL.path == "/final.bin")
        #expect(result.filename == "final.bin")
    }

    @Test func httpErrorStatusesFailWithNoFinalFile() async throws {
        for status in [404, 500, 429] {
            let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1024)
            let behavior: FixtureScenario.Behavior = status == 429
                ? .rateLimited(retryAfter: FixtureScenario.RetryAfter(seconds: 30))
                : .httpError(status)
            let server = try HTTPFixtureServer(scenarios: [
                FixtureScenario(path: "/file", fixture: fixture, behavior: behavior),
            ])
            let directory = try makeTempDirectory()
            defer {
                server.stop()
                try? FileManager.default.removeItem(at: directory)
            }

            do {
                _ = try await download(server: server, directory: directory)
                Issue.record("HTTP \(status) must not succeed")
            } catch let error as DownloadError {
                #expect(error == .httpStatus(status))
            }
            try expectDirectoryEmpty(directory)
        }
    }

    @Test func disconnectTruncatedFailsWithNoFinalFile() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .disconnect(afterBytes: 512)),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        do {
            _ = try await download(server: server, directory: directory)
            Issue.record("truncated download must not succeed")
        } catch let error as DownloadError {
            // Exact received count is transport-dependent (URLSession
            // may discard buffered bytes when the connection drops);
            // the invariant is a truncated error with the declared
            // expectation and fewer bytes received.
            if case .truncated(let expected, let received) = error {
                #expect(expected == 1024)
                #expect(received < 1024)
            } else {
                Issue.record("expected truncated error, got \(error)")
            }
        }
        try expectDirectoryEmpty(directory)
    }

    @Test func declaredLengthGreaterFailsWithNoFinalFile() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .declaredLengthGreater(extraBytes: 1024)
            ),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        do {
            _ = try await download(server: server, directory: directory)
            Issue.record("declared-length-greater download must not succeed")
        } catch let error as DownloadError {
            if case .truncated(let expected, let received) = error {
                #expect(expected == 2048)
                #expect(received < 2048)
            } else {
                Issue.record("expected truncated error, got \(error)")
            }
        }
        try expectDirectoryEmpty(directory)
    }

    @Test func checksumMatchSucceeds() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 2048)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(
            server: server, directory: directory,
            expectedSHA256: fixture.sha256().uppercased()
        )
        #expect(result.sha256Hex == fixture.sha256())
    }

    @Test func checksumMismatchFailsWithNoFinalFile() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 2048)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let wrong = String(repeating: "0", count: 64)
        do {
            _ = try await download(
                server: server, directory: directory, expectedSHA256: wrong
            )
            Issue.record("checksum mismatch must not succeed")
        } catch let error as DownloadError {
            #expect(error == .checksumMismatch(expected: wrong, actual: fixture.sha256()))
        }
        try expectDirectoryEmpty(directory)
    }

    @Test func cancellationMidStreamLeavesNoFile() async throws {
        // 200 chunks x 256 B, 20 ms apart: ~4 s if left to finish.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 51_200)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .streaming(chunkSize: 256, delayMS: 20, disconnectAfterBytes: nil)
            ),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let handle = DownloadHandle()
        let collector = ProgressCollector()
        let engine = self.engine
        let url = server.url(forPath: "/file")
        let task = Task {
            try await engine.download(
                url: url,
                toDirectory: directory,
                handle: handle,
                progress: { collector.append($0) }
            )
        }
        // Wait until bytes are actually flowing, then cancel.
        for _ in 0..<100 where collector.updates.isEmpty {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(!collector.updates.isEmpty)
        handle.cancel()

        do {
            _ = try await withTimeout(seconds: 10) { try await task.value }
            Issue.record("cancelled download must not succeed")
        } catch let error as DownloadError {
            #expect(error == .cancelled)
        }
        try expectDirectoryEmpty(directory)
    }

    @Test func destinationCollisionNeverOverwrites() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1024)
        var scenario = FixtureScenario(path: "/file", fixture: fixture)
        scenario.filename = "report.zip"
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let existing = directory.appendingPathComponent("report.zip")
        try Data("original".utf8).write(to: existing)
        let existingOne = directory.appendingPathComponent("report (1).zip")
        try Data("also original".utf8).write(to: existingOne)

        let result = try await download(server: server, directory: directory)

        #expect(result.filename == "report (2).zip")
        #expect(try Data(contentsOf: existing) == Data("original".utf8))
        #expect(try Data(contentsOf: existingOne) == Data("also original".utf8))
        #expect(result.sha256Hex == fixture.sha256())
    }

    @Test func progressMonotonicAndFinalEqualsSize() async throws {
        // Streamed slowly enough to produce several progress updates.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 25_600)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .streaming(chunkSize: 1024, delayMS: 15, disconnectAfterBytes: nil)
            ),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let collector = ProgressCollector()
        let result = try await download(
            server: server, directory: directory,
            progress: { collector.append($0) }
        )

        let updates = collector.updates
        #expect(!updates.isEmpty)
        for (previous, next) in zip(updates, updates.dropFirst()) {
            #expect(next.bytesReceived >= previous.bytesReceived)
        }
        #expect(updates.last?.bytesReceived == 25_600)
        #expect(updates.last?.totalBytes == 25_600)
        #expect(result.byteCount == 25_600)
    }

    @Test func headUnsupportedStillDownloads() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .headUnsupported),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, directory: directory)

        #expect(result.byteCount == 1024)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(result.metadata.headSucceeded == false)
    }

    @Test func inspectMetadataFromHead() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }

        let metadata = try await withTimeout {
            try await self.engine.inspect(url: server.url(forPath: "/file"))
        }
        #expect(metadata.headSucceeded)
        #expect(metadata.headStatus == 200)
        #expect(metadata.contentLength == 1024)
        #expect(metadata.etag != nil)
        #expect(metadata.acceptsRanges)
    }

    @Test func destinationDirectoryCreatedIfMissing() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 128)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let parent = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appendingPathComponent("nested/downloads", isDirectory: true)

        let result = try await download(server: server, directory: directory)

        #expect(result.byteCount == 128)
        #expect(FileManager.default.fileExists(atPath: result.fileURL.path))
    }
}
