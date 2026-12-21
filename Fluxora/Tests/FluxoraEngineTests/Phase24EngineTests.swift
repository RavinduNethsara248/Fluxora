import CryptoKit
import Foundation
import Testing

@testable import FluxoraEngine

// Phase 24 chunk B: F_PREALLOCATE partial creation,
// 403/429 retry classification + Retry-After parsing,
// mirror policy, DNS pre-warm selection, and the
// verification-buffer enlargement. Pure/filesystem
// tests; no network (resolver is injected, pre-warm
// hosts are never actually resolved here).

private func phase24URL(_ string: String) throws -> URL {
    try #require(URL(string: string))
}

private func phase24TempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "fluxora-phase24-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true
    )
    return url
}

// MARK: - Retry-After parsing

@Suite("Retry-After parsing (Phase 24)")
struct Phase24RetryAfterTests {
    @Test func deltaSeconds() {
        #expect(
            HTTPFailureClassifier.parseRetryAfter("120")
                == 120
        )
        #expect(
            HTTPFailureClassifier.parseRetryAfter(" 0 ")
                == 0
        )
        #expect(
            HTTPFailureClassifier.parseRetryAfter(nil)
                == nil
        )
        #expect(
            HTTPFailureClassifier.parseRetryAfter("")
                == nil
        )
    }

    @Test func malformedDeltaRejectedNotGuessed() {
        for value in ["-5", "1.5", "+30", "30s", "soon"] {
            #expect(
                HTTPFailureClassifier
                    .parseRetryAfter(value) == nil,
                "\(value)"
            )
        }
        // Absurd digit counts cannot overflow.
        #expect(
            HTTPFailureClassifier.parseRetryAfter(
                "99999999999999999999"
            ) == nil
        )
    }

    @Test func httpDateForms() throws {
        // Wed, 21 Oct 2015 07:28:00 GMT == 1445412480.
        let target = Date(timeIntervalSince1970: 1_445_412_480)
        let now = target.addingTimeInterval(-120)
        #expect(
            HTTPFailureClassifier.parseRetryAfter(
                "Wed, 21 Oct 2015 07:28:00 GMT", now: now
            ) == 120
        )
        #expect(
            HTTPFailureClassifier.parseRetryAfter(
                "Wednesday, 21-Oct-15 07:28:00 GMT",
                now: now
            ) == 120
        )
        // A date in the past clamps to zero, never
        // negative.
        #expect(
            HTTPFailureClassifier.parseRetryAfter(
                "Wed, 21 Oct 2015 07:28:00 GMT",
                now: target.addingTimeInterval(60)
            ) == 0
        )
    }
}

// MARK: - Queue-layer classification

