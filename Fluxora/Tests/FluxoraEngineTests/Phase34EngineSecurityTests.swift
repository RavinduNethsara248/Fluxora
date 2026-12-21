import Darwin
import Foundation
import Testing

@testable import FluxoraEngine

// Phase 34 (specialist B): engine security/perf claims
// H1, H2 helper, H3, L3, LOW-1. Temp directories only;
// no network (resolver is injected / literal hosts).

@Suite("Phase 34 H1 host classification")
struct Phase34HostClassificationTests {
    @Test func leadingZeroSingleIntegerFailsClosed() {
        // 01200000001 is 10.0.0.1 in octal to
        // inet_aton; decimal parsing read the public
        // 71.139.202.1 before Phase 34.
        #expect(RedirectValidator.isPrivateOrLoopback(
            host: "01200000001"
        ))
        // 127.0.0.1 octal spelling (already failed
        // closed via UInt32 overflow; pinned).
        #expect(RedirectValidator.isPrivateOrLoopback(
            host: "017700000001"
        ))
        #expect(!RedirectValidator.needsResolution(
            host: "01200000001"
        ))
        // Unambiguous spellings keep their meaning.
        #expect(RedirectValidator.isPrivateOrLoopback(
            host: "2130706433" // 127.0.0.1 decimal
        ))
        #expect(RedirectValidator.isPrivateOrLoopback(
            host: "0x7f000001"
        ))
        #expect(!RedirectValidator.isPrivateOrLoopback(
            host: "134744072" // 8.8.8.8 decimal
        ))
        #expect(RedirectValidator.isPrivateOrLoopback(
            host: "0" // 0.0.0.0, otherNonPublic
        ))
    }

    @Test func embeddedIPv4HexFormsClassified() {
        for host in [
            "::7f00:1", // compatible 127.0.0.1
            "::ffff:0:7f00:1", // translated
            "::ffff:7f00:1", // mapped (already worked)
            "64:ff9b:1::7f00:1", // local-use NAT64, low
            "64:ff9b:1:7f00:1::", // local-use NAT64, /48
            "64:ff9b::7f00:1", // well-known NAT64
            "::a00:1", // compatible 10.0.0.1
            "::ffff:0:127.0.0.1", // translated, dotted
            "64:ff9b:1::127.0.0.1", // local NAT64, dotted
        ] {
            #expect(
                RedirectValidator.isPrivateOrLoopback(
                    host: host
                ),
                "\(host) must be non-public"
            )
        }
        // Embedded public stays public.
        #expect(!RedirectValidator.isPrivateOrLoopback(
            host: "::808:808" // 8.8.8.8
        ))
        #expect(!RedirectValidator.isPrivateOrLoopback(
            host: "64:ff9b::808:808"
        ))
        #expect(!RedirectValidator.isPrivateOrLoopback(
            host: "2606:4700:4700::1111"
        ))
    }

    @Test func redirectToEmbeddedLoopbackBlocked() throws {
        let initial = try #require(
            URL(string: "https://example.com/file.bin")
        )
        for target in [
            "https://[::7f00:1]/file.bin",
            "https://[::ffff:0:7f00:1]/file.bin",
            "https://[64:ff9b:1::7f00:1]/file.bin",
            "https://01200000001/file.bin",
        ] {
            let to = try #require(URL(string: target))
            #expect(
                !RedirectValidator.validateRedirect(
                    from: initial, to: to, initial: initial
                ),
                "\(target) must be blocked"
            )
        }
    }
}

@Suite("Phase 34 H2 pre-connect gate helper")
struct Phase34RequireResolvedHostTests {
    @Test func literalLoopbackFromPublicInitialThrows()
        async throws
    {
        let initial = try #require(
            URL(string: "https://example.com/file.bin")
        )
        let target = try #require(
            URL(string: "https://127.0.0.1/file.bin")
        )
        await #expect(throws: DownloadError.self) {
            try await RedirectValidator.requireResolvedHost(
                url: target, initialURL: initial
            )
        }
    }

    @Test func literalSameClassAllowed() async throws {
        // User typed the LAN literal themselves.
        let url = try #require(
            URL(string: "http://192.168.1.10/file.bin")
        )
        try await RedirectValidator.requireResolvedHost(
            url: url, initialURL: url
        )
    }

    @Test func embeddedLoopbackLiteralBlocked() async throws {
        let initial = try #require(
            URL(string: "https://example.com/file.bin")
        )
        let target = try #require(
            URL(string: "https://[::7f00:1]/file.bin")
        )
        await #expect(throws: DownloadError.self) {
            try await RedirectValidator.requireResolvedHost(
                url: target, initialURL: initial
            )
        }
    }
}

