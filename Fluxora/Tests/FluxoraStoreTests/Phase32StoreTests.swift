import FluxoraStore
import Foundation
import Testing

// Phase 32 — audit Tests gap (store recovery thin:
// corrupt / newer-schema / hostile names) and H4
// (persist-ordering race flips a completed segment back
// to pending: updateSegmentProgress MAXes bytes but
// overwrites state unconditionally).
//
// Base API verified by grep (phase22 snapshot):
//   DownloadStore.schemaVersion  DownloadStore.swift:30
//   DownloadStore.init(url:)     DownloadStore.swift:54
//   DownloadStore.insertDownload DownloadStore.swift:227
//   DownloadStore.updateSegmentProgress
//                                DownloadStore.swift:477
//   StoreError.unsupportedSchemaVersion
//                                StoreRecords.swift:247
// Expected RED until the H4 fix lands:
//   completedSegmentStateIsMonotonic.
// Corrupt/newer-schema/hostile-name tests pin existing
// fail-closed behaviour as regression guards.

private func phase32StoreDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "fluxora-phase32-store-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true
    )
    return url
}

private func phase32Record(
    filename: String = "file.bin",
    url: String = "https://example.com/file.bin"
) -> DownloadRecord {
    DownloadRecord(
        url: url,
        filename: filename,
        destinationDirectory: "/tmp",
        totalBytes: 100,
        etag: "\"v1\"",
        state: .paused,
        segmentsUsed: 2
    )
}

@Suite("Phase 32 store recovery")
struct Phase32StoreRecoveryTests {
    @Test func garbageDatabaseFileRefused() throws {
        let directory = try phase32StoreDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        let garbage = Data(
            repeating: 0xAB, count: 4_096
        )
        try garbage.write(to: databaseURL)
        #expect(throws: StoreError.self) {
            _ = try DownloadStore(url: databaseURL)
        }
        // Refusal must not "repair" by truncating the
        // user's file away.
        let after = try Data(contentsOf: databaseURL)
        #expect(after == garbage)
    }

    @Test func emptyFileOpensAsFreshDatabase() throws {
        let directory = try phase32StoreDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        try Data().write(to: databaseURL)
        let store = try DownloadStore(url: databaseURL)
        defer { store.close() }
        let version = try store.currentSchemaVersion()
        #expect(version == DownloadStore.schemaVersion)
        let all = try store.allDownloads()
        #expect(all.isEmpty)
    }

    @Test func newerSchemaVersionRefusedNotDowngraded()
        throws
    {
        let directory = try phase32StoreDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        do {
            let store = try DownloadStore(url: databaseURL)
            try store.insertDownload(phase32Record())
            store.close()
        }
        // PRAGMA user_version lives at byte offset 60 of
        // the SQLite header, big-endian. Patch it to a
        // version from the future without needing a
        // SQLite import in the test target.
        var bytes = try Data(contentsOf: databaseURL)
        #expect(bytes.count > 64)
        let future: UInt32 = 99
        bytes[60] = UInt8((future >> 24) & 0xFF)
        bytes[61] = UInt8((future >> 16) & 0xFF)
        bytes[62] = UInt8((future >> 8) & 0xFF)
        bytes[63] = UInt8(future & 0xFF)
        try bytes.write(to: databaseURL)

        #expect(
            throws: StoreError.unsupportedSchemaVersion(99)
        ) {
            _ = try DownloadStore(url: databaseURL)
        }
        // A second attempt still refuses: the first
        // refusal did not silently rewrite/downgrade the
        // database to a version this build accepts.
        #expect(
            throws: StoreError.unsupportedSchemaVersion(99)
        ) {
            _ = try DownloadStore(url: databaseURL)
        }
    }
}

@Suite("Phase 32 store hostile names")
struct Phase32StoreHostileNameTests {
    @Test func hostileFilenamesRoundTripExactly() throws {
        let directory = try phase32StoreDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try DownloadStore(
            url: directory.appendingPathComponent(
                "fluxora.sqlite3"
            )
        )
        defer { store.close() }
        let names: [String] = [
            "x'); DROP TABLE downloads;--",
            "a\"b'c;d--.bin",
            "line\nbreak\ttab.bin",
            "\u{202E}gnp.exe",
            "සිංහල ගොනුව 📁.bin",
            String(repeating: "n", count: 10_000) + ".bin",
            "%s %d {0} \\path\\..\\..\\evil",
        ]
        var ids: [UUID] = []
        for name in names {
            let record = phase32Record(filename: name)
            try store.insertDownload(record)
            ids.append(record.id)
        }
        for (id, name) in zip(ids, names) {
            let fetched = try store.download(id: id)
            let filename: String? = fetched?.filename
            #expect(filename == name, "\(name.prefix(40))")
        }
        // The table survived the injection-shaped names.
        let all = try store.allDownloads()
        #expect(all.count == names.count)
        let extra = phase32Record(filename: "after.bin")
        try store.insertDownload(extra)
        let fetchedExtra = try store.download(id: extra.id)
        #expect(fetchedExtra != nil)
    }

    @Test func hostileURLAndErrorTextRoundTrip() throws {
        let directory = try phase32StoreDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try DownloadStore(
            url: directory.appendingPathComponent(
                "fluxora.sqlite3"
            )
        )
        defer { store.close() }
        var record = phase32Record(
            url: "https://example.com/a?x=';DROP--"
        )
        record.errorDescription =
            "boom'); DELETE FROM segments;-- \u{0007}"
        try store.insertDownload(record)
        let fetched = try store.download(id: record.id)
        let url: String? = fetched?.url
        #expect(url == record.url)
        let errorText: String? = fetched?.errorDescription
        #expect(errorText == record.errorDescription)
    }
}

