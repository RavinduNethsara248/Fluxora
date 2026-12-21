import Darwin
import FluxoraEngine
import Foundation
import Testing

// Phase 32 (specialist A): quarantine-all with
// containment. Temp directories only.

@Suite("Phase 32 quarantine all")
struct Phase32QuarantineTests {
    private func makeTree() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-phase32-\(UUID().uuidString)",
                isDirectory: true
            )
        let sub = root.appendingPathComponent(
            "album", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: sub, withIntermediateDirectories: true
        )
        try Data("a".utf8).write(
            to: sub.appendingPathComponent("one.mp3")
        )
        try Data("b".utf8).write(
            to: sub.appendingPathComponent("two.mp3")
        )
        try Data("c".utf8).write(
            to: root.appendingPathComponent("top.txt")
        )
        return root
    }

    private func hasQuarantine(_ url: URL) -> Bool {
        getxattr(
            url.path, Quarantine.attributeName,
            nil, 0, 0, XATTR_NOFOLLOW
        ) > 0
    }

    @Test func marksEveryFileInTree() throws {
        let root = try makeTree()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let album = root.appendingPathComponent(
            "album", isDirectory: true
        )
        let marked = Quarantine.applyAll(
            to: [album.path],
            containedIn: root
        )
        #expect(marked == 2)
        #expect(hasQuarantine(
            album.appendingPathComponent("one.mp3")
        ))
        #expect(hasQuarantine(
            album.appendingPathComponent("two.mp3")
        ))
    }

    @Test func outsidePathsSkipped() throws {
        let root = try makeTree()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let outside = FileManager.default
            .temporaryDirectory
            .appendingPathComponent(
                "fluxora-phase32-out-\(UUID().uuidString).txt"
            )
        try Data("x".utf8).write(to: outside)
        defer {
            try? FileManager.default.removeItem(at: outside)
        }
        let marked = Quarantine.applyAll(
            to: [outside.path, "../escape.txt"],
            containedIn: root
        )
        #expect(marked == 0)
        #expect(!hasQuarantine(outside))
    }

    @Test func symlinkNotFollowed() throws {
        let root = try makeTree()
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        let outside = FileManager.default
            .temporaryDirectory
            .appendingPathComponent(
                "fluxora-phase32-link-\(UUID().uuidString).txt"
            )
        try Data("x".utf8).write(to: outside)
        defer {
            try? FileManager.default.removeItem(at: outside)
        }
        let link = root.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: outside
        )
        let marked = Quarantine.applyAll(
            to: [root.path],
            containedIn: root
        )
        // top.txt + album/one + album/two; link skipped.
        #expect(marked == 3)
        #expect(!hasQuarantine(outside))
    }
}
