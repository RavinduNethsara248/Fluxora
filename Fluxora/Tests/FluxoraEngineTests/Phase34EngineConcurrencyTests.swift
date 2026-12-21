import FluxoraEngine
import FluxoraStore
import Foundation
import Testing

@testable import FluxoraEngine

// Phase 34 specialist A — engine concurrency.
// No network: loopback URLs are never fetched (paused
// handles / paused records stop before any probe).
// Integration paths needing a live server (M1 probe
// race, M2 finish race, H4 active setPriority, H5
// end-to-end mirror spawn) are covered at the pure /
// gate level here; see NOTES-A.md.

private struct Phase34Environment {
    let directory: URL
    let store: DownloadStore

    func cleanup() {
        store.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

private func phase34MakeEnvironment() throws
    -> Phase34Environment
{
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "fluxora-phase34-engine-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true
    )
    let store = try DownloadStore(
        url: directory.appendingPathComponent(
            "fluxora.sqlite3"
        )
    )
    return Phase34Environment(
        directory: directory, store: store
    )
}

// MARK: - C1 continuation gate

@Suite("Phase 34 C1 continuation gate")
struct Phase34ContinuationGateTests {
    @Test func deliverBeforeSetResumesSuccess() async throws {
        let gate = TransferContinuationGate()
        gate.deliver(.success(()))
        // Must return, not hang: this is the C1 race
        // (didComplete before setContinuation).
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            gate.set(continuation)
        }
    }

    @Test func deliverBeforeSetResumesFailure() async {
        let gate = TransferContinuationGate()
        gate.deliver(.failure(DownloadError.paused))
        var caught: DownloadError?
        do {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                gate.set(continuation)
            }
        } catch let error as DownloadError {
            caught = error
        } catch {
            caught = nil
        }
        #expect(caught == .paused)
    }

    @Test func setBeforeDeliverResumes() async throws {
        let gate = TransferContinuationGate()
        let task = Task {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                gate.set(continuation)
            }
        }
        gate.deliver(.success(()))
        try await task.value
    }

    @Test func secondDeliverIsIgnored() async throws {
        let gate = TransferContinuationGate()
        gate.deliver(.success(()))
        gate.deliver(.failure(DownloadError.cancelled))
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            gate.set(continuation)
        }
    }
}

// MARK: - L2 Retry-After

@Suite("Phase 34 L2 Retry-After sibling capture")
struct Phase34RetryAfterTests {
    @Test func nilDoesNotEraseSiblingCapture() {
        let handle = DownloadHandle()
        handle.noteRetryAfter(120)
        handle.noteRetryAfter(nil)
        let suggested: TimeInterval? =
            handle.suggestedRetryDelay
        #expect(suggested == 120)
    }

    @Test func smallerValueDoesNotLowerCapture() {
        let handle = DownloadHandle()
        handle.noteRetryAfter(120)
        handle.noteRetryAfter(5)
        let suggested: TimeInterval? =
            handle.suggestedRetryDelay
        #expect(suggested == 120)
    }

    @Test func largerValueRaisesCapture() {
        let handle = DownloadHandle()
        handle.noteRetryAfter(5)
        handle.noteRetryAfter(120)
        let suggested: TimeInterval? =
            handle.suggestedRetryDelay
        #expect(suggested == 120)
    }
}

// MARK: - H5 mirror policy

@Suite("Phase 34 H5 mirror resumable progress")
struct Phase34MirrorPolicyTests {
    @Test func pausedWithProgressIsResumable() {
        let result = MirrorPolicy.hasResumableProgress(
            isPaused: true, recordedBytes: 1_000,
            hasPlan: true, hasPartial: true
        )
        #expect(result)
    }

    @Test func pausedAtByteZeroIsNotResumable() {
        // Exhausted transient / second 403 at byte 0:
        // state is .paused but nothing is recorded, so
        // the mirror must be reachable.
        let result = MirrorPolicy.hasResumableProgress(
            isPaused: true, recordedBytes: 0,
            hasPlan: true, hasPartial: true
        )
        #expect(!result)
    }

    @Test func pausedWithoutPlanIsNotResumable() {
        let result = MirrorPolicy.hasResumableProgress(
            isPaused: true, recordedBytes: 1_000,
            hasPlan: false, hasPartial: false
        )
        #expect(!result)
    }

