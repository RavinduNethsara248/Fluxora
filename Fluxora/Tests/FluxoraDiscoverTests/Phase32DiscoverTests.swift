import FluxoraDiscover
import Foundation
import Testing

// Phase 32 — audit Medium (Discover rights claim
// overstates: title-only IA search, no license filter)
// plus identifier-guard regression coverage. Identifiers
// and file names come from a remote search response and
// are interpolated into archive.org URLs.
//
// Base API verified by grep (phase23 snapshot):
//   DiscoverURLs.searchURL        Discover.swift:99
//   DiscoverParser.parseInternetArchive
//                                 Discover.swift:242
//   DiscoverParser.primaryArchiveFile
//                                 Discover.swift:299
//   DiscoverSecurity.needsConfirmation
//                          DiscoverSecurity.swift:517
//   DiscoverSecurity.isValidIdentifier
//                          DiscoverSecurity.swift:532
// Phase 32 integrator: the originally seeded
// archiveSearchRestrictsToOpenlyLicensed test was
// DELETED here. Specialist A deliberately kept IA
// search unfiltered (a licenseurl filter would exclude
// public-domain-by-age items with no licenseurl) and
// fixed the claim instead: DiscoverSource.rightsNotice
// in the sheet + per-result license/unknown labelling
// (ContentView) + license in the confirm message.
// Verify that labelling manually (NOTES.md checklist);
// do not re-add a filter assertion.

@Suite("Phase 32 Discover rights")
struct Phase32DiscoverRightsTests {
    @Test func gutenbergSearchStaysOnGutenberg() throws {
        let url = try #require(
            DiscoverURLs.searchURL(
                source: .projectGutenberg,
                query: "pride & prejudice"
            )
        )
        let host: String? = url.host
        #expect(host == "www.gutenberg.org")
        #expect(url.scheme == "https")
    }

    @Test func emptyQueryHasNoSearchURL() {
        let archive = DiscoverURLs.searchURL(
            source: .internetArchive, query: "   "
        )
        #expect(archive == nil)
        let gutenberg = DiscoverURLs.searchURL(
            source: .projectGutenberg, query: ""
        )
        #expect(gutenberg == nil)
    }

    @Test func unknownOrHugeSizeNeedsConfirmation() {
        #expect(DiscoverSecurity.needsConfirmation(size: nil))
        #expect(DiscoverSecurity.needsConfirmation(size: -1))
        let huge = DiscoverSecurity.maxAutoBytes + 1
        #expect(DiscoverSecurity.needsConfirmation(size: huge))
        let atCap = DiscoverSecurity.maxAutoBytes
        #expect(
            !DiscoverSecurity.needsConfirmation(size: atCap)
        )
        #expect(!DiscoverSecurity.needsConfirmation(size: 0))
    }
}

@Suite("Phase 32 Discover identifier guards")
struct Phase32DiscoverIdentifierTests {
    @Test func identifierCharsetAndLength() {
        for good in [
            "pride_and_prejudice", "a.b-c_d", "1661",
            String(repeating: "a", count: 255),
        ] {
            let valid = DiscoverSecurity.isValidIdentifier(
                good
            )
            #expect(valid, "\(good.prefix(40))")
        }
        for bad in [
            "", ".hidden", "trailing.", "a..b", "../etc",
            "a/b", "a?x=1", "a#frag", "a%2Fb", "a b",
            "a\\b", "caf\u{00E9}",
            String(repeating: "a", count: 256),
        ] {
            let valid = DiscoverSecurity.isValidIdentifier(
                bad
            )
            #expect(!valid, "\(bad.prefix(40))")
        }
    }

    @Test func hostileIdentifierBuildsNoURL() {
        for bad in ["../admin", "a/b", "a?download=1"] {
            let detail = DiscoverURLs.archiveDetailURL(
                identifier: bad
            )
            #expect(detail == nil, "\(bad)")
            let metadata = DiscoverURLs.archiveMetadataURL(
                identifier: bad
            )
            #expect(metadata == nil, "\(bad)")
            let file = DiscoverURLs.archiveFileURL(
                identifier: bad, fileName: "book.pdf"
            )
            #expect(file == nil, "\(bad)")
        }
    }

    @Test func fileNameEncodedAsSingleSegment() throws {
        // A metadata file name is remote data: slashes in
        // it must be encoded, never become subpaths.
        let url = try #require(
            DiscoverURLs.archiveFileURL(
                identifier: "some_item",
                fileName: "../secret/book.pdf"
            )
        )
        #expect(url.host == "archive.org")
        let segments = url.pathComponents
        // "/", "download", identifier, encoded file name.
        #expect(segments.count == 4, "\(segments)")
        let hasTraversal = segments.contains("..")
        #expect(!hasTraversal, "\(segments)")
    }

    @Test func searchParserSkipsHostileIdentifiers() throws {
        let json = """
        {"response":{"docs":[
          {"identifier":"good_item","title":"Good"},
          {"identifier":"../evil","title":"Evil"},
          {"identifier":"a/b","title":"Slash"},
          {"identifier":"","title":"Empty"}
        ]}}
        """
        let results = try DiscoverParser
            .parseInternetArchive(data: Data(json.utf8))
        #expect(results.count == 1)
        let first = try #require(results.first)
        #expect(first.id == "good_item")
        #expect(first.downloadURL == nil)
        #expect(first.detailURL.host == "archive.org")
    }

    @Test func primaryFileSkipsTorrentAndTraversal() throws {
        let json = """
        {"files":[
          {"name":"book.torrent","size":"10"},
          {"name":"../book.pdf","size":"999999"},
          {"name":"book_meta.xml","size":"10"},
          {"name":"book.pdf","size":"1234"}
        ]}
        """
        let picked = try DiscoverParser.primaryArchiveFile(
            identifier: "some_item",
            metadataData: Data(json.utf8)
        )
        #expect(picked.fileName == "book.pdf")
        #expect(picked.size == 1234)
        #expect(picked.url.host == "archive.org")
    }

    @Test func primaryFileRejectsBadIdentifier() {
        let json = "{\"files\":[]}"
        #expect(throws: DiscoverError.self) {
            _ = try DiscoverParser.primaryArchiveFile(
                identifier: "../evil",
                metadataData: Data(json.utf8)
            )
        }
    }

    @Test func gutenbergFeedCannotRedirectHost() throws {
        // Even if a feed entry id names another host, the
        // constructed detail/download URLs stay on
        // gutenberg.org (digits are extracted, host is
        // never taken from the feed).
        let feed = """
        <feed><entry>
        <id>https://evil.example/ebooks/1661.opds</id>
        <title>Pride and Prejudice</title>
        <content>Austen, Jane</content>
        </entry></feed>
        """
        let results = try DiscoverParser.parseGutenberg(
            data: Data(feed.utf8)
        )
        #expect(results.count == 1)
        let first = try #require(results.first)
        #expect(first.detailURL.host == "www.gutenberg.org")
        let downloadHost: String? = first.downloadURL?.host
        #expect(downloadHost == "www.gutenberg.org")
    }
}