@Suite("403/429 queue classification (Phase 24)")
struct Phase24QueueDecisionTests {
    @Test func forbiddenRetriesExactlyOnce() {
        #expect(
            HTTPFailureClassifier.queueDecision(
                error: .httpStatus(403),
                retryAfter: nil,
                forbiddenAlreadyRetried: false,
                baseDelay: 5
            ) == .retryOnce(delay: 5)
        )
        #expect(
            HTTPFailureClassifier.queueDecision(
                error: .httpStatus(403),
                retryAfter: nil,
                forbiddenAlreadyRetried: true,
                baseDelay: 5
            ) == .hardFailure
        )
    }

    @Test func forbiddenHonorsRetryAfterCapped() {
        #expect(
            HTTPFailureClassifier.queueDecision(
                error: .httpStatus(403),
                retryAfter: 45,
                forbiddenAlreadyRetried: false,
                baseDelay: 5
            ) == .retryOnce(delay: 45)
        )
        // Hostile header cannot park the download.
        #expect(
            HTTPFailureClassifier.queueDecision(
                error: .httpStatus(403),
                retryAfter: 86_400,
                forbiddenAlreadyRetried: false,
                baseDelay: 5
            ) == .retryOnce(
                delay: HTTPFailureClassifier
                    .maxRetryAfterDelay
            )
        )
        // A tiny Retry-After never shortens the base
        // backoff.
        #expect(
            HTTPFailureClassifier.queueDecision(
                error: .httpStatus(403),
                retryAfter: 1,
                forbiddenAlreadyRetried: false,
                baseDelay: 5
            ) == .retryOnce(delay: 5)
        )
    }

    @Test func rateLimitedStaysTransientWithFloor() {
        // 429 keeps the existing queue budget (which
        // includes at least one retry); Retry-After is
        // a floor, capped.
        #expect(
            HTTPFailureClassifier.queueDecision(
                error: .httpStatus(429),
                retryAfter: 90,
                forbiddenAlreadyRetried: false,
                baseDelay: 5
            ) == .transient(minimumDelay: 90)
        )
        #expect(
            HTTPFailureClassifier.queueDecision(
                error: .httpStatus(429),
                retryAfter: nil,
                forbiddenAlreadyRetried: true,
                baseDelay: 5
            ) == .transient(minimumDelay: 0)
        )
        #expect(
            HTTPFailureClassifier.queueDecision(
                error: .httpStatus(503),
                retryAfter: 10_000,
                forbiddenAlreadyRetried: false,
                baseDelay: 5
            ) == .transient(
                minimumDelay: HTTPFailureClassifier
                    .maxRetryAfterDelay
            )
        )
    }

    @Test func transientAndHardSets() {
        for error in [
            DownloadError.httpStatus(408),
            .httpStatus(500),
            .httpStatus(599),
            .truncated(expected: 10, received: 3),
            .network("boom"),
        ] {
            guard case .transient = HTTPFailureClassifier
                .queueDecision(
                    error: error,
                    retryAfter: nil,
                    forbiddenAlreadyRetried: false,
                    baseDelay: 5
                )
            else {
                Issue.record("\(error) should be transient")
                continue
            }
        }
        for error in [
            DownloadError.httpStatus(400),
            .httpStatus(401),
            .httpStatus(404),
            .httpStatus(410),
            .invalidResponse("wrong range"),
            .checksumMismatch(expected: "a", actual: "b"),
            .filesystem("disk"),
            .invalidURL("nope"),
            .cancelled,
            .paused,
        ] {
            #expect(
                HTTPFailureClassifier.queueDecision(
                    error: error,
                    retryAfter: 30,
                    forbiddenAlreadyRetried: false,
                    baseDelay: 5
                ) == .hardFailure,
                "\(error)"
            )
        }
        // Phase 32: ENOSPC is transient (freeing
        // space fixes it); 60s floor, bounded by
        // the queue transient budget.
        #expect(
            HTTPFailureClassifier.queueDecision(
                error: .insufficientSpace(
                    required: 2, available: 1
                ),
                retryAfter: 30,
                forbiddenAlreadyRetried: false,
                baseDelay: 5
            ) == .transient(minimumDelay: 60)
        )
    }

    @Test func leavesResumableIncludes403Only() {
        #expect(
            HTTPFailureClassifier
                .leavesResumable(.httpStatus(403))
        )
        #expect(
            HTTPFailureClassifier
                .leavesResumable(.httpStatus(429))
        )
        #expect(
            !HTTPFailureClassifier
                .leavesResumable(.httpStatus(404))
        )
        #expect(
            ResumableDownloadEngine
                .isRecoverable(.httpStatus(403))
        )
    }
}

// MARK: - Segment-layer classification

@Suite("Segment retry classification (Phase 24)")
struct Phase24SegmentDecisionTests {
    @Test func forbiddenNeverRetriesInPlace() {
        // Per-part 403 retries would thundering-herd;
        // the queue layer owns the one retry.
        #expect(
            HTTPFailureClassifier.segmentRetryDelay(
                error: .httpStatus(403),
                retryAfter: nil,
                attempt: 1
            ) == nil
        )
        #expect(
            !SegmentedDownloadEngine
                .isRetryable(.httpStatus(403))
        )
        #expect(
            SegmentedDownloadEngine
                .isRetryable(.httpStatus(429))
        )
    }

    @Test func linearFloorAndRetryAfter() {
        #expect(
            HTTPFailureClassifier.segmentRetryDelay(
                error: .httpStatus(429),
                retryAfter: nil,
                attempt: 1
            ) == 0.2
        )
        #expect(
            HTTPFailureClassifier.segmentRetryDelay(
                error: .network("x"),
                retryAfter: nil,
                attempt: 2
            ) == 0.4
        )
        #expect(
            HTTPFailureClassifier.segmentRetryDelay(
                error: .httpStatus(429),
                retryAfter: 12,
                attempt: 1
            ) == 12
        )
    }

    @Test func longRetryAfterBubblesToQueue() {
        // Sleeping a worker for minutes is worse than
        // requeueing: nil means bubble up.
        #expect(
            HTTPFailureClassifier.segmentRetryDelay(
                error: .httpStatus(429),
                retryAfter: HTTPFailureClassifier
                    .maxSegmentRetryAfterDelay + 1,
                attempt: 1
            ) == nil
        )
        #expect(
            HTTPFailureClassifier.segmentRetryDelay(
                error: .httpStatus(429),
                retryAfter: HTTPFailureClassifier
                    .maxSegmentRetryAfterDelay,
                attempt: 1
            ) == HTTPFailureClassifier
                .maxSegmentRetryAfterDelay
        )
    }

    @Test func handleRetryAfterSideChannel() {
        let handle = DownloadHandle()
        #expect(handle.suggestedRetryDelay == nil)
        handle.noteRetryAfter(nil)
        #expect(handle.suggestedRetryDelay == nil)
        handle.noteRetryAfter(45)
        #expect(handle.suggestedRetryDelay == 45)
        // Capped at capture time.
        handle.noteRetryAfter(99_999)
        #expect(
            handle.suggestedRetryDelay
                == HTTPFailureClassifier.maxRetryAfterDelay
        )
        // Take clears, so no stale delay leaks into a
        // later run.
        #expect(handle.takeRetryAfter() != nil)
        #expect(handle.takeRetryAfter() == nil)
    }
}

