import Darwin
import FluxoraOrganize
import Foundation
import Testing

// Phase 23 organize hardening: archive zip-slip
// validation + listing parsers + post-extract cleanup,
// category-folder symlink guard, path containment,
// plain-http warning classifier, notification text.

private func phase23TempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "fluxora-phase23-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true
    )
    return url
}

@Suite("Archive entry validator (Phase 23)")
struct Phase23ArchiveValidatorTests {
    private func rejection(
        _ entries: [ArchiveEntry]
    ) -> ArchiveRejection? {
        ArchiveEntryValidator.rejection(entries: entries)
    }

    @Test func normalNestedListingPasses() {
        #expect(rejection([
            ArchiveEntry(path: "./", isDirectory: true),
            ArchiveEntry(path: "docs/", isDirectory: true),
            ArchiveEntry(path: "docs/readme.txt"),
            ArchiveEntry(path: "docs/deep/file.bin"),
            ArchiveEntry(path: "top level.txt"),
            ArchiveEntry(
                path: "docs/link",
                linkTarget: "readme.txt",
                isSymlink: true
            ),
            ArchiveEntry(
                path: "docs/up-link",
                linkTarget: "../top level.txt",
                isSymlink: true
            ),
            ArchiveEntry(
                path: "copy.txt",
                linkTarget: "docs/readme.txt",
                isHardlink: true
            ),
        ]) == nil)
    }

    @Test func traversalAndAbsoluteRejected() {
        for path in [
            "../evil", "a/../../b", "..", "a/..",
            "/etc/passwd", "/abs", "C:/evil",
        ] {
            #expect(
                rejection([ArchiveEntry(path: path)]) != nil,
                "\(path)"
            )
        }
        #expect(rejection([
            ArchiveEntry(path: "../evil"),
        ]) == .traversal("../evil"))
        #expect(rejection([
            ArchiveEntry(path: "/abs"),
        ]) == .absolutePath("/abs"))
    }

    @Test func backslashTraversalRejected() {
        for path in [
            "..\\..\\evil", "a\\b.txt", "\\evil",
        ] {
            #expect(
                rejection([ArchiveEntry(path: path)])
                    == .backslashPath(path),
                "\(path)"
            )
        }
    }

    @Test func symlinkEscapesRejected() {
        for target in [
            "/etc/passwd", "../../etc/passwd",
            "../outside", "..\\outside",
        ] {
            #expect(rejection([
                ArchiveEntry(
                    path: "link", linkTarget: target,
                    isSymlink: true
                ),
            ]) != nil, "\(target)")
        }
        // Missing target cannot be verified: refuse.
        #expect(rejection([
            ArchiveEntry(path: "link", isSymlink: true),
        ]) == .linkTargetMissing("link"))
    }

    @Test func hardlinkEscapesRejected() {
        for target in ["/etc/passwd", "../secret", "a/../../x"] {
            #expect(rejection([
                ArchiveEntry(
                    path: "copy", linkTarget: target,
                    isHardlink: true
                ),
            ]) != nil, "\(target)")
        }
    }

    @Test func deviceAndSetuidRejected() {
        #expect(rejection([
            ArchiveEntry(
                path: "dev/null", mode: 0o020666
            ),
        ]) == .specialFile("dev/null"))
        #expect(rejection([
            ArchiveEntry(path: "fifo", mode: 0o010644),
        ]) == .specialFile("fifo"))
        #expect(rejection([
            ArchiveEntry(path: "suid", mode: 0o104755),
        ]) == .setuidOrSetgid("suid"))
        #expect(rejection([
            ArchiveEntry(path: "sgid", mode: 0o102755),
        ]) == .setuidOrSetgid("sgid"))
        #expect(rejection([
            ArchiveEntry(path: "ok", mode: 0o100644),
            ArchiveEntry(
                path: "dir/", isDirectory: true,
                mode: 0o040755
            ),
        ]) == nil)
    }

    @Test func duplicateAndThroughFileRejected() {
        // Second entry swaps the file for a symlink.
        #expect(rejection([
            ArchiveEntry(path: "a"),
            ArchiveEntry(
                path: "a", linkTarget: "b",
                isSymlink: true
            ),
        ]) == .duplicatePath("a"))
        // Writing through an earlier non-directory.
        #expect(rejection([
            ArchiveEntry(
                path: "a", linkTarget: "elsewhere",
                isSymlink: true
            ),
            ArchiveEntry(path: "a/evil"),
        ]) == .fileUsedAsDirectory("a/evil"))
        // Reverse order: directory needed, then file.
        #expect(rejection([
            ArchiveEntry(path: "a/evil"),
            ArchiveEntry(path: "a"),
        ]) == .fileUsedAsDirectory("a"))
        // Duplicate directories are fine.
        #expect(rejection([
            ArchiveEntry(path: "a/", isDirectory: true),
            ArchiveEntry(path: "a/", isDirectory: true),
            ArchiveEntry(path: "a/file"),
        ]) == nil)
    }

    @Test func controlCharactersRejected() {
        #expect(rejection([
            ArchiveEntry(path: "a\u{0007}b"),
        ]) != nil)
        #expect(rejection([ArchiveEntry(path: "")])
            == .emptyPath)
    }
}

