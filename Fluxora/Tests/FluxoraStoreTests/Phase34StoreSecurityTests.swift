import Darwin
import FluxoraStore
import Foundation
import Testing

// Phase 34 (specialist B): HIGH-S1 database/WAL
// permissions race + L4 query-by-state API.
// Temp directories only.

@Suite("Phase 34 store permissions + queries")
struct Phase34StoreSecurityTests {
    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-phase34-store-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true
        )
        return url
    }

    private func permissions(ofPath path: String) -> Int? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Int(info.st_mode & 0o777)
    }

    private func record(
        state: StoredDownloadState,
        partialPath: String? = nil
    ) -> DownloadRecord {
        DownloadRecord(
            url: "https://example.com/file.bin",
            filename: "file.bin",
            destinationDirectory: "/tmp",
            partialPath: partialPath,
            state: state,
            segmentsUsed: 1
        )
    }

    @Test func databaseAndDirectoryOwnerOnly() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        // Pre-existing loose directory must be
        // tightened before sqlite creates anything.
        _ = chmod(directory.path, mode_t(0o755))
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        let store = try DownloadStore(url: databaseURL)
        defer { store.close() }
        try store.insertDownload(record(state: .queued))
        #expect(permissions(ofPath: directory.path) == 0o700)
        #expect(
            permissions(ofPath: databaseURL.path) == 0o600
        )
        for suffix in ["-wal", "-shm"] {
            if let mode = permissions(
                ofPath: databaseURL.path + suffix
            ) {
                #expect(mode == 0o600)
            }
        }
    }

    @Test func existingLooseDatabaseTightened() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        do {
            let store = try DownloadStore(url: databaseURL)
            try store.insertDownload(record(state: .paused))
            store.close()
        }
        _ = chmod(databaseURL.path, mode_t(0o644))
        let reopened = try DownloadStore(url: databaseURL)
        defer { reopened.close() }
        #expect(
            permissions(ofPath: databaseURL.path) == 0o600
        )
        #expect(try reopened.allDownloads().count == 1)
    }

    @Test func symlinkedDatabaseRefused() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let victim = directory
            .appendingPathComponent("victim.txt")
        try Data("victim".utf8).write(to: victim)
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        try FileManager.default.createSymbolicLink(
            at: databaseURL, withDestinationURL: victim
        )
        #expect(throws: StoreError.self) {
            _ = try DownloadStore(url: databaseURL)
        }
        #expect(
            try String(contentsOf: victim, encoding: .utf8)
                == "victim"
        )
    }

    @Test func downloadsInStatesFilters() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try DownloadStore(
            url: directory
                .appendingPathComponent("fluxora.sqlite3")
        )
        defer { store.close() }
        try store.insertDownload(record(state: .paused))
        try store.insertDownload(record(state: .queued))
        try store.insertDownload(record(state: .completed))
        let paused = try store.downloads(inStates: [.paused])
        #expect(paused.count == 1)
        #expect(paused.first?.state == .paused)
        let active = try store.downloads(
            inStates: [.queued, .paused, .paused]
        )
        #expect(active.count == 2)
        #expect(try store.downloads(inStates: []).isEmpty)
    }

    @Test func referencedPartialPaths() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try DownloadStore(
            url: directory
                .appendingPathComponent("fluxora.sqlite3")
        )
        defer { store.close() }
        try store.insertDownload(record(
            state: .paused, partialPath: "/tmp/.a.partial"
        ))
        try store.insertDownload(record(state: .completed))
        #expect(
            try store.referencedPartialPaths()
                == ["/tmp/.a.partial"]
        )
    }
}