// MARK: - Mirror policy

@Suite("Mirror policy (Phase 24)")
struct Phase24MirrorTests {
    @Test func validatedMirrorPair() throws {
        let primary = try phase24URL(
            "https://example.com/file.zip"
        )
        #expect(
            try MirrorPolicy.validatedMirror(
                primary: primary, mirror: nil
            ) == nil
        )
        let mirror = try phase24URL(
            "https://mirror.example.net/file.zip"
        )
        #expect(
            try MirrorPolicy.validatedMirror(
                primary: primary, mirror: mirror
            ) == mirror
        )
        #expect(throws: DownloadError.self) {
            try MirrorPolicy.validatedMirror(
                primary: primary, mirror: primary
            )
        }
        #expect(throws: DownloadError.self) {
            try MirrorPolicy.validatedMirror(
                primary: primary,
                mirror: try phase24URL(
                    "ftp://mirror.example.net/file.zip"
                )
            )
        }
        #expect(throws: DownloadError.self) {
            try MirrorPolicy.validatedMirror(
                primary: primary,
                mirror: try phase24URL(
                    "https://user:pass@mirror.example.net/f"
                )
            )
        }
    }

    @Test func mirrorOnlyOnHardFailure() throws {
        let mirror = try phase24URL(
            "https://mirror.example.net/file.zip"
        )
        #expect(
            MirrorPolicy.decision(
                queueDecision: .hardFailure,
                transientBudgetExhausted: false,
                userInitiated: false,
                mirror: mirror,
                alreadyTriedMirror: false
            ) == .tryMirror(mirror)
        )
        // Retryable primary outcomes retry first.
        #expect(
            MirrorPolicy.decision(
                queueDecision: .retryOnce(delay: 5),
                transientBudgetExhausted: false,
                userInitiated: false,
                mirror: mirror,
                alreadyTriedMirror: false
            ) == .none
        )
        #expect(
            MirrorPolicy.decision(
                queueDecision: .transient(minimumDelay: 0),
                transientBudgetExhausted: false,
                userInitiated: false,
                mirror: mirror,
                alreadyTriedMirror: false
            ) == .none
        )
        // Exhausted transient budget is hard enough.
        #expect(
            MirrorPolicy.decision(
                queueDecision: .transient(minimumDelay: 0),
                transientBudgetExhausted: true,
                userInitiated: false,
                mirror: mirror,
                alreadyTriedMirror: false
            ) == .tryMirror(mirror)
        )
    }

    @Test func mirrorNeverAfterUserActionOrTwice() throws {
        let mirror = try phase24URL(
            "https://mirror.example.net/file.zip"
        )
        #expect(
            MirrorPolicy.decision(
                queueDecision: .hardFailure,
                transientBudgetExhausted: true,
                userInitiated: true,
                mirror: mirror,
                alreadyTriedMirror: false
            ) == .none
        )
        #expect(
            MirrorPolicy.decision(
                queueDecision: .hardFailure,
                transientBudgetExhausted: false,
                userInitiated: false,
                mirror: mirror,
                alreadyTriedMirror: true
            ) == .none
        )
        #expect(
            MirrorPolicy.decision(
                queueDecision: .hardFailure,
                transientBudgetExhausted: false,
                userInitiated: false,
                mirror: nil,
                alreadyTriedMirror: false
            ) == .none
        )
    }
}

// MARK: - DNS pre-warm selection