@Suite("Archive listing parsers (Phase 23)")
struct Phase23ArchiveParserTests {
    @Test func zipListing() throws {
        let entries = try #require(
            ArchiveListingParser.parseZipListing(
                "docs/\ndocs/a b.txt\ntop.zip\n"
            )
        )
        #expect(entries.count == 3)
        #expect(entries[0].isDirectory)
        #expect(ArchiveEntryValidator.validate(
            entries: entries
        ))
        #expect(ArchiveListingParser.parseZipListing(
            ""
        ) == nil)
        #expect(ArchiveListingParser.parseZipListing(
            "a\n\nb\n"
        ) == nil)
    }

    @Test func tarListingWithLinks() throws {
        let listing = """
        drwxr-xr-x  0 user group       0 Jan  1  2020 docs/
        -rw-r--r--  0 user group     123 Jan  1  2020 docs/a b.txt
        lrwxr-xr-x  0 user group       0 Jan  1  2020 docs/link -> a b.txt
        hrw-r--r--  0 user group       0 Jan  1  2020 copy link to docs/a b.txt
        """
        let entries = try #require(
            ArchiveListingParser.parseTarListing(listing)
        )
        #expect(entries.count == 4)
        #expect(entries[2].isSymlink)
        #expect(entries[2].linkTarget == "a b.txt")
        #expect(entries[3].isHardlink)
        #expect(entries[3].path == "copy")
        #expect(ArchiveEntryValidator.validate(
            entries: entries
        ))
    }

    @Test func tarListingHostileAndMalformed() throws {
        let hostile = """
        -rw-r--r--  0 user group     123 Jan  1  2020 ../evil
        """
        let entries = try #require(
            ArchiveListingParser.parseTarListing(hostile)
        )
        #expect(!ArchiveEntryValidator.validate(
            entries: entries
        ))
        let setuid = """
        -rwsr-xr-x  0 user group     123 Jan  1  2020 suid
        """
        let suidEntries = try #require(
            ArchiveListingParser.parseTarListing(setuid)
        )
        #expect(ArchiveEntryValidator.rejection(
            entries: suidEntries
        ) == .setuidOrSetgid("suid"))
        // Unparseable lines fail closed.
        #expect(ArchiveListingParser.parseTarListing(
            "not a tar listing at all"
        ) == nil)
        #expect(ArchiveListingParser.parseTarListing(
            ""
        ) == nil)
    }

    @Test func sevenZipListing() throws {
        let listing = """
        --
        Path = /tmp/a[1].7z
        Type = 7z
        Physical Size = 1234
        Headers Size = 100

        ----------
        Path = docs
        Folder = +
        Size = 0
        Attributes = drwxr-xr-x

        Path = docs/file.txt
        Size = 10
        Attributes = -rw-r--r--

        Path = docs/link
        Size = 0
        Attributes = lrwxr-xr-x
        Symbolic Link = file.txt
        """
        let entries = try #require(
            ArchiveListingParser.parseSevenZipListing(
                listing
            )
        )
        #expect(entries.count == 3)
        #expect(entries[0].isDirectory)
        #expect(entries[2].isSymlink)
        #expect(entries[2].linkTarget == "file.txt")
        #expect(ArchiveEntryValidator.validate(
            entries: entries
        ))
        #expect(ArchiveListingParser
            .parseSevenZipListing("garbage") == nil)
    }

    @Test func planCarriesListingAndSafeCopy() throws {
        let directory = try phase23TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let zipPlan = try #require(ArchiveExtractor.plan(
            archiveURL: directory
                .appendingPathComponent("a.zip"),
            existingNames: [],
            sevenZipPath: "/opt/homebrew/bin/7z"
        ))
        #expect(zipPlan.listingToolPath == "/usr/bin/unzip")
        #expect(zipPlan.listingArguments.first == "-Z1")
        #expect(!zipPlan.requiresSafeArchiveCopy)

        let tarPlan = try #require(ArchiveExtractor.plan(
            archiveURL: directory
                .appendingPathComponent("a.tar.gz"),
            existingNames: [],
            sevenZipPath: nil
        ))
        #expect(tarPlan.listingToolPath == "/usr/bin/tar")
        #expect(tarPlan.listingArguments.first == "-tvf")

        let sevenPlan = try #require(ArchiveExtractor.plan(
            archiveURL: directory
                .appendingPathComponent("a[1].7z"),
            existingNames: [],
            sevenZipPath: "/opt/homebrew/bin/7z",
            // Phase 34: banner must prove >= 25.00.
            sevenZipBanner: "7-Zip 25.01 (arm64)"
        ))
        #expect(sevenPlan.requiresSafeArchiveCopy)
        #expect(sevenPlan.listingArguments
            == ["l", "-slt", sevenPlan.archiveURL.path])
        let copy = ArchiveExtractor.safeArchiveCopyURL(
            in: directory
        )
        #expect(copy.lastPathComponent
            .hasPrefix("fluxora-extract-"))
        #expect(!copy.lastPathComponent.contains("["))
    }
}

