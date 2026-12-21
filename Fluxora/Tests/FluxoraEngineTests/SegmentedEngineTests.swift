import FluxoraEngine
import FluxoraHTTPFixtureSupport
import Foundation
import Testing

// Phase 4 segmented engine tests: every download runs against the
// Phase 2 loopback fixture server. No external network. Helpers
// (withTimeout, makeTempDirectory, expectDirectoryEmpty,
// directoryContents, ProgressCollector) are shared with
// EngineDownloadTests.swift in this target.
//
// Ordinal reminder: the HEAD probe is request 1 for a path, segment
// GETs follow concurrently (their relative order is not
// deterministic), and a sequential fallback adds its own HEAD + GET.
// Phase 14: when HEAD fails, one ranged GET probe (bytes=0-0)
// follows before segment GETs; stealing (minStealBytes default
// 1 MiB) does not engage at these test sizes, so journal ranges
// are still exactly the static plan's.

@Suite("Segmented download engine")
struct SegmentedEngineTests {
    /// Small minimum so test files segment without megabytes of data.
    let engine = SegmentedDownloadEngine(minSegmentBytes: 1024)

    private func download(
        server: HTTPFixtureServer,
        path: String = "/file",
        directory: URL,
        segments: Int = 4,
        expectedSHA256: String? = nil,
        handle: DownloadHandle = DownloadHandle(),
        progress: (@Sendable (DownloadProgressUpdate) -> Void)? = nil,
        engine overrideEngine: SegmentedDownloadEngine? = nil
    ) async throws -> DownloadResult {
        let url = server.url(forPath: path)
        let engine = overrideEngine ?? self.engine
        return try await withTimeout {
            try await engine.download(
                url: url,
                toDirectory: directory,
                segments: segments,
                expectedSHA256: expectedSHA256,
                handle: handle,
                progress: progress
            )
        }
    }

    /// Journal entries are recorded server-side just after the body
    /// is written; poll briefly so assertions never race the record.
    private func journalEntries(
        _ server: HTTPFixtureServer,
        atLeast count: Int
    ) async -> [JournalEntry] {
        for _ in 0..<200 where server.journal.all.count < count {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return server.journal.all
    }

    @Test func fourSegmentsExactBytesAndJournal() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1_048_576)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(
            server: server, directory: directory, segments: 4,
            expectedSHA256: fixture.sha256()
        )

        #expect(result.segmentsUsed == 4)
        #expect(result.byteCount == 1_048_576)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(try directoryContents(directory) == ["file"])