@Suite("DNS pre-warm (Phase 24)")
struct Phase24DNSPrewarmTests {
    @Test func hostsToWarmFilteringAndDedupe() throws {
        let urls = try [
            phase24URL("https://Example.com/a.zip"),
            phase24URL("https://example.com/b.zip"),
            phase24URL("http://cdn.example.net:8080/c"),
            // Literals / local names need no DNS.
            phase24URL("http://127.0.0.1:9000/fixture"),
            phase24URL("http://[::1]/x"),
            phase24URL("http://nas.local/share"),
            phase24URL("http://localhost/x"),
            phase24URL("http://box.internal/x"),
            // Non-canonical numeric spelling the Phase 23
            // gate fails closed on: never resolved here.
            phase24URL("http://0177.0.0.1/x"),
            // Scheme / credentials are not warmed.
            phase24URL("ftp://files.example.com/x"),
            phase24URL("https://user:pass@example.org/x"),
        ]
        #expect(
            DNSPrewarm.hostsToWarm(urls: urls)
                == ["Example.com", "cdn.example.net"]
        )
    }

    @Test func hostsToWarmCapped() throws {
        let urls = try (0..<20).map {
            try phase24URL("https://host\($0).example.com/x")
        }
        #expect(
            DNSPrewarm.hostsToWarm(urls: urls).count
                == DNSPrewarm.maxHostsPerCall
        )
    }

    @Test func prewarmResolvesOnlySelectedHosts() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var hosts: [String] = []
            func record(_ host: String) {
                lock.lock()
                hosts.append(host)
                lock.unlock()
            }
        }
        let recorder = Recorder()
        let urls = try [
            phase24URL("https://example.com/a"),
            phase24URL("http://127.0.0.1/b"),
        ]
        await DNSPrewarm.prewarm(urls: urls) { host in
            recorder.record(host)
            return ["203.0.113.1"]
        }
        #expect(recorder.hosts == ["example.com"])

        // Resolver failure is swallowed, never thrown.
        await DNSPrewarm.prewarm(urls: urls) { _ in
            throw HostResolver.ResolutionError
                .noAddresses(host: "example.com")
        }
    }
}

// MARK: - Preallocation + verification buffer

@Suite("Partial preallocation (Phase 24)")
struct Phase24PreallocateTests {
    @Test func truncatingPartialExactSizeAndWritable()
        throws
    {
        let directory = try phase24TempDirectory()
        defer {
            try? FileManager.default.removeItem(
                at: directory
            )
        }
        let url = directory.appendingPathComponent(
            ".file.zip.fluxora-partial-test"
        )
        let total: Int64 = 3 * 1024 * 1024 + 17
        let file = try PartialFile.openOrCreateTruncating(
            at: url, totalBytes: total
        )
        // Segment-style write at an offset, then close.
        try file.seek(toOffset: UInt64(total - 4))
        try file.write(contentsOf: Data([1, 2, 3, 4]))
        try file.synchronize()
        try file.close()

        let attributes = try FileManager.default
            .attributesOfItem(atPath: url.path)
        #expect(
            (attributes[.size] as? NSNumber)?.int64Value
                == total
        )
        let data = try Data(contentsOf: url)
        #expect(data.count == Int(total))
        #expect(data.prefix(1024).allSatisfy { $0 == 0 })
        #expect(Array(data.suffix(4)) == [1, 2, 3, 4])
    }

    @Test func preallocateBestEffortNeverThrows() throws {
        let directory = try phase24TempDirectory()
        defer {
            try? FileManager.default.removeItem(
                at: directory
            )
        }
        let url = directory.appendingPathComponent(
            ".seq.fluxora-partial-test"
        )
        let file = try PartialFile.createNew(at: url)
        // Zero/negative and huge requests are silent
        // no-ops/fallbacks; the file stays usable.
        PartialFile.preallocateBestEffort(
            file: file, totalBytes: 0
        )
        PartialFile.preallocateBestEffort(
            file: file, totalBytes: -1
        )
        PartialFile.preallocateBestEffort(
            file: file, totalBytes: 1 << 40
        )
        try file.write(contentsOf: Data("ok".utf8))
        try file.close()
        #expect(
            try String(
                contentsOf: url, encoding: .utf8
            ) == "ok"
        )
    }

    @Test func sha256AcrossEnlargedChunkBoundary()
        throws
    {
        let directory = try phase24TempDirectory()
        defer {
            try? FileManager.default.removeItem(
                at: directory
            )
        }
        // Just past the 1 MiB verification chunk.
        var bytes = Data(count: 1024 * 1024 + 123)
        for index in bytes.indices {
            bytes[index] = UInt8(index % 251)
        }
        let url = directory.appendingPathComponent(
            "big.bin"
        )
        try bytes.write(to: url)
        let expected = SHA256.hash(data: bytes)
            .map { String(format: "%02x", $0) }.joined()
        #expect(
            try SequentialDownloadEngine
                .sha256Hex(ofFileAt: url) == expected
        )
    }
}