@Suite("Post-extract cleanup (Phase 23)")
struct Phase23CleanupTests {
    @Test func escapingSymlinkAndSetuidRemoved() throws {
        let directory = try phase23TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let output = directory.appendingPathComponent(
            "out", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: output, withIntermediateDirectories: true
        )
        try Data("x".utf8).write(
            to: output.appendingPathComponent("keep.txt")
        )
        try FileManager.default.createSymbolicLink(
            at: output.appendingPathComponent("escape"),
            withDestinationURL: URL(
                fileURLWithPath: "/etc/passwd"
            )
        )
        try FileManager.default.createSymbolicLink(
            at: output.appendingPathComponent("inside"),
            withDestinationURL: output
                .appendingPathComponent("keep.txt")
        )
        let suid = output.appendingPathComponent("suid")
        try Data("x".utf8).write(to: suid)
        chmod(suid.path, 0o4755)

        let report = ArchiveExtractor
            .cleanupExtractedOutput(at: output)
        #expect(report.removedEscapingSymlinks
            == ["escape"])
        #expect(report.strippedPrivilegeBits == ["suid"])
        #expect(report.failures.isEmpty)
        #expect(FileManager.default.fileExists(
            atPath: output.appendingPathComponent(
                "keep.txt"
            ).path
        ))
        var info = stat()
        #expect(lstat(suid.path, &info) == 0)
        #expect(info.st_mode & 0o6000 == 0)
    }
}

