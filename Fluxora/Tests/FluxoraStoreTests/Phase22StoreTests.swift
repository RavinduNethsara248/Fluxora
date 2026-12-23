import FluxoraStore
import Foundation
import Testing

// Phase 22 store fixes: database lock (M4), atomic
// record+plan (M13), segment-plan tiling validation (M13),
// and owner-only database permissions (M4).

private func phase22StoreTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "fluxora-phase22-store-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true
    )
    return url
}

private func phase22Record(
    id: UUID = UUID(),
    filename: String = "file.bin",
    totalBytes: Int64? = 100
) -> DownloadRecord {
    DownloadRecord(
        id: id,
        url: "https://example.com/file.bin",
        filename: filename,
        destinationDirectory: "/tmp",
        totalBytes: totalBytes,
        etag: "\"v1\"",
        state: .paused,
        segmentsUsed: 2
    )
}

private func phase22Plan(
    id: UUID
) -> [SegmentRecord] {
    [
        SegmentRecord(
            downloadID: id, index: 0, start: 0, end: 40,
            completedBytes: 40, state: .completed
        ),
        SegmentRecord(
            downloadID: id, index: 1, start: 40, end: 100,
            completedBytes: 10, state: .pending
        ),
    ]
}

@Suite("Database lock (M4)")
struct DatabaseLockTests {
    @Test func contentionAndRelease() throws {
        let directory = try phase22StoreTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        let first = DatabaseLock(databaseURL: databaseURL)
        let second = DatabaseLock(databaseURL: databaseURL)
        #expect(first.lockURL.path == databaseURL.path + ".lock")
        #expect(try first.tryAcquire())
        #expect(first.isHeld)
        // Re-acquiring through the holder is a no-op success.
        #expect(try first.tryAcquire())
        // A second instance (as a second process would see)
        // is refused while the first holds the lock.
        #expect(try !second.tryAcquire())
        #expect(!second.isHeld)
        #expect(throws: StoreError.self) {
            try second.acquireOrThrow()
        }
        first.release()
        #expect(!first.isHeld)
        // After release the second instance acquires cleanly.
        try second.acquireOrThrow()
        #expect(second.isHeld)
        second.release()
        // Release is idempotent.
        second.release()
    }

    @Test func lockReleasedOnDeinit() throws {
        let directory = try phase22StoreTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        do {
            let lock = DatabaseLock(databaseURL: databaseURL)
            try lock.acquireOrThrow()
        }
        let next = DatabaseLock(databaseURL: databaseURL)
        #expect(try next.tryAcquire())
        next.release()
    }

    @Test func symlinkLockfileRefused() throws {
        let directory = try phase22StoreTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        let target = directory.appendingPathComponent("victim")
        try Data("keep".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(
            atPath: databaseURL.path + ".lock",
            withDestinationPath: target.path
        )
        let lock = DatabaseLock(databaseURL: databaseURL)
        #expect(throws: StoreError.self) {
            _ = try lock.tryAcquire()
        }
        #expect(try Data(contentsOf: target) == Data("keep".utf8))
    }

    // BUG-08: outcome classification must separate
    // held-by-other from filesystem failure.
    @Test func acquireOutcomeClassification() throws {
        let directory = try phase22StoreTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        let first = DatabaseLock(databaseURL: databaseURL)
        let second = DatabaseLock(databaseURL: databaseURL)
        #expect(first.acquireOutcome() == .acquired)
        #expect(second.acquireOutcome() == .heldByOther)
        first.release()
        #expect(second.acquireOutcome() == .acquired)
        second.release()

        // Symlinked lockfile: filesystem error, not held.
        let target = directory.appendingPathComponent("victim")
        try Data("keep".utf8).write(to: target)
        let blockedURL = directory
            .appendingPathComponent("blocked.sqlite3")
        try FileManager.default.createSymbolicLink(
            atPath: blockedURL.path + ".lock",
            withDestinationPath: target.path
        )
        let blocked = DatabaseLock(databaseURL: blockedURL)
        guard case .filesystemError = blocked.acquireOutcome()
        else {
            Issue.record("expected filesystemError outcome")
            return
        }
        #expect(!blocked.isHeld)
        #expect(try Data(contentsOf: target) == Data("keep".utf8))

        // Parent path is a regular file: filesystem error.
        let parentFile = directory.appendingPathComponent("file")
        try Data("x".utf8).write(to: parentFile)
        let nested = DatabaseLock(
            databaseURL: parentFile
                .appendingPathComponent("db.sqlite3")
        )
        guard case .filesystemError = nested.acquireOutcome()
        else {
            Issue.record("expected filesystemError outcome")
            return
        }
    }
}

