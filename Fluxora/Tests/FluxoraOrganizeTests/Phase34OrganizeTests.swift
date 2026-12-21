import FluxoraOrganize
import Foundation
import Testing

// Phase 34 (specialist E): crafted archive-listing
// fixtures — duplicate 7z keys, tar symlink-arrow
// ambiguity, and the hard 7z >= 25.00 floor
// (CVE-2025-11001). Pure parser/policy tests; no
// extractor is run.

@Suite("Phase 34 seven-zip listing duplicates")
struct Phase34SevenZipListingTests {
    private let header = """
    --
    Path = /tmp/a.7z
    Type = 7z
    Physical Size = 1234


    """

    @Test func duplicatePathKeyRefused() {
        // Crafted: validator would see the second Path
        // (overwrite) or the first, depending on the
        // parser — either way not provably the entry
        // 7z extracts. Refuse the whole listing.
        let listing = header + """
        Path = safe.txt
        Path = ../evil.txt
        Size = 10
        """
        #expect(ArchiveListingParser
            .parseSevenZipListing(listing) == nil)
    }

    @Test func duplicateLinkKeyRefused() {
        let listing = header + """
        Path = link
        Symbolic Link = safe.txt
        Symbolic Link = /etc/passwd
        """
        #expect(ArchiveListingParser
            .parseSevenZipListing(listing) == nil)
    }

    @Test func duplicateAnyKeyRefused() {
        let listing = header + """
        Path = file.txt
        Size = 10
        Size = 999999
        """
        #expect(ArchiveListingParser
            .parseSevenZipListing(listing) == nil)
    }

    @Test func crlfListingRefused() {
        let listing = header
            .replacingOccurrences(of: "\n", with: "\r\n")
            + "Path = file.txt\r\nSize = 10\r\n"
        #expect(ArchiveListingParser
            .parseSevenZipListing(listing) == nil)
    }

    @Test func cleanListingStillParses() throws {
        let listing = header + """
        Path = docs/file.txt
        Size = 10
        Attributes = -rw-r--r--
        """
        let entries = try #require(ArchiveListingParser
            .parseSevenZipListing(listing))
        #expect(entries.count == 1)
        #expect(entries[0].path == "docs/file.txt")
    }
}

@Suite("Phase 34 tar arrow ambiguity")
struct Phase34TarListingTests {
    private func line(
        _ mode: String, _ name: String
    ) -> String {
        "\(mode) 0 user group 12 Jan 1 2026 \(name)"
    }

    @Test func regularFileArrowNameRefused() {
        // A regular file literally named "a -> b" is
        // indistinguishable in shape from a symlink
        // line; refuse rather than guess.
        #expect(ArchiveListingParser.parseTarListing(
            line("-rw-r--r--", "a -> b")
        ) == nil)
    }

    @Test func regularFileLinkToNameRefused() {
        #expect(ArchiveListingParser.parseTarListing(
            line("-rw-r--r--", "a link to b")
        ) == nil)
    }

    @Test func symlinkDoubleArrowRefused() {
        // Name or target contains the marker: splitting
        // on the first arrow validates the wrong pair.
        #expect(ArchiveListingParser.parseTarListing(
            line("lrwxr-xr-x", "a -> b -> c")
        ) == nil)
    }

    @Test func hardlinkArrowRefused() {
        #expect(ArchiveListingParser.parseTarListing(
            line("-rw-r--r--", "a link to b -> c")
                .replacingOccurrences(
                    of: "-rw-r--r--", with: "hrw-r--r--"
                )
        ) == nil)
    }

    @Test func cleanSymlinkStillParses() throws {
        let entries = try #require(
            ArchiveListingParser.parseTarListing(
                line("lrwxr-xr-x", "link -> target.txt")
            )
        )
        #expect(entries.count == 1)
        #expect(entries[0].path == "link")
        #expect(entries[0].linkTarget == "target.txt")
        #expect(entries[0].isSymlink)
    }

    @Test func cleanFileWithSpacesStillParses() throws {
        let entries = try #require(
            ArchiveListingParser.parseTarListing(
                line("-rw-r--r--", "my file name.txt")
            )
        )
        #expect(entries[0].path == "my file name.txt")
    }
}

@Suite("Phase 34 seven-zip version floor")
struct Phase34SevenZipFloorTests {
    @Test func bannerParsing() {
        #expect(ArchiveExtractor.sevenZipVersion(
            fromBanner:
                "\n7-Zip 25.01 (arm64) : Copyright (c) "
                + "1999-2025 Igor Pavlov : 2025-08-03"
        ) == [25, 1])
        #expect(ArchiveExtractor.sevenZipVersion(
            fromBanner: "7-Zip (z) 24.09 (x64)"
        ) == [24, 9])
        #expect(ArchiveExtractor.sevenZipVersion(
            fromBanner: "7-Zip [64] 16.02"
        ) == [16, 2])
        #expect(ArchiveExtractor.sevenZipVersion(
            fromBanner: "not a banner 99.99"
        ) == nil)
    }

    @Test func floorIsHardAndFailClosed() {
        #expect(ArchiveExtractor
            .isSevenZipBannerSupported(
                "7-Zip 25.00 (arm64)"
            ))
        #expect(ArchiveExtractor
            .isSevenZipBannerSupported(
                "7-Zip 25.01 (arm64)"
            ))
        #expect(!ArchiveExtractor
            .isSevenZipBannerSupported(
                "7-Zip 24.09 (arm64)"
            ))
        #expect(!ArchiveExtractor
            .isSevenZipBannerSupported(
                "7-Zip [64] 16.02"
            ))
        // No probe / unparseable: unsupported.
        #expect(!ArchiveExtractor
            .isSevenZipBannerSupported(nil))
        #expect(!ArchiveExtractor
            .isSevenZipBannerSupported(""))
        #expect(!ArchiveExtractor
            .isSevenZipBannerSupported("7-Zip"))
    }

    @Test func planRefusesOldOrUnprobedSevenZip() {
        let archive = URL(
            fileURLWithPath: "/tmp/fluxora-p34/a.7z"
        )
        // Unprobed (existing callers): refused.
        #expect(ArchiveExtractor.plan(
            archiveURL: archive,
            existingNames: [],
            sevenZipPath: "/opt/homebrew/bin/7z"
        ) == nil)
        // Below floor: refused.
        #expect(ArchiveExtractor.plan(
            archiveURL: archive,
            existingNames: [],
            sevenZipPath: "/opt/homebrew/bin/7z",
            sevenZipBanner: "7-Zip 24.09 (arm64)"
        ) == nil)
        // At/above floor: planned, safe copy kept.
        let plan = ArchiveExtractor.plan(
            archiveURL: archive,
            existingNames: [],
            sevenZipPath: "/opt/homebrew/bin/7z",
            sevenZipBanner: "7-Zip 25.01 (arm64)"
        )
        #expect(plan != nil)
        #expect(plan?.requiresSafeArchiveCopy == true)
    }

    @Test func zipPlanUnaffectedBySevenZipFloor() {
        let plan = ArchiveExtractor.plan(
            archiveURL: URL(
                fileURLWithPath: "/tmp/fluxora-p34/a.zip"
            ),
            existingNames: [],
            sevenZipPath: nil
        )
        #expect(plan != nil)
    }
}