@Suite("Phase 34 H3/L3 finalize")
struct Phase34FinalizeTests {
    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-phase34-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true
        )
        return url
    }

    private func permissions(of url: URL) -> Int? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return Int(info.st_mode & 0o777)
    }

    private func hasQuarantine(_ url: URL) -> Bool {
        getxattr(
            url.path, Quarantine.attributeName,
            nil, 0, 0, XATTR_NOFOLLOW
        ) > 0
    }

    @Test func finalizeMarksAndChmodsBeforeLink()
        throws
    {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let partial = directory
            .appendingPathComponent(".file.bin.partial")
        try Data("payload".utf8).write(to: partial)
        _ = chmod(partial.path, mode_t(0o600))
        let candidate = directory
            .appendingPathComponent("file.bin")
        // No post-move Quarantine.apply here: the mark
        // and 0644 must already be on the inode when
        // the final name appears (H3).
        let moved = try FinalizeMove.moveWithoutOverwriting(
            partialURL: partial, candidateURL: candidate
        )
        #expect(moved)
        #expect(hasQuarantine(candidate))
        #expect(permissions(of: candidate) == 0o644)
        #expect(!FileManager.default.fileExists(
            atPath: partial.path
        ))
    }

    @Test func finalizeRefusesSymlinkPartial() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let victim = directory
            .appendingPathComponent("victim.txt")
        try Data("victim".utf8).write(to: victim)
        _ = chmod(victim.path, mode_t(0o600))
        let partial = directory
            .appendingPathComponent(".file.bin.partial")
        try FileManager.default.createSymbolicLink(
            at: partial, withDestinationURL: victim
        )
        let candidate = directory
            .appendingPathComponent("file.bin")
        #expect(throws: DownloadError.self) {
            _ = try FinalizeMove.moveWithoutOverwriting(
                partialURL: partial,
                candidateURL: candidate
            )
        }
        // Victim untouched: no chmod-through, no mark,
        // no candidate created.
        #expect(permissions(of: victim) == 0o600)
        #expect(!hasQuarantine(victim))
        #expect(!FinalizeMove
            .existsIncludingDanglingSymlink(at: candidate))
    }

    @Test func finalizeNeverOverwritesExisting()
        throws
    {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let partial = directory
            .appendingPathComponent(".file.bin.partial")
        try Data("new".utf8).write(to: partial)
        let candidate = directory
            .appendingPathComponent("file.bin")
        try Data("old".utf8).write(to: candidate)
        let moved = try FinalizeMove.moveWithoutOverwriting(
            partialURL: partial, candidateURL: candidate
        )
        #expect(!moved)
        #expect(
            try String(contentsOf: candidate, encoding: .utf8)
                == "old"
        )
    }

    @Test func nfdExpansionBoundedWithPartialHeadroom() {
        // Hangul: 3 UTF-8 bytes NFC, 9 decomposed.
        // 70 syllables + ".bin" was 214 bytes as
        // written (accepted at the old 200 cap after
        // truncation to ~65 syllables = 585 decomposed
        // bytes) and partial creation then failed
        // ENAMETOOLONG.
        let name = String(repeating: "\u{AC00}", count: 70)
            + ".bin"
        let sanitized = FilenameSanitizer.sanitize(name)
        #expect(!sanitized.isEmpty)
        #expect(
            FilenameSanitizer.decomposedUTF8Count(sanitized)
                <= FilenameSanitizer.maxUTF8Bytes
        )
        // Partial name must fit the 255-byte limit in
        // decomposed form.
        let partialName = ".\(sanitized).fluxora-partial-"
            + UUID().uuidString
        #expect(
            FilenameSanitizer.decomposedUTF8Count(partialName)
                <= 255
        )
        #expect(sanitized.hasSuffix(".bin"))
    }

    @Test func longASCIINameBounded() {
        let name = String(repeating: "a", count: 300)
            + ".zip"
        let sanitized = FilenameSanitizer.sanitize(name)
        #expect(
            sanitized.utf8.count
                <= FilenameSanitizer.maxUTF8Bytes
        )
        #expect(sanitized.hasSuffix(".zip"))
    }
}

@Suite("Phase 34 LOW-1 quarantine reporting")
struct Phase34QuarantineReportTests {
    @Test func applyReportsSuccess() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-phase34-q-\(UUID().uuidString).txt"
            )
        try Data("x".utf8).write(to: url)
        defer {
            try? FileManager.default.removeItem(at: url)
        }
        #expect(Quarantine.apply(to: url))
    }

    @Test func applyReportsFailureForMissingFile() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-phase34-missing-\(UUID().uuidString)"
            )
        #expect(!Quarantine.apply(to: url))
    }

    @Test func applyAllReportingCounts() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-phase34-tree-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true
        )
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        try Data("a".utf8).write(
            to: root.appendingPathComponent("one.txt")
        )
        try Data("b".utf8).write(
            to: root.appendingPathComponent("two.txt")
        )
        let report = Quarantine.applyAllReporting(
            to: [root.path], containedIn: root
        )
        #expect(report.markedFiles == 2)
        #expect(report.failedFiles == 0)
        #expect(!report.hitWalkCap)
        // Legacy wrapper agrees.
        #expect(Quarantine.applyAll(
            to: [root.path], containedIn: root
        ) == 2)
    }
}