@Suite("Segment plan tiling (M13)")
struct SegmentPlanValidatorTests {
    @Test func validPlan() {
        let id = UUID()
        #expect(SegmentPlanValidator.isValid(
            segments: phase22Plan(id: id),
            totalBytes: 100, downloadID: id
        ))
        #expect(SegmentPlanValidator.isValid(
            segments: [SegmentRecord(
                downloadID: id, index: 0, start: 0, end: 5
            )],
            totalBytes: 5
        ))
    }

    @Test func invalidPlans() {
        let id = UUID()
        func segment(
            _ index: Int, _ start: Int64, _ end: Int64,
            completed: Int64 = 0,
            state: StoredSegmentState = .pending,
            owner: UUID? = nil
        ) -> SegmentRecord {
            SegmentRecord(
                downloadID: owner ?? id, index: index,
                start: start, end: end,
                completedBytes: completed, state: state
            )
        }
        let cases: [[SegmentRecord]] = [
            [], // empty
            [segment(0, 1, 100)], // does not start at 0
            [segment(0, 0, 99)], // does not reach total
            [segment(0, 0, 101)], // overshoots total
            [segment(0, 0, 50), segment(1, 60, 100)], // gap
            [segment(0, 0, 60), segment(1, 50, 100)], // overlap
            [segment(1, 0, 50), segment(0, 50, 100)], // unsorted
            [segment(0, 0, 50), segment(0, 50, 100)], // dup index
            [segment(0, 0, 50), segment(2, 50, 100)], // index gap
            [segment(0, 0, 0), segment(1, 0, 100)], // empty seg
            [segment(0, 0, 100, completed: 101)], // over-recorded
            [segment(0, 0, 100, completed: -1)], // negative
            // completed state but short:
            [segment(0, 0, 100, completed: 50, state: .completed)],
            // full bytes but pending state:
            [segment(0, 0, 100, completed: 100, state: .pending)],
            [segment(0, 0, 100, owner: UUID())], // wrong owner
        ]
        for plan in cases {
            #expect(!SegmentPlanValidator.isValid(
                segments: plan, totalBytes: 100, downloadID: id
            ), "plan should be invalid: \(plan)")
        }
        #expect(!SegmentPlanValidator.isValid(
            segments: phase22Plan(id: id), totalBytes: 0
        ))
        #expect(!SegmentPlanValidator.isValid(
            segments: phase22Plan(id: id), totalBytes: 99
        ))
    }
}

@Suite("Atomic record and plan (M13)")
struct SaveRecordAndPlanTests {
    @Test func insertThenUpdateAtomically() throws {
        let directory = try phase22StoreTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try DownloadStore(
            url: directory.appendingPathComponent("db.sqlite3")
        )
        defer { store.close() }
        let id = UUID()
        // Insert path: record and plan land together.
        try store.saveRecordAndPlan(
            phase22Record(id: id), segments: phase22Plan(id: id)
        )
        #expect(try store.download(id: id)?.filename == "file.bin")
        #expect(try store.segments(downloadID: id).count == 2)
        #expect(try store.recordedProgress(downloadID: id) == 50)
        // Update path: renamed record, cleared plan.
        try store.saveRecordAndPlan(
            phase22Record(id: id, filename: "renamed.bin"),
            segments: []
        )
        #expect(
            try store.download(id: id)?.filename == "renamed.bin"
        )
        #expect(try store.segments(downloadID: id).isEmpty)
    }

    @Test func invalidPlanWritesNothing() throws {
        let directory = try phase22StoreTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try DownloadStore(
            url: directory.appendingPathComponent("db.sqlite3")
        )
        defer { store.close() }
        let id = UUID()
        try store.saveRecordAndPlan(
            phase22Record(id: id), segments: phase22Plan(id: id)
        )
        // A non-tiling plan is refused before any write: the
        // old record and old plan survive untouched.
        let badPlan = [SegmentRecord(
            downloadID: id, index: 0, start: 0, end: 10
        )]
        #expect(throws: StoreError.self) {
            try store.saveRecordAndPlan(
                phase22Record(id: id, filename: "evil.bin"),
                segments: badPlan
            )
        }
        #expect(try store.download(id: id)?.filename == "file.bin")
        #expect(try store.segments(downloadID: id).count == 2)
        // Non-empty plan without a total is refused too.
        #expect(throws: StoreError.self) {
            try store.saveRecordAndPlan(
                phase22Record(id: UUID(), totalBytes: nil),
                segments: phase22Plan(id: id)
            )
        }
    }

    @Test func databasePermissionsAreOwnerOnly() throws {
        let directory = try phase22StoreTempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let dbDirectory = directory
            .appendingPathComponent("dbdir", isDirectory: true)
        let databaseURL = dbDirectory
            .appendingPathComponent("db.sqlite3")
        let store = try DownloadStore(url: databaseURL)
        defer { store.close() }
        let dirPermissions = try FileManager.default
            .attributesOfItem(atPath: dbDirectory.path)[
                .posixPermissions
            ] as? NSNumber
        #expect(dirPermissions?.intValue == 0o700)
        let filePermissions = try FileManager.default
            .attributesOfItem(atPath: databaseURL.path)[
                .posixPermissions
            ] as? NSNumber
        #expect(filePermissions?.intValue == 0o600)
    }
}
