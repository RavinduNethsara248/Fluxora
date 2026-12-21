import FluxoraHTTPFixtureSupport
import Foundation
import Testing

@testable import FluxoraEngine

// Phase 20: adaptive segment counts and optimistic probing
// (per-host probe hints + prefetched-metadata fallback).
//
// Pure tests cover the planner tiers and the cache; fixture
// tests cover the wiring. Helpers (withTimeout,
// makeTempDirectory, directoryContents) are shared with the
// other suites in this target, as is FakeClock
// (RateLimiterTests.swift).

private let mib: Int64 = 1_048_576

@Suite("Adaptive segment count (pure)")
struct AdaptiveSegmentCountTests {
    @Test func tierBoundaries() {
        // Below 4 MiB: single segment.
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: 1) == 1)
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: 4 * mib - 1) == 1)
        // 4 MiB ..< 32 MiB: 4.
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: 4 * mib) == 4)
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: 32 * mib - 1) == 4)
        // 32 MiB ..< 256 MiB: 8.
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: 32 * mib) == 8)
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: 256 * mib - 1) == 8)
        // 256 MiB and up: 16 (the hard cap).
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: 256 * mib) == 16)
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: 64 * 1024 * mib) == 16)
    }

    @Test func nonPositiveSizesAreSingleSegment() {
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: 0) == 1)
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: -1) == 1)
        #expect(SegmentPlanner.adaptiveSegmentCount(forSize: Int64.min) == 1)
    }

    @Test func explicitRequestIsClampedAndWins() {
        // Explicit counts are honored at any size, clamped to
        // 1...maxSegments exactly as before Phase 20.
        #expect(SegmentPlanner.resolvedSegmentCount(
            requested: 1, totalBytes: 1024 * mib) == 1)
        #expect(SegmentPlanner.resolvedSegmentCount(
            requested: 2, totalBytes: 8 * mib) == 2)
        #expect(SegmentPlanner.resolvedSegmentCount(
            requested: 0, totalBytes: 8 * mib) == 1)
        #expect(SegmentPlanner.resolvedSegmentCount(
            requested: -3, totalBytes: 8 * mib) == 1)
        #expect(SegmentPlanner.resolvedSegmentCount(
            requested: 100, totalBytes: 8 * mib)
            == SegmentPlanner.maxSegments)
    }

    @Test func nilRequestIsAdaptive() {
        #expect(SegmentPlanner.resolvedSegmentCount(
            requested: nil, totalBytes: 2 * mib) == 1)
        #expect(SegmentPlanner.resolvedSegmentCount(
            requested: nil, totalBytes: 8 * mib) == 4)
        #expect(SegmentPlanner.resolvedSegmentCount(
            requested: nil, totalBytes: 64 * mib) == 8)
        #expect(SegmentPlanner.resolvedSegmentCount(
            requested: nil, totalBytes: 512 * mib) == 16)
    }

    @Test func plannerMinSegmentCapStillAppliesToAdaptive() {
        // Adaptive asks for 16 on 256 MiB, but a 64 MiB minimum
        // segment size caps the plan at 4: the cap wins, and the
        // plan still tiles exactly.
        let total = 256 * mib
        let plan = SegmentPlanner.plan(
            totalBytes: total,
            requestedSegments: SegmentPlanner.adaptiveSegmentCount(
                forSize: total),
            minSegmentBytes: 64 * mib
        )
        #expect(plan.count == 4)
        #expect(plan.first?.start == 0)
        #expect(plan.last?.end == total)
        #expect(plan.reduce(Int64(0)) { $0 + $1.length } == total)
        // At the default 1 MiB minimum no adaptive tier is capped.
        for size in [4 * mib, 32 * mib, 256 * mib] {
            let uncapped = SegmentPlanner.plan(
                totalBytes: size,
                requestedSegments: SegmentPlanner.adaptiveSegmentCount(
                    forSize: size),
                minSegmentBytes: mib
            )
            #expect(uncapped.count
                == SegmentPlanner.adaptiveSegmentCount(forSize: size))
        }
    }
}

@Suite("Probe cache (pure)")
struct ProbeCacheTests {
    private func url(_ string: String) -> URL {
        URL(string: string)!
    }

    @Test func unknownHostHasNoHint() {
        let cache = ProbeCache()
        #expect(cache.hint(for: url("https://example.com/file")) == nil)
    }