    @Test func exhaustedTransientMirrorsWhenNoProgress()
        throws
    {
        let mirror = try #require(
            URL(string: "https://mirror.example/file.bin")
        )
        let decision = MirrorPolicy.decision(
            queueDecision: .transient(minimumDelay: 0),
            transientBudgetExhausted: true,
            userInitiated: false,
            mirror: mirror,
            alreadyTriedMirror: false,
            primaryResumable: false
        )
        #expect(decision == .tryMirror(mirror))
    }

    @Test func insufficientSpaceBlocksMirror() throws {
        let mirror = try #require(
            URL(string: "https://mirror.example/file.bin")
        )
        let hard = MirrorPolicy.decision(
            queueDecision: .hardFailure,
            transientBudgetExhausted: false,
            userInitiated: false,
            mirror: mirror,
            alreadyTriedMirror: false,
            primaryResumable: false,
            blockedByInsufficientSpace: true
        )
        #expect(hard == .none)
        let exhausted = MirrorPolicy.decision(
            queueDecision: .transient(minimumDelay: 60),
            transientBudgetExhausted: true,
            userInitiated: false,
            mirror: mirror,
            alreadyTriedMirror: false,
            primaryResumable: false,
            blockedByInsufficientSpace: true
        )
        #expect(exhausted == .none)
    }
}

// MARK: - L1 mirror duplicate guard

@Suite("Phase 34 L1 mirror duplicate guard")
struct Phase34MirrorDuplicateTests {
    @Test func completedFilenameOnlyIsNotDuplicate()
        throws
    {
        let mirror = try #require(
            URL(string: "https://mirror.example/file.bin")
        )
        let duplicate = MirrorPolicy.isMirrorDuplicate(
            existingURL: "https://other.example/file.bin",
            existingFilename: "file.bin",
            existingIsActive: false,
            existingIsCompleted: true,
            existingChecksum: nil,
            mirrorURL: mirror,
            primaryFilename: "file.bin",
            expectedSHA256: nil
        )
        #expect(!duplicate)
    }

    @Test func completedFilenameAndURLIsDuplicate()
        throws
    {
        let mirror = try #require(
            URL(string: "https://mirror.example/file.bin")
        )
        let duplicate = MirrorPolicy.isMirrorDuplicate(
            existingURL: "https://mirror.example/file.bin",
            existingFilename: "file.bin",
            existingIsActive: false,
            existingIsCompleted: true,
            existingChecksum: nil,
            mirrorURL: mirror,
            primaryFilename: "file.bin",
            expectedSHA256: nil
        )
        #expect(duplicate)
    }

    @Test func completedChecksumIsDuplicate() throws {
        let mirror = try #require(
            URL(string: "https://mirror.example/file.bin")
        )
        let duplicate = MirrorPolicy.isMirrorDuplicate(
            existingURL: "https://other.example/renamed.bin",
            existingFilename: "renamed.bin",
            existingIsActive: false,
            existingIsCompleted: true,
            existingChecksum: "ABC123",
            mirrorURL: mirror,
            primaryFilename: "file.bin",
            expectedSHA256: "abc123"
        )
        #expect(duplicate)
    }

    @Test func activeSameURLIsDuplicate() throws {
        let mirror = try #require(
            URL(string: "https://mirror.example/file.bin")
        )
        let duplicate = MirrorPolicy.isMirrorDuplicate(
            existingURL: "https://mirror.example/file.bin",
            existingFilename: "whatever.bin",
            existingIsActive: true,
            existingIsCompleted: false,
            existingChecksum: nil,
            mirrorURL: mirror,
            primaryFilename: "file.bin",
            expectedSHA256: nil
        )
        #expect(duplicate)
    }

    @Test func activeDifferentURLIsNotDuplicate() throws {
        let mirror = try #require(
            URL(string: "https://mirror.example/file.bin")
        )
        let duplicate = MirrorPolicy.isMirrorDuplicate(
            existingURL: "https://other.example/file.bin",
            existingFilename: "file.bin",
            existingIsActive: true,
            existingIsCompleted: false,
            existingChecksum: nil,
            mirrorURL: mirror,
            primaryFilename: "file.bin",
            expectedSHA256: nil
        )
        #expect(!duplicate)
    }
}

// MARK: - H6 scoped recovery

@Suite("Phase 34 H6 resume scoped recovery")
struct Phase34ScopedRecoveryTests {
    @Test func resumeFlipsOnlyTargetRecord() async throws {
        let env = try phase34MakeEnvironment()
        defer { env.cleanup() }
        let targetID = UUID()
        let otherID = UUID()
        for id in [targetID, otherID] {
            let record = DownloadRecord(
                id: id,
                url: "https://127.0.0.1:9/file.bin",
                filename: "file.bin",
                destinationDirectory: env.directory.path,
                state: .downloading,
                segmentsUsed: 0,
                expectedSHA256: nil
            )
            try env.store.insertDownload(record)
        }
        let engine = ResumableDownloadEngine(store: env.store)
        let handle = DownloadHandle()
        handle.pause()
        var caught: DownloadError?
        do {
            _ = try await engine.resume(
                id: targetID, handle: handle
            )
        } catch let error as DownloadError {
            caught = error
        }
        #expect(caught == .paused)
        let target = try env.store.download(id: targetID)
        let targetState: StoredDownloadState? = target?.state
        #expect(targetState == .paused)
        // The other in-flight record must NOT have been
        // flipped by a global recoverInterrupted().
        let other = try env.store.download(id: otherID)
        let otherState: StoredDownloadState? = other?.state
        #expect(otherState == .downloading)
    }
}