@Suite("Phase 32 H4 monotonic segment state")
struct Phase32SegmentMonotonicTests {
    private func phase32StoreWithPlan() throws
        -> (DownloadStore, URL, UUID)
    {
        let directory = try phase32StoreDirectory()
        let store = try DownloadStore(
            url: directory.appendingPathComponent(
                "fluxora.sqlite3"
            )
        )
        let record = phase32Record()
        let plan: [SegmentRecord] = [
            SegmentRecord(
                downloadID: record.id, index: 0,
                start: 0, end: 40,
                completedBytes: 0, state: .pending
            ),
            SegmentRecord(
                downloadID: record.id, index: 1,
                start: 40, end: 100,
                completedBytes: 0, state: .pending
            ),
        ]
        try store.saveRecordAndPlan(record, segments: plan)
        return (store, directory, record.id)
    }

    @Test func completedSegmentStateIsMonotonic() throws {
        // H4: the thief completes the segment and persists
        // completed; the victim's late persist (pending,
        // fewer bytes) must not flip it back — bytes are
        // already MAX-guarded, state must be too, or the
        // plan validator rejects the whole partial.
        let (store, directory, id) =
            try phase32StoreWithPlan()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        try store.updateSegmentProgress(
            downloadID: id, index: 0,
            completedBytes: 40, state: .completed
        )
        try store.updateSegmentProgress(
            downloadID: id, index: 0,
            completedBytes: 10, state: .pending
        )
        let segments = try store.segments(downloadID: id)
        #expect(segments.count == 2)
        let first = segments[0]
        #expect(first.completedBytes == 40)
        #expect(first.state == .completed)
        let recorded = try store.recordedProgress(
            downloadID: id
        )
        #expect(recorded == 40)
    }

    @Test func pendingProgressStillAdvances() throws {
        let (store, directory, id) =
            try phase32StoreWithPlan()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        try store.updateSegmentProgress(
            downloadID: id, index: 1,
            completedBytes: 25, state: .pending
        )
        try store.updateSegmentProgress(
            downloadID: id, index: 1,
            completedBytes: 60, state: .completed
        )
        let segments = try store.segments(downloadID: id)
        let second = segments[1]
        #expect(second.completedBytes == 60)
        #expect(second.state == .completed)
    }

    @Test func completedBytesNeverRegress() throws {
        let (store, directory, id) =
            try phase32StoreWithPlan()
        defer {
            store.close()
            try? FileManager.default.removeItem(at: directory)
        }
        try store.updateSegmentProgress(
            downloadID: id, index: 0,
            completedBytes: 30, state: .pending
        )
        try store.updateSegmentProgress(
            downloadID: id, index: 0,
            completedBytes: 5, state: .pending
        )
        let segments = try store.segments(downloadID: id)
        #expect(segments[0].completedBytes == 30)
        #expect(segments[0].state == .pending)
    }
}

// MARK: - Specialist B additions

@Suite("Phase 32 H4 clamp and early-completion")
struct Phase32BSegmentClampTests {
    @Test func bytesClampedAndStateDerived() throws {
        let directory = try phase32StoreDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try DownloadStore(
            url: directory.appendingPathComponent(
                "fluxora.sqlite3"
            )
        )
        defer { store.close() }
        let record = phase32Record()
        try store.saveRecordAndPlan(record, segments: [
            SegmentRecord(
                downloadID: record.id, index: 0,
                start: 0, end: 40, state: .pending
            ),
            SegmentRecord(
                downloadID: record.id, index: 1,
                start: 40, end: 100, state: .pending
            ),
        ])
        // Claiming completion early cannot create a
        // completed-but-short row.
        try store.updateSegmentProgress(
            downloadID: record.id, index: 0,
            completedBytes: 10, state: .completed
        )
        var segments = try store.segments(
            downloadID: record.id
        )
        #expect(segments[0].completedBytes == 10)
        #expect(segments[0].state == .pending)
        // Over-length bytes clamp to the segment length
        // and complete it.
        try store.updateSegmentProgress(
            downloadID: record.id, index: 0,
            completedBytes: 999, state: .pending
        )
        segments = try store.segments(downloadID: record.id)
        #expect(segments[0].completedBytes == 40)
        #expect(segments[0].state == .completed)
        #expect(SegmentPlanValidator.isValid(
            segments: [
                segments[0],
                SegmentRecord(
                    downloadID: record.id, index: 1,
                    start: 40, end: 100,
                    completedBytes: 60, state: .completed
                ),
            ],
            totalBytes: 100,
            downloadID: record.id
        ))
    }

    @Test func invalidRecordRejected() throws {
        let directory = try phase32StoreDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try DownloadStore(
            url: directory.appendingPathComponent(
                "fluxora.sqlite3"
            )
        )
        defer { store.close() }
        var record = phase32Record()
        record.totalBytes = -5
        #expect(throws: StoreError.self) {
            try store.insertDownload(record)
        }
        record.totalBytes = 100
        record.segmentsUsed = 100_000
        #expect(throws: StoreError.self) {
            try store.insertDownload(record)
        }
    }
}