    @Test func keyNormalization() {
        // Scheme/host case and the default port normalize away;
        // a different port or scheme is a different entry.
        let cache = ProbeCache()
        cache.recordHead(
            url: url("https://EXAMPLE.com:443/a"), succeeded: false)
        #expect(cache.hint(for: url("https://example.com/b"))?.headBroken
            == true)
        #expect(cache.hint(for: url("https://example.com:8443/b")) == nil)
        #expect(cache.hint(for: url("http://example.com/b")) == nil)
        // Path and query never affect the key.
        #expect(cache.hint(for: url("https://example.com/x?y=1")) != nil)
    }

    @Test func factsMergeAndClearIndependently() {
        let cache = ProbeCache()
        let host = url("https://files.example.com/f")
        cache.recordHead(url: host, succeeded: false)
        cache.recordRangesProvenIgnored(url: host)
        #expect(cache.hint(for: host)
            == ProbeCache.Hint(headBroken: true, rangesProvenIgnored: true))
        // A later successful HEAD clears only the head fact.
        cache.recordHead(url: host, succeeded: true)
        #expect(cache.hint(for: host)
            == ProbeCache.Hint(headBroken: false, rangesProvenIgnored: true))
        // Proven ranges clear only the range fact.
        cache.recordRangesProven(url: host)
        #expect(cache.hint(for: host) == ProbeCache.Hint())
    }

    @Test func entriesExpireAfterTTL() {
        let clock = FakeClock()
        let cache = ProbeCache(ttlSeconds: 60, now: { clock.now })
        let host = url("https://files.example.com/f")
        cache.recordHead(url: host, succeeded: false)
        clock.advance(by: 59)
        #expect(cache.hint(for: host)?.headBroken == true)
        clock.advance(by: 2)
        #expect(cache.hint(for: host) == nil)
    }

    @Test func recordingRefreshesLifetime() {
        let clock = FakeClock()
        let cache = ProbeCache(ttlSeconds: 60, now: { clock.now })
        let host = url("https://files.example.com/f")
        cache.recordHead(url: host, succeeded: false)
        clock.advance(by: 50)
        // A fresh observation of the same host extends the entry.
        cache.recordRangesProven(url: host)
        clock.advance(by: 50)
        #expect(cache.hint(for: host)?.headBroken == true)
        clock.advance(by: 11)
        #expect(cache.hint(for: host) == nil)
    }

    @Test func zeroTTLDisablesRetention() {
        let cache = ProbeCache(ttlSeconds: 0)
        let host = url("https://files.example.com/f")
        cache.recordHead(url: host, succeeded: false)
        #expect(cache.hint(for: host) == nil)
    }

    @Test func invalidateDropsEntry() {
        let cache = ProbeCache()
        let host = url("https://files.example.com/f")
        cache.recordRangesProvenIgnored(url: host)
        cache.invalidate(url: host)
        #expect(cache.hint(for: host) == nil)
    }

    @Test func cacheClearsWhenFull() {
        let cache = ProbeCache()
        for index in 0..<ProbeCache.maxEntries {
            cache.recordHead(
                url: url("https://host\(index).example.com/f"),
                succeeded: false)
        }
        #expect(cache.hint(for: url("https://host0.example.com/f")) != nil)
        // One more distinct host clears rather than growing.
        cache.recordHead(
            url: url("https://overflow.example.com/f"), succeeded: false)
        #expect(cache.hint(for: url("https://host0.example.com/f")) == nil)
        #expect(cache.hint(for: url("https://overflow.example.com/f")) != nil)
    }
}

@Suite("Phase 20 engine wiring (fixture)")
struct Phase20EngineTests {
    /// Small minimum so test files segment without megabytes of
    /// data; adaptive tiers are size-based and unaffected.
    let engine = SegmentedDownloadEngine(minSegmentBytes: 1024)