// MARK: - M5 orphan sweep canonicalization

@Suite("Phase 34 M5 orphan sweep symlinks")
struct Phase34SweepTests {
    @Test func referencedPartialViaSymlinkIsKept()
        throws
    {
        let env = try phase34MakeEnvironment()
        defer { env.cleanup() }
        let realDir = env.directory
            .appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(
            at: realDir, withIntermediateDirectories: true
        )
        let linkDir = env.directory
            .appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: linkDir, withDestinationURL: realDir
        )
        let id = UUID()
        let partialName = ".file.bin.fluxora-partial-"
            + id.uuidString.lowercased()
        let partialURL = realDir
            .appendingPathComponent(partialName)
        try Data([0x01]).write(to: partialURL)
        let orphanURL = realDir.appendingPathComponent(
            ".orphan.bin.fluxora-partial-"
                + UUID().uuidString.lowercased()
        )
        try Data([0x02]).write(to: orphanURL)
        let old = Date().addingTimeInterval(-8 * 24 * 3600)
        for url in [partialURL, orphanURL] {
            try FileManager.default.setAttributes(
                [.modificationDate: old],
                ofItemAtPath: url.path
            )
        }
        // Record references the partial through the
        // SYMLINKED directory spelling.
        var record = DownloadRecord(
            id: id,
            url: "https://127.0.0.1:9/file.bin",
            filename: "file.bin",
            destinationDirectory: linkDir.path,
            state: .paused,
            segmentsUsed: 1,
            expectedSHA256: nil
        )
        record.partialPath = linkDir
            .appendingPathComponent(partialName).path
        try env.store.insertDownload(record)

        let engine = ResumableDownloadEngine(store: env.store)
        let deleted = try engine.sweepOrphanPartials(
            in: realDir
        )
        #expect(deleted.count == 1)
        let referencedExists = FileManager.default
            .fileExists(atPath: partialURL.path)
        #expect(referencedExists)
        let orphanExists = FileManager.default
            .fileExists(atPath: orphanURL.path)
        #expect(!orphanExists)
    }
}

// MARK: - M4 segmented pause surface

@Suite("Phase 34 M4 segmented pause")
struct Phase34SegmentedPauseTests {
    @Test func prePausedHandleThrowsPaused() async throws {
        let env = try phase34MakeEnvironment()
        defer { env.cleanup() }
        let url = try #require(
            URL(string: "https://127.0.0.1:9/file.bin")
        )
        let handle = DownloadHandle()
        handle.pause()
        var caught: DownloadError?
        do {
            _ = try await SegmentedDownloadEngine().download(
                url: url,
                toDirectory: env.directory,
                handle: handle
            )
        } catch let error as DownloadError {
            caught = error
        }
        #expect(caught == .paused)
    }
}

// MARK: - Queue basics (H4 non-active, M3 stop)

@Suite("Phase 34 queue priority and stop")
struct Phase34QueueTests {
    @Test func setPriorityWritesWhenNotActive()
        async throws
    {
        let env = try phase34MakeEnvironment()
        defer { env.cleanup() }
        let engine = ResumableDownloadEngine(store: env.store)
        let queue = DownloadQueue(
            engine: engine, maxConcurrent: 1
        )
        let url = try #require(
            URL(string: "https://127.0.0.1:9/file.bin")
        )
        let id = try await queue.enqueue(
            url: url, toDirectory: env.directory
        )
        try await queue.pause(id: id)
        try await queue.setPriority(id: id, priority: 7)
        let record = try env.store.download(id: id)
        let priority: Int? = record?.priority
        #expect(priority == 7)
        await queue.stop()
    }

    @Test func stopLeavesQueueStopped() async throws {
        let env = try phase34MakeEnvironment()
        defer { env.cleanup() }
        let engine = ResumableDownloadEngine(store: env.store)
        let queue = DownloadQueue(
            engine: engine, maxConcurrent: 1
        )
        await queue.start()
        let runningAfterStart = await queue.isRunning
        #expect(runningAfterStart)
        await queue.stop()
        let runningAfterStop = await queue.isRunning
        #expect(!runningAfterStop)
        // Second stop (the reentrant-join path's
        // sibling) must also leave it stopped.
        await queue.stop()
        let runningAfterSecondStop = await queue.isRunning
        #expect(!runningAfterSecondStop)
    }
}