        let entries = await journalEntries(server, atLeast: 5)
        let rangeGets = entries.filter { $0.method == "GET" && $0.range != nil }
        #expect(rangeGets.count == 4)
        #expect(Set(rangeGets.compactMap(\.range)) == [
            "bytes=0-262143", "bytes=262144-524287",
            "bytes=524288-786431", "bytes=786432-1048575",
        ])
        #expect(rangeGets.allSatisfy { $0.statusCode == 206 })
        // Strong ETag from HEAD is sent back as If-Range.
        #expect(rangeGets.allSatisfy { $0.ifRange != nil })
        #expect(entries.filter { $0.method == "HEAD" }.count == 1)
    }

    @Test func segmentsOneIsSequential() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(
            server: server, directory: directory, segments: 1
        )

        #expect(result.segmentsUsed == 1)
        if result.sha256Hex != fixture.sha256() {
            Issue.record(
                "sha mismatch: got \(result.sha256Hex) byteCount \(result.byteCount) expected \(fixture.sha256())"
            )
        }
        #expect(result.sha256Hex == fixture.sha256())
        let entries = await journalEntries(server, atLeast: 2)
        #expect(entries.allSatisfy { $0.range == nil })
    }

    @Test func smallFileBelowMinimumFallsBack() async throws {
        // Default minimum is 1 MiB per segment; a 4 KiB file with
        // 4 requested segments must download sequentially.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 4096)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(
            server: server, directory: directory, segments: 4,
            engine: SegmentedDownloadEngine()
        )

        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == fixture.sha256())
    }

    @Test func rangeNotAdvertisedFallsBack() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .rangeIgnored),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, directory: directory)

        #expect(result.segmentsUsed == 1)
        if result.sha256Hex != fixture.sha256() {
            Issue.record(
                "sha mismatch: got \(result.sha256Hex) byteCount \(result.byteCount) expected \(fixture.sha256())"
            )
        }
        #expect(result.sha256Hex == fixture.sha256())
        let entries = await journalEntries(server, atLeast: 2)
        #expect(entries.allSatisfy { $0.range == nil })
    }

    @Test func rangeAdvertisedButIgnoredFallsBackUncorrupted() async throws {
        // HEAD advertises ranges; segment GETs answer 200 full body.
        // The engine must never write that body at an offset: it
        // aborts, deletes the partial, and re-downloads sequentially.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .rangeAdvertisedButIgnored
            ),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(
            server: server, directory: directory, segments: 4,
            expectedSHA256: fixture.sha256()
        )

        #expect(result.segmentsUsed == 1)
        #expect(result.byteCount == 65_536)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(try Data(contentsOf: result.fileURL)
            == fixture.chunk(offset: 0, count: 65_536))
        #expect(try directoryContents(directory) == ["file"])

        let entries = await journalEntries(server, atLeast: 3)
        let rangeGets = entries.filter { $0.method == "GET" && $0.range != nil }
        #expect(!rangeGets.isEmpty)
        #expect(rangeGets.allSatisfy { $0.statusCode == 200 })
    }

    @Test func wrongContentRangeFailsWithoutFallback() async throws {
        // A server lying about ranges fails hard: no fallback, no file.
        let behaviors: [FixtureScenario.Behavior] = [
            .wrongRangeStart, .wrongRangeEnd,
            .wrongTotalSize, .partialMissingContentRange,
        ]
        for behavior in behaviors {
            let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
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
                Issue.record("\(behavior) must not succeed")
            } catch let error as DownloadError {
                if case .invalidResponse = error {
                    // expected
                } else {
                    Issue.record("\(behavior): expected invalidResponse, got \(error)")
                }
            }
            try expectDirectoryEmpty(directory)
        }
    }

    @Test func versionSwitchFallsBackToNewVersion() async throws {
        // HEAD (ordinal 1) sees v1; every segment GET (ordinal > 1)
        // sees v2, so If-Range with the v1 ETag is rejected with
        // 200. The engine must abort and fetch v2 whole via the
        // sequential fallback — never a v1/v2 mix. afterRequests: 1
        // makes this deterministic regardless of segment order.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let switched = FixtureDescriptor(seed: 42, version: 2, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .versionSwitch(afterRequests: 1)
            ),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(
            server: server, directory: directory, segments: 4,
            expectedSHA256: switched.sha256()
        )

        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == switched.sha256())
        #expect(result.sha256Hex != fixture.sha256())
    }

    @Test func truncatedSegmentsRetryThenFail() async throws {
        // Every range response truncates at 100 bytes. Segments
        // retry (2 additional attempts) and then fail; no file.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 8192)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .truncatedPartial(afterBytes: 100)
            ),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        do {
            _ = try await download(
                server: server, directory: directory, segments: 2
            )
            Issue.record("truncated segments must not succeed")
        } catch let error as DownloadError {
            if case .truncated(let expected, let received) = error {
                // Phase 14: retries resume from bytes already
                // written, so the final attempt's expected length
                // is the segment remainder, not the full segment.
                #expect(expected <= 4096)
                #expect(received < expected)
            } else {
                Issue.record("expected truncated, got \(error)")
            }
        }
        try expectDirectoryEmpty(directory)

        // Retries actually happened: more range GETs than segments.
        let entries = await journalEntries(server, atLeast: 4)
        let rangeGets = entries.filter { $0.method == "GET" && $0.range != nil }
        #expect(rangeGets.count >= 3)
        #expect(rangeGets.allSatisfy { $0.statusCode == 206 })
    }

    @Test func segmentRetryRecoversFromTransient500() async throws {
        // Ordinal 1 = HEAD (200, ranges advertised). Ordinal 2 =
        // one segment GET fails 500; every later request serves
        // normally, so that segment's retry succeeds. Which segment
        // draws ordinal 2 is racy; the outcome is not.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 8192)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .statusSequence([200, 500, 200])
            ),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(
            server: server, directory: directory, segments: 2,
            expectedSHA256: fixture.sha256()
        )

        #expect(result.segmentsUsed == 2)
        #expect(result.sha256Hex == fixture.sha256())
        let entries = await journalEntries(server, atLeast: 4)
        let rangeGets = entries.filter { $0.method == "GET" && $0.range != nil }
        #expect(rangeGets.count == 3) // 2 segments + 1 retry
    }

    @Test func cancellationBeforeStart() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let handle = DownloadHandle()
        handle.cancel()
        do {
            _ = try await download(
                server: server, directory: directory, handle: handle
            )
            Issue.record("cancelled download must not succeed")
        } catch let error as DownloadError {
            #expect(error == .cancelled)
        }
        try expectDirectoryEmpty(directory)
    }

    @Test func cancellationMidSegmentedDownload() async throws {
        // 16 MiB across 4 segments; cancel from the first progress
        // callback, which fires after the first data chunk — long
        // before 16 MiB of generated fixture bytes can complete.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 16_777_216)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let handle = DownloadHandle()
        let collector = ProgressCollector()
        do {
            _ = try await download(
                server: server, directory: directory, segments: 4,
                handle: handle,
                progress: { update in
                    collector.append(update)
                    handle.cancel()
                }
            )
            Issue.record("cancelled download must not succeed")
        } catch let error as DownloadError {
            #expect(error == .cancelled)
        }
        #expect(!collector.updates.isEmpty)
        try expectDirectoryEmpty(directory)
    }

    @Test func checksumMismatchSegmentedFails() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let wrong = String(repeating: "0", count: 64)
        do {
            _ = try await download(
                server: server, directory: directory, segments: 4,
                expectedSHA256: wrong
            )
            Issue.record("checksum mismatch must not succeed")
        } catch let error as DownloadError {
            #expect(error == .checksumMismatch(
                expected: wrong, actual: fixture.sha256()
            ))
        }
        try expectDirectoryEmpty(directory)
    }

    @Test func collisionNeverOverwritesSegmented() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        var scenario = FixtureScenario(path: "/file", fixture: fixture)
        scenario.filename = "report.zip"
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let existing = directory.appendingPathComponent("report.zip")
        try Data("original".utf8).write(to: existing)

        let result = try await download(server: server, directory: directory)

        #expect(result.segmentsUsed == 4)
        #expect(result.filename == "report (1).zip")
        #expect(try Data(contentsOf: existing) == Data("original".utf8))
        #expect(result.sha256Hex == fixture.sha256())
    }

    @Test func unknownLengthAndChunkedFallBack() async throws {
        // HEAD carries no Content-Length for either behavior, so
        // there is nothing to plan segments against.
        let behaviors: [FixtureScenario.Behavior] = [.unknownLength, .chunked]
        for behavior in behaviors {
            let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
            let server = try HTTPFixtureServer(scenarios: [
                FixtureScenario(path: "/file", fixture: fixture, behavior: behavior),
            ])
            let directory = try makeTempDirectory()
            defer {
                server.stop()
                try? FileManager.default.removeItem(at: directory)
            }

            let result = try await download(server: server, directory: directory)

            #expect(result.segmentsUsed == 1)
            #expect(result.sha256Hex == fixture.sha256())
        }
    }

    // Phase 14: HEAD unsupported no longer forces sequential —
    // the ranged GET probe (bytes=0-0) discovers size/ETag/range
    // support and the download segments. (Was
    // headUnsupportedFallsBack expecting segmentsUsed == 1.)
    @Test func headUnsupportedSegmentsViaRangeProbe() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .headUnsupported),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, directory: directory)

        #expect(result.segmentsUsed == 4)
        #expect(result.sha256Hex == fixture.sha256())
        #expect(result.metadata.headSucceeded == false)
        #expect(result.metadata.probeSucceeded == true)
    }

    @Test func progressMonotonicSegmented() async throws {
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1_048_576)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let collector = ProgressCollector()
        let result = try await download(
            server: server, directory: directory, segments: 4,
            progress: { collector.append($0) }
        )

        let updates = collector.updates
        #expect(!updates.isEmpty)
        for (previous, next) in zip(updates, updates.dropFirst()) {
            #expect(next.bytesReceived >= previous.bytesReceived)
        }
        #expect(updates.allSatisfy { $0.bytesReceived <= 1_048_576 })
        #expect(updates.last?.bytesReceived == 1_048_576)
        #expect(updates.last?.totalBytes == 1_048_576)
        #expect(result.segmentsUsed == 4)
    }

    @Test func weakETagFallsBackToSequential() async throws {
        // Phase 32 (H2): a weak validator cannot prove every
        // segment belongs to the same representation, so the
        // download is one sequential stream. HEAD succeeds, so
        // no ranged probe runs either: exactly HEAD + GET, no
        // Range (and therefore no If-Range) request at all.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        var scenario = FixtureScenario(path: "/file", fixture: fixture)
        scenario.weakETag = "W/\"weak-1\""
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, directory: directory)

        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == fixture.sha256())
        let entries = await journalEntries(server, atLeast: 2)
        #expect(entries.count == 2)
        #expect(entries.filter { $0.method == "HEAD" }.count == 1)
        #expect(entries.filter { $0.method == "GET" }.count == 1)
        #expect(entries.allSatisfy { $0.range == nil })
        #expect(entries.allSatisfy { $0.ifRange == nil })
    }

    @Test func omittedETagFallsBackToSequential() async throws {
        // Phase 32 (H2): no validator at all, so no proof the
        // parts tile one representation: sequential HEAD + GET,
        // no Range request (HEAD succeeds, so no ranged probe).
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        var scenario = FixtureScenario(path: "/file", fixture: fixture)
        scenario.omitETag = true
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await download(server: server, directory: directory)

        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == fixture.sha256())
        let entries = await journalEntries(server, atLeast: 2)
        #expect(entries.count == 2)
        #expect(entries.filter { $0.method == "HEAD" }.count == 1)
        #expect(entries.filter { $0.method == "GET" }.count == 1)
        #expect(entries.allSatisfy { $0.range == nil })
        #expect(entries.allSatisfy { $0.ifRange == nil })
    }
}
