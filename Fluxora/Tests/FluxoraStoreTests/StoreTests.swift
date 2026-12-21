import FluxoraStore
import Foundation
import Testing

// Phase 5 store tests: SQLite persistence in a temporary directory.
// No network. Each test gets its own database file.

@Suite("Download store")
struct StoreTests {
    private func makeStore() throws -> (store: DownloadStore, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-store-tests-\(UUID().uuidString)", isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let store = try DownloadStore(
            url: directory.appendingPathComponent("fluxora.sqlite3")
        )
        return (store, directory)
    }

    private func sampleRecord(
        state: StoredDownloadState = .queued
    ) -> DownloadRecord {
        DownloadRecord(
            url: "https://example.com/file.zip",
            finalURL: "https://cdn.example.com/file.zip",
            filename: "file.zip",
            destinationDirectory: "/tmp/downloads",
            partialPath: "/tmp/downloads/.file.zip.fluxora-partial-x",
            totalBytes: 1_048_576,
            etag: "\"etag-42-v1-1048576\"",
            state: state,
            segmentsUsed: 4,
            expectedSHA256: String(repeating: "a", count: 64)
        )
    }

    @Test func createOpenSchemaVersion() throws {
        let (store, directory) = try makeStore()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        #expect(try store.currentSchemaVersion() == DownloadStore.schemaVersion)
        #expect(try store.allDownloads().isEmpty)
    }

    @Test func downloadCRUDRoundtrip() throws {
        let (store, directory) = try makeStore()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let record = sampleRecord()
        try store.insertDownload(record)

        let loaded = try store.download(id: record.id)
        #expect(loaded?.id == record.id)
        #expect(loaded?.url == record.url)
        #expect(loaded?.finalURL == record.finalURL)
        #expect(loaded?.filename == "file.zip")
        #expect(loaded?.totalBytes == 1_048_576)
        #expect(loaded?.etag == "\"etag-42-v1-1048576\"")
        #expect(loaded?.state == .queued)
        #expect(loaded?.segmentsUsed == 4)
        #expect(loaded?.expectedSHA256 == record.expectedSHA256)
        // Dates survive as epoch REALs (sub-second precision kept).
        #expect(abs((loaded?.createdAt.timeIntervalSince1970 ?? 0)
            - record.createdAt.timeIntervalSince1970) < 0.001)

        var updated = record
        updated.state = .paused
        updated.errorDescription = "network error: boom"
        try store.updateDownload(updated)
        let reloaded = try store.download(id: record.id)
        #expect(reloaded?.state == .paused)
        #expect(reloaded?.errorDescription == "network error: boom")
        #expect((reloaded?.updatedAt ?? .distantPast) >= record.updatedAt)

        try store.deleteDownload(id: record.id)
        #expect(try store.download(id: record.id) == nil)
        #expect(try store.allDownloads().isEmpty)
    }

    @Test func optionalFieldsRoundtripAsNil() throws {
        let (store, directory) = try makeStore()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let record = DownloadRecord(
            url: "https://example.com/unknown",
            filename: "unknown",
            destinationDirectory: "/tmp/downloads"
        )
        try store.insertDownload(record)
        let loaded = try store.download(id: record.id)
        #expect(loaded?.totalBytes == nil)
        #expect(loaded?.etag == nil)
        #expect(loaded?.partialPath == nil)
        #expect(loaded?.finalPath == nil)
        #expect(loaded?.sha256Hex == nil)
        #expect(loaded?.errorDescription == nil)
    }

    @Test func segmentPlanAndProgress() throws {
        let (store, directory) = try makeStore()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let record = sampleRecord(state: .downloading)
        try store.insertDownload(record)
        let plan = (0..<4).map { index in
            SegmentRecord(
                downloadID: record.id,
                index: index,
                start: Int64(index) * 262_144,
                end: Int64(index + 1) * 262_144
            )
        }
        try store.replaceSegments(downloadID: record.id, segments: plan)
        #expect(try store.segments(downloadID: record.id) == plan)
        #expect(try store.recordedProgress(downloadID: record.id) == 0)

        try store.updateSegmentProgress(
            downloadID: record.id, index: 0,
            completedBytes: 262_144, state: .completed
        )
        try store.updateSegmentProgress(
            downloadID: record.id, index: 1,
            completedBytes: 100_000, state: .pending
        )
        #expect(try store.recordedProgress(downloadID: record.id) == 362_144)
        let segments = try store.segments(downloadID: record.id)
        #expect(segments[0].state == .completed)
        #expect(segments[0].isComplete)
        #expect(segments[1].resumeOffset == 262_144 + 100_000)
        #expect(segments[2].completedBytes == 0)

        // Progress never regresses within a plan, even if a late
        // throttled update arrives with a smaller value.
        try store.updateSegmentProgress(
            downloadID: record.id, index: 1,
            completedBytes: 50_000, state: .pending
        )
        #expect(try store.segments(downloadID: record.id)[1]
            .completedBytes == 100_000)

        // Replacing the plan resets progress atomically.
        try store.replaceSegments(downloadID: record.id, segments: plan)
        #expect(try store.recordedProgress(downloadID: record.id) == 0)
    }

    @Test func deleteCascadesSegments() throws {
        let (store, directory) = try makeStore()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let record = sampleRecord()
        try store.insertDownload(record)
        try store.replaceSegments(downloadID: record.id, segments: [
            SegmentRecord(
                downloadID: record.id, index: 0, start: 0, end: 100
            ),
        ])
        try store.deleteDownload(id: record.id)
        #expect(try store.segments(downloadID: record.id).isEmpty)
    }

    @Test func recoverInterruptedFlipsToPaused() throws {
        let (store, directory) = try makeStore()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let downloading = sampleRecord(state: .downloading)
        let verifying = sampleRecord(state: .verifying)
        let paused = sampleRecord(state: .paused)
        let completed = sampleRecord(state: .completed)
        for record in [downloading, verifying, paused, completed] {
            try store.insertDownload(record)
        }

        let recovered = try store.recoverInterrupted()
        #expect(Set(recovered.map(\.id)) == [downloading.id, verifying.id])
        #expect(recovered.allSatisfy { $0.state == .paused })
        #expect(try store.download(id: downloading.id)?.state == .paused)
        #expect(try store.download(id: verifying.id)?.state == .paused)
        #expect(try store.download(id: paused.id)?.state == .paused)
        #expect(try store.download(id: completed.id)?.state == .completed)

        // Idempotent: nothing left to recover.
        #expect(try store.recoverInterrupted().isEmpty)
    }

    @Test func reopenPersistence() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-store-tests-\(UUID().uuidString)", isDirectory: true
            )
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("fluxora.sqlite3")
        let record = sampleRecord(state: .paused)

        do {
            let store = try DownloadStore(url: databaseURL)
            try store.insertDownload(record)
            try store.replaceSegments(downloadID: record.id, segments: [
                SegmentRecord(
                    downloadID: record.id, index: 0, start: 0,
                    end: 524_288, completedBytes: 123_456
                ),
                SegmentRecord(
                    downloadID: record.id, index: 1, start: 524_288,
                    end: 1_048_576, completedBytes: 524_288,
                    state: .completed
                ),
            ])
            store.close()
        }

        // A brand-new instance on the same file sees everything:
        // this is the crash-recovery / relaunch path.
        let reopened = try DownloadStore(url: databaseURL)
        defer { reopened.close() }
        #expect(try reopened.currentSchemaVersion()
            == DownloadStore.schemaVersion)
        #expect(try reopened.download(id: record.id)?.state == .paused)
        #expect(try reopened.recordedProgress(downloadID: record.id)
            == 123_456 + 524_288)
    }

    @Test func idPrefixLookup() throws {
        let (store, directory) = try makeStore()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let record = sampleRecord()
        try store.insertDownload(record)
        let prefix = String(record.id.uuidString.prefix(8))
        #expect(try store.downloads(idPrefix: prefix).map(\.id) == [record.id])
        #expect(try store.downloads(idPrefix: prefix.lowercased())
            .map(\.id) == [record.id])
        #expect(try store.downloads(idPrefix: "zzzz").isEmpty)
        #expect(try store.downloads(idPrefix: "").isEmpty)
        #expect(try store.downloads(idPrefix: "%").isEmpty)
    }

    @Test func concurrentProgressUpdates() async throws {
        let (store, directory) = try makeStore()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let record = sampleRecord(state: .downloading)
        try store.insertDownload(record)
        let plan = (0..<8).map { index in
            SegmentRecord(
                downloadID: record.id,
                index: index,
                start: Int64(index) * 1000,
                end: Int64(index + 1) * 1000
            )
        }
        try store.replaceSegments(downloadID: record.id, segments: plan)

        // Parallel writers (like concurrent segment delegates)
        // must serialize cleanly: no crash, no lost final values.
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    for step in stride(from: 100, through: 1000, by: 100) {
                        try? store.updateSegmentProgress(
                            downloadID: record.id,
                            index: index,
                            completedBytes: Int64(step),
                            state: step == 1000 ? .completed : .pending
                        )
                    }
                }
            }
        }
        #expect(try store.recordedProgress(downloadID: record.id) == 8000)
        #expect(try store.segments(downloadID: record.id)
            .allSatisfy { $0.isComplete })
    }

    @Test func closedStoreThrows() throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        store.close()
        store.close() // idempotent
        #expect(throws: StoreError.self) {
            _ = try store.allDownloads()
        }
    }

    @Test func listOrderingMostRecentFirst() throws {
        let (store, directory) = try makeStore()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let first = sampleRecord()
        let second = sampleRecord()
        try store.insertDownload(first)
        try store.insertDownload(second)
        // Touching the first makes it most recent.
        var touched = first
        touched.state = .paused
        try store.updateDownload(touched)
        let all = try store.allDownloads()
        #expect(all.first?.id == first.id)
        #expect(all.count == 2)
    }
}
