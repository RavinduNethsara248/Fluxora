import Darwin
import FluxoraStore
import Foundation
import Testing

// BUG-04 regression tests: a user-chosen --db directory
// (preserveExisting) must not be chmodded when it already
// exists; Fluxora's own files stay owner-only, a leaf we
// create is 0700, and the dedicated default still tightens.

@Suite("BUG-04 database directory policy")
struct Bug04DirectoryPolicyTests {
    private func makeParent() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-bug04-\(UUID().uuidString)",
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

    @Test func preserveExistingKeepsSharedDirectoryMode()
        throws
    {
        let directory = try makeParent()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        _ = chmod(directory.path, mode_t(0o775))
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")

        let lock = DatabaseLock(
            databaseURL: databaseURL,
            directoryPolicy: .preserveExisting
        )
        #expect(try lock.tryAcquire())
        let store = try DownloadStore(
            url: databaseURL,
            directoryPolicy: .preserveExisting
        )
        defer { store.close() }

        #expect(permissions(ofPath: directory.path) == 0o775)
        #expect(
            permissions(ofPath: databaseURL.path) == 0o600
        )
        #expect(
            permissions(ofPath: databaseURL.path + ".lock")
                == 0o600
        )
    }

    @Test func preserveExistingCreatesLeafOwnerOnly()
        throws
    {
        let parent = try makeParent()
        defer {
            try? FileManager.default.removeItem(at: parent)
        }
        let leaf = parent.appendingPathComponent(
            "nested", isDirectory: true
        )
        let databaseURL = leaf
            .appendingPathComponent("fluxora.sqlite3")
        let store = try DownloadStore(
            url: databaseURL,
            directoryPolicy: .preserveExisting
        )
        defer { store.close() }
        #expect(permissions(ofPath: leaf.path) == 0o700)
        #expect(
            permissions(ofPath: databaseURL.path) == 0o600
        )
    }

    @Test func dedicatedStillTightensExistingDirectory()
        throws
    {
        let directory = try makeParent()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        _ = chmod(directory.path, mode_t(0o755))
        let databaseURL = directory
            .appendingPathComponent("fluxora.sqlite3")
        let lock = DatabaseLock(databaseURL: databaseURL)
        #expect(try lock.tryAcquire())
        #expect(permissions(ofPath: directory.path) == 0o700)
    }

    @Test func lockRefusesSymlinkedLeafBothPolicies()
        throws
    {
        for policy in [
            DatabaseDirectoryPolicy.dedicated,
            .preserveExisting,
        ] {
            let parent = try makeParent()
            defer {
                try? FileManager.default.removeItem(at: parent)
            }
            let target = parent.appendingPathComponent(
                "target", isDirectory: true
            )
            try FileManager.default.createDirectory(
                at: target, withIntermediateDirectories: true
            )
            let leaf = parent.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(
                at: leaf, withDestinationURL: target
            )
            let lock = DatabaseLock(
                databaseURL: leaf.appendingPathComponent(
                    "fluxora.sqlite3"
                ),
                directoryPolicy: policy
            )
            #expect(throws: StoreError.self) {
                _ = try lock.tryAcquire()
            }
            // Nothing may be created inside the target.
            #expect(
                try FileManager.default
                    .contentsOfDirectory(atPath: target.path)
                    .isEmpty
            )
        }
    }

    @Test func preserveExistingRefusesSymlinkedLeaf()
        throws
    {
        let parent = try makeParent()
        defer {
            try? FileManager.default.removeItem(at: parent)
        }
        let target = parent.appendingPathComponent(
            "target", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: target, withIntermediateDirectories: true
        )
        let leaf = parent.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(
            at: leaf, withDestinationURL: target
        )
        #expect(throws: StoreError.self) {
            _ = try DownloadStore(
                url: leaf.appendingPathComponent(
                    "fluxora.sqlite3"
                ),
                directoryPolicy: .preserveExisting
            )
        }
    }
}