    private func journalEntries(
        _ server: HTTPFixtureServer,
        atLeast count: Int
    ) async -> [JournalEntry] {
        for _ in 0..<200 where server.journal.all.count < count {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return server.journal.all
    }

    @Test func adaptiveSmallFileIsSequential() async throws {
        // 1 MiB is below the 4 MiB tier: adaptive resolves to 1
        // even though the tiny minimum would allow segmenting.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1_048_576)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await withTimeout {
            try await engine.download(
                url: server.url(forPath: "/file"),
                toDirectory: directory,
                segments: nil,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == fixture.sha256())
        let entries = await journalEntries(server, atLeast: 2)
        #expect(entries.allSatisfy { $0.range == nil })
        // Probe HEAD reused for the fallback: exactly one HEAD.
        #expect(entries.filter { $0.method == "HEAD" }.count == 1)
    }

    @Test func adaptiveMidFileUsesFourSegments() async throws {
        // 8 MiB is in the 4-segment tier.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 8_388_608)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await withTimeout {
            try await engine.download(
                url: server.url(forPath: "/file"),
                toDirectory: directory,
                segments: nil,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 4)
        #expect(result.sha256Hex == fixture.sha256())
        let entries = await journalEntries(server, atLeast: 5)
        let rangeGets = entries.filter { $0.method == "GET" && $0.range != nil }
        #expect(rangeGets.count == 4)
        #expect(rangeGets.allSatisfy { $0.statusCode == 206 })
        #expect(entries.filter { $0.method == "HEAD" }.count == 1)
    }

    @Test func explicitCountOverridesAdaptive() async throws {
        // Same 8 MiB file, explicit 2: the caller's count wins
        // over the adaptive tier, as pre-Phase-20 callers expect.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 8_388_608)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await withTimeout {
            try await engine.download(
                url: server.url(forPath: "/file"),
                toDirectory: directory,
                segments: 2,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 2)
        #expect(result.sha256Hex == fixture.sha256())
    }

    @Test func gateFailureReusesProbeMetadata() async throws {
        // Explicit 4 segments on a 4 KiB file at the default
        // 1 MiB minimum plans one segment and falls back. The
        // fallback must not pay a second HEAD (Phase 20).
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 4096)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await withTimeout {
            try await SegmentedDownloadEngine().download(
                url: server.url(forPath: "/file"),
                toDirectory: directory,
                segments: 4,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == fixture.sha256())
        let entries = await journalEntries(server, atLeast: 2)
        #expect(entries.filter { $0.method == "HEAD" }.count == 1)
        #expect(entries.filter { $0.method == "GET" }.count == 1)
    }

    @Test func headBrokenHostSkipsHeadOnSecondDownload() async throws {
        // First download learns HEAD is broken (ranged probe
        // segments it); the second goes straight to the ranged
        // probe — no second HEAD in the journal.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture, behavior: .headUnsupported),
        ])
        defer { server.stop() }
        let cache = ProbeCache()
        let cachedEngine = SegmentedDownloadEngine(
            minSegmentBytes: 1024, probeCache: cache)
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try await withTimeout {
            try await cachedEngine.download(
                url: server.url(forPath: "/file"),
                toDirectory: directory,
                segments: 4,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(first.segmentsUsed == 4)
        let afterFirst = await journalEntries(server, atLeast: 6)
        #expect(afterFirst.filter { $0.method == "HEAD" }.count == 1)

        let second = try await withTimeout {
            try await cachedEngine.download(
                url: server.url(forPath: "/file"),
                toDirectory: directory,
                segments: 4,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(second.segmentsUsed == 4)
        #expect(second.sha256Hex == fixture.sha256())
        let afterSecond = await journalEntries(
            server, atLeast: afterFirst.count + 5)
        #expect(afterSecond.filter { $0.method == "HEAD" }.count == 1)
    }

    @Test func absentETagRangeIgnoredHostNeverAttemptsSegments() async throws {
        // Phase 32 (H2) supersedes the Phase 20 premise: with
        // no ETag, segmentation is barred before any Range
        // request is sent, so the host's range-ignoring is
        // never proved, never recorded in the probe cache,
        // and never needs to be: neither download wastes a
        // segment attempt. Both are exactly HEAD + GET.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        var scenario = FixtureScenario(
            path: "/file", fixture: fixture,
            behavior: .rangeAdvertisedButIgnored)
        scenario.omitETag = true
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let cache = ProbeCache()
        let cachedEngine = SegmentedDownloadEngine(
            minSegmentBytes: 1024, probeCache: cache)
        let firstDirectory = try makeTempDirectory()
        let secondDirectory = try makeTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: firstDirectory)
            try? FileManager.default.removeItem(at: secondDirectory)
        }

        let first = try await withTimeout {
            try await cachedEngine.download(
                url: server.url(forPath: "/file"),
                toDirectory: firstDirectory,
                segments: 4,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(first.segmentsUsed == 1)
        #expect(first.sha256Hex == fixture.sha256())
        let afterFirst = await journalEntries(server, atLeast: 2)
        #expect(afterFirst.count == 2)
        #expect(afterFirst.allSatisfy { $0.range == nil })
        #expect(afterFirst.filter { $0.method == "HEAD" }.count == 1)
        #expect(afterFirst.filter { $0.method == "GET" }.count == 1)

        let second = try await withTimeout {
            try await cachedEngine.download(
                url: server.url(forPath: "/file"),
                toDirectory: secondDirectory,
                segments: 4,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(second.segmentsUsed == 1)
        #expect(second.sha256Hex == fixture.sha256())
        #expect(try directoryContents(secondDirectory) == ["file"])
        let afterSecond = await journalEntries(
            server, atLeast: afterFirst.count + 2)
        let secondEntries = Array(afterSecond.dropFirst(afterFirst.count))
        #expect(secondEntries.allSatisfy { $0.range == nil })
        // HEAD (metadata) + GET, with the probe HEAD reused.
        #expect(secondEntries.filter { $0.method == "HEAD" }.count == 1)
        #expect(secondEntries.filter { $0.method == "GET" }.count == 1)
    }

    @Test func provenIgnoredHintSkipsSegmentAttemptWithStrongETag() async throws {
        // The hint-consumption path is still live for
        // strong-ETag hosts (the fact is learned from a
        // head-broken host's ranged probe, which carries no
        // If-Range). Seeded here: HEAD advertises ranges and
        // the ETag is strong, so only the hint bars the
        // segment attempt this range-ignoring host would
        // otherwise receive.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let scenario = FixtureScenario(
            path: "/file", fixture: fixture,
            behavior: .rangeAdvertisedButIgnored)
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }
        let cache = ProbeCache()
        cache.recordRangesProvenIgnored(
            url: server.url(forPath: "/file"))
        let cachedEngine = SegmentedDownloadEngine(
            minSegmentBytes: 1024, probeCache: cache)
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await withTimeout {
            try await cachedEngine.download(
                url: server.url(forPath: "/file"),
                toDirectory: directory,
                segments: 4,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == fixture.sha256())
        let entries = await journalEntries(server, atLeast: 2)
        #expect(entries.count == 2)
        #expect(entries.allSatisfy { $0.range == nil })
        #expect(entries.filter { $0.method == "HEAD" }.count == 1)
        #expect(entries.filter { $0.method == "GET" }.count == 1)
    }

    @Test func resumableAdaptiveResolvesAndPersistsPlanCount() async throws {
        // 8 MiB adaptive -> 4 segments; the persisted record ends
        // with the resolved plan count, not the 0 sentinel.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 8_388_608)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let resumable = try ResumableDownloadEngine(
            databaseURL: directory.appendingPathComponent("db.sqlite"),
            minSegmentBytes: 1024
        )

        let result = try await withTimeout {
            try await resumable.download(
                url: server.url(forPath: "/file"),
                toDirectory: directory,
                segments: nil,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 4)
        #expect(result.sha256Hex == fixture.sha256())
        let downloadID = try #require(result.downloadID)
        let record = try #require(
            try resumable.record(id: downloadID))
        #expect(record.segmentsUsed == 4)
    }

    @Test func resumableAdaptiveSmallFileSingleSegmentPlan() async throws {
        // 64 KiB adaptive -> 1, but still a resumable one-segment
        // plan (persisted segment row), not the sequential
        // recorded-history path.
        let fixture = FixtureDescriptor(seed: 42, version: 1, size: 65_536)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let resumable = try ResumableDownloadEngine(
            databaseURL: directory.appendingPathComponent("db.sqlite"),
            minSegmentBytes: 1024
        )

        let result = try await withTimeout {
            try await resumable.download(
                url: server.url(forPath: "/file"),
                toDirectory: directory,
                segments: nil,
                expectedSHA256: fixture.sha256()
            )
        }
        #expect(result.segmentsUsed == 1)
        #expect(result.sha256Hex == fixture.sha256())
        let id = try #require(result.downloadID)
        let record = try #require(try resumable.record(id: id))
        #expect(record.segmentsUsed == 1)
        #expect(try resumable.store.segments(downloadID: id).count == 1)
    }
}
