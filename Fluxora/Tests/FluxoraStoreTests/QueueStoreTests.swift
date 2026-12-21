import FluxoraStore
import Foundation
import SQLite3
import Testing

// Phase 6 store tests: queue columns (schema v2), ordering, and
// the v1 -> v2 migration. The migration test builds a genuine v1
// database with raw SQLite (exact Phase 5 schema + user_version
// 1 + a row), then opens it with DownloadStore and proves the
// row survives with queue defaults and a backfilled sequence.

@Suite("Queue store")
struct QueueStoreTests {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-queue-store-tests-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        return directory
    }

    private func record(
        filename: String,
        priority: Int = 0,
        state: StoredDownloadState = .queued,
        scheduledStartAt: Date? = nil,
        retryCount: Int = 0,
        nextRetryAt: Date? = nil
    ) -> DownloadRecord {
        DownloadRecord(
            url: "https://example.com/\(filename)",
            filename: filename,
            destinationDirectory: "/tmp/downloads",
            state: state,
            segmentsUsed: 4,
            priority: priority,
            scheduledStartAt: scheduledStartAt,
            retryCount: retryCount,
            nextRetryAt: nextRetryAt
        )
    }

    @Test func queueFieldsRoundtripAndDefaults() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try DownloadStore(
            url: directory.appendingPathComponent("fluxora.sqlite3")
        )
        defer { store.close() }
        #expect(try store.currentSchemaVersion() == 2)
        #expect(DownloadStore.schemaVersion == 2)

        let scheduled = Date(timeIntervalSince1970: 1_800_000_000)
        let retry = Date(timeIntervalSince1970: 1_800_000_600)
        let full = record(
            filename: "full.zip", priority: 7,
            scheduledStartAt: scheduled, retryCount: 2,
            nextRetryAt: retry
        )
        try store.insertDownload(full)
        let loaded = try #require(try store.download(id: full.id))
        #expect(loaded.priority == 7)
        #expect(loaded.queueSequence > 0)
        #expect(abs((loaded.scheduledStartAt?.timeIntervalSince1970 ?? 0)
            - scheduled.timeIntervalSince1970) < 0.001)
        #expect(loaded.retryCount == 2)
        #expect(abs((loaded.nextRetryAt?.timeIntervalSince1970 ?? 0)
            - retry.timeIntervalSince1970) < 0.001)
        #expect(loaded.queueEligibleAt == retry)
        #expect(!loaded.isQueueEligible(
            at: Date(timeIntervalSince1970: 1_800_000_300)
        ))
        #expect(loaded.isQueueEligible(at: retry))

        // Defaults: priority 0, no schedule/retry, later sequence.
        let plain = record(filename: "plain.zip")
        try store.insertDownload(plain)
        let loadedPlain = try #require(try store.download(id: plain.id))
        #expect(loadedPlain.priority == 0)
        #expect(loadedPlain.scheduledStartAt == nil)
        #expect(loadedPlain.retryCount == 0)
        #expect(loadedPlain.nextRetryAt == nil)
        #expect(loadedPlain.queueSequence > loaded.queueSequence)
        #expect(loadedPlain.isQueueEligible())
    }

    @Test func queuedDownloadsOrdering() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try DownloadStore(
            url: directory.appendingPathComponent("fluxora.sqlite3")
        )
        defer { store.close() }

        let lowFirst = record(filename: "low1.zip", priority: 0)
        let high = record(filename: "high.zip", priority: 10)
        let lowSecond = record(filename: "low2.zip", priority: 0)
        let pausedHigh = record(
            filename: "paused.zip", priority: 99, state: .paused
        )
        // Insert in an order that would scramble createdAt ties;
        // queueSequence must preserve FIFO within priority.
        for item in [lowFirst, high, lowSecond, pausedHigh] {
            try store.insertDownload(item)
        }
        let queued = try store.queuedDownloads()
        #expect(queued.map(\.id) == [high.id, lowFirst.id, lowSecond.id])
    }

    @Test func queueFieldsSurviveReopen() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent(
            "fluxora.sqlite3"
        )
        let scheduled = Date(timeIntervalSince1970: 1_900_000_000)
        let item = record(
            filename: "later.zip", priority: -2,
            scheduledStartAt: scheduled, retryCount: 1
        )
        do {
            let store = try DownloadStore(url: databaseURL)
            try store.insertDownload(item)
            store.close()
        }
        let reopened = try DownloadStore(url: databaseURL)
        defer { reopened.close() }
        let loaded = try #require(try reopened.download(id: item.id))
        #expect(loaded.priority == -2)
        #expect(loaded.retryCount == 1)
        #expect(abs((loaded.scheduledStartAt?.timeIntervalSince1970 ?? 0)
            - scheduled.timeIntervalSince1970) < 0.001)
    }

    @Test func migrationV1ToV2PreservesRows() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent(
            "fluxora.sqlite3"
        )
        let legacyID = UUID()

        // Build a genuine Phase 5 (schema v1) database by hand.
        var db: OpaquePointer?
        #expect(sqlite3_open(databaseURL.path, &db) == SQLITE_OK)
        let handle = try #require(db)
        func exec(_ sql: String) {
            #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
        }
        exec("""
            CREATE TABLE downloads (
                id TEXT PRIMARY KEY,
                url TEXT NOT NULL,
                final_url TEXT,
                filename TEXT NOT NULL,
                destination_directory TEXT NOT NULL,
                partial_path TEXT,
                final_path TEXT,
                total_bytes INTEGER,
                etag TEXT,
                last_modified TEXT,
                state TEXT NOT NULL,
                segments_used INTEGER NOT NULL,
                expected_sha256 TEXT,
                sha256_hex TEXT,
                created_at REAL NOT NULL,
                updated_at REAL NOT NULL,
                error_description TEXT
            );
            """)
        exec("""
            CREATE TABLE segments (
                download_id TEXT NOT NULL
                    REFERENCES downloads(id) ON DELETE CASCADE,
                idx INTEGER NOT NULL,
                start INTEGER NOT NULL,
                end INTEGER NOT NULL,
                completed_bytes INTEGER NOT NULL,
                state TEXT NOT NULL,
                PRIMARY KEY (download_id, idx)
            );
            """)
        exec("""
            INSERT INTO downloads VALUES (
                '\(legacyID.uuidString)',
                'https://example.com/legacy.zip', NULL,
                'legacy.zip', '/tmp/downloads',
                '/tmp/downloads/.legacy.zip.fluxora-partial-x', NULL,
                1048576, '"etag-1"', NULL, 'paused', 4, NULL, NULL,
                1700000000.0, 1700000100.0, 'network error: boom'
            );
            """)
        exec("""
            INSERT INTO segments VALUES (
                '\(legacyID.uuidString)', 0, 0, 1048576, 524288,
                'pending'
            );
            """)
        exec("PRAGMA user_version = 1;")
        sqlite3_close(handle)

        // Opening with the Phase 6 store migrates in place.
        let store = try DownloadStore(url: databaseURL)
        defer { store.close() }
        #expect(try store.currentSchemaVersion() == 2)

        let migrated = try #require(try store.download(id: legacyID))
        #expect(migrated.filename == "legacy.zip")
        #expect(migrated.state == .paused)
        #expect(migrated.totalBytes == 1_048_576)
        #expect(migrated.etag == "\"etag-1\"")
        #expect(migrated.errorDescription == "network error: boom")
        // Queue defaults applied, sequence backfilled from rowid.
        #expect(migrated.priority == 0)
        #expect(migrated.queueSequence > 0)
        #expect(migrated.scheduledStartAt == nil)
        #expect(migrated.retryCount == 0)
        #expect(migrated.nextRetryAt == nil)
        // Segment rows untouched.
        let segments = try store.segments(downloadID: legacyID)
        #expect(segments.count == 1)
        #expect(segments.first?.completedBytes == 524_288)

        // Queue fields are writable after migration, and new
        // inserts continue the sequence after the legacy row.
        var updated = migrated
        updated.priority = 5
        updated.state = .queued
        try store.updateDownload(updated)
        let fresh = record(filename: "fresh.zip")
        try store.insertDownload(fresh)
        let queued = try store.queuedDownloads()
        #expect(queued.map(\.filename) == ["legacy.zip", "fresh.zip"])
        #expect(queued.first?.priority == 5)
        #expect((queued.last?.queueSequence ?? 0)
            > (queued.first?.queueSequence ?? 0))
    }
}