@Suite("Category folder symlink guard (Phase 23)")
struct Phase23CategoryTests {
    @Test func plainCategoryWhenMissingOrReal() throws {
        let base = try phase23TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
        }
        let missing = DownloadCategorizer.destination(
            base: base, category: .archives
        )
        #expect(missing.lastPathComponent == "Archives")
        try FileManager.default.createDirectory(
            at: missing, withIntermediateDirectories: true
        )
        #expect(DownloadCategorizer.destination(
            base: base, category: .archives
        ) == missing)
    }

    @Test func symlinkedCategoryGetsSuffix() throws {
        let base = try phase23TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
        }
        let elsewhere = try phase23TempDirectory()
        defer {
            try? FileManager.default
                .removeItem(at: elsewhere)
        }
        try FileManager.default.createSymbolicLink(
            at: base.appendingPathComponent("Archives"),
            withDestinationURL: elsewhere
        )
        let destination = DownloadCategorizer.destination(
            base: base, category: .archives
        )
        #expect(destination.lastPathComponent
            == "Archives (1)")
    }
}

@Suite("Path containment (Phase 23)")
struct Phase23ContainmentTests {
    @Test func insideAndOutside() throws {
        let base = try phase23TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
        }
        #expect(PathContainment.isContained(
            "file.txt", in: base
        ))
        #expect(PathContainment.isContained(
            "a/b/c.txt", in: base
        ))
        #expect(PathContainment.isContained(
            base.appendingPathComponent("x").path, in: base
        ))
        #expect(!PathContainment.isContained(
            "../outside", in: base
        ))
        #expect(!PathContainment.isContained(
            "a/../../outside", in: base
        ))
        #expect(!PathContainment.isContained(
            "/etc/passwd", in: base
        ))
        #expect(!PathContainment.isContained("", in: base))
        // Prefix trick: sibling with shared prefix.
        #expect(!PathContainment.isContained(
            base.path + "2/file", in: base
        ))
    }

    @Test func symlinkedParentEscape() throws {
        let base = try phase23TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: base)
        }
        let outside = try phase23TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: outside)
        }
        try FileManager.default.createSymbolicLink(
            at: base.appendingPathComponent("link"),
            withDestinationURL: outside
        )
        #expect(!PathContainment.isContained(
            "link/file.txt", in: base
        ))
        #expect(!PathContainment.isContained(
            "link", in: base
        ))
        // Real subfolder still contained.
        let real = base.appendingPathComponent(
            "real", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: real, withIntermediateDirectories: true
        )
        #expect(PathContainment.isContained(
            "real/new.txt", in: base
        ))
    }
}

@Suite("Insecure download warning (Phase 23)")
struct Phase23WarningTests {
    @Test func httpExecutableWarns() throws {
        for text in [
            "http://example.com/app.dmg",
            "http://example.com/setup.PKG?token=1",
            "http://example.com/archive.tar.gz",
            "http://example.com/script.sh#frag",
        ] {
            let url = try #require(URL(string: text))
            #expect(
                InsecureDownloadWarning.needsWarning(
                    url: url
                ),
                "\(text)"
            )
        }
    }

    @Test func httpsAndBenignDoNotWarn() throws {
        for text in [
            "https://example.com/app.dmg",
            "http://example.com/report.pdf",
            "http://example.com/page?file=app.dmg",
            "http://example.com/noextension",
            "ftp://example.com/app.dmg",
        ] {
            let url = try #require(URL(string: text))
            #expect(
                !InsecureDownloadWarning.needsWarning(
                    url: url
                ),
                "\(text)"
            )
        }
    }
}

@Suite("Notification text (Phase 23)")
struct Phase23TextTests {
    @Test func stripsControlsBidiAndCollapses() {
        #expect(TextSanitizer.notificationText(
            "  report\u{202E}fdp.exe\n\tdone\u{0007}  "
        ) == "reportfdp.exe done")
        #expect(TextSanitizer.notificationText(
            "a\u{FEFF}b\u{2066}c"
        ) == "abc")
    }

    @Test func capsLength() {
        let long = String(repeating: "x", count: 200)
        let capped = TextSanitizer.notificationText(long)
        #expect(capped.count == 120)
        #expect(capped.hasSuffix("…"))
        #expect(TextSanitizer.notificationText(
            "hello", maxLength: 3
        ) == "he…")
        #expect(TextSanitizer.notificationText(
            "hello", maxLength: 0
        ) == "")
        #expect(TextSanitizer.notificationText(
            "short", maxLength: 120
        ) == "short")
    }
}
