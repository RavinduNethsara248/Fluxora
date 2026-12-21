import Foundation
import Testing

@testable import FluxoraDiscover

// Phase 23 Discover hardening: identifier charset
// validation + single-segment encoding, resolved-host
// rebinding policy, and the 4 GiB auto-download cap.
// Pure: resolver injected, no network.

@Suite("Discover identifier validation (Phase 23)")
struct Phase23IdentifierTests {
    @Test func validIdentifiers() {
        for identifier in [
            "item123", "my.item_2020", "a-b-c",
            "1661", "A.B_C-D9",
        ] {
            #expect(
                DiscoverSecurity.isValidIdentifier(identifier),
                "\(identifier)"
            )
        }
    }

    @Test func invalidIdentifiers() {
        for identifier in [
            "", "..", ".hidden", "trailing.", "a..b",
            "a/b", "../etc", "a%2fb", "a?x=1", "a#frag",
            "a b", "a\\b", "a:b", "a@b",
            "caf\u{00E9}", "a\u{0007}b",
            String(repeating: "a", count: 256),
        ] {
            #expect(
                !DiscoverSecurity.isValidIdentifier(
                    identifier
                ),
                "\(identifier)"
            )
        }
    }

    @Test func urlsRejectBadIdentifiers() {
        #expect(DiscoverURLs.archiveDetailURL(
            identifier: "../admin"
        ) == nil)
        #expect(DiscoverURLs.archiveMetadataURL(
            identifier: "a/b"
        ) == nil)
        #expect(DiscoverURLs.archiveFileURL(
            identifier: "a?download=1",
            fileName: "book.pdf"
        ) == nil)
    }

    @Test func urlsEncodeSingleSegment() throws {
        let detail = try #require(
            DiscoverURLs.archiveDetailURL(
                identifier: "my.item_1"
            )
        )
        #expect(detail.absoluteString
            == "https://archive.org/details/my.item_1")
        let file = try #require(
            DiscoverURLs.archiveFileURL(
                identifier: "item1",
                fileName: "my book (final).pdf"
            )
        )
        #expect(file.absoluteString
            == "https://archive.org/download/item1/"
                + "my%20book%20%28final%29.pdf")
        // A slash in a metadata file name is encoded,
        // never a subpath.
        let slashed = try #require(
            DiscoverURLs.archiveFileURL(
                identifier: "item1",
                fileName: "sub/book.pdf"
            )
        )
        #expect(slashed.absoluteString.contains(
            "sub%2Fbook.pdf"
        ))
    }

    @Test func searchParserSkipsBadIdentifiers() throws {
        let json = """
        {"response":{"docs":[
          {"identifier":"good_item","title":"Good"},
          {"identifier":"../evil","title":"Evil"},
          {"identifier":"a/b","title":"Slash"}
        ]}}
        """
        let results = try DiscoverParser
            .parseInternetArchive(data: Data(json.utf8))
        #expect(results.map(\.id) == ["good_item"])
    }

    @Test func primaryFileRejectsTraversalNames() throws {
        let json = """
        {"files":[
          {"name":"../evil.pdf","size":999999},
          {"name":"book.pdf","size":1234}
        ]}
        """
        let primary = try DiscoverParser.primaryArchiveFile(
            identifier: "item1",
            metadataData: Data(json.utf8)
        )
        #expect(primary.fileName == "book.pdf")
        #expect(throws: DiscoverError.self) {
            try DiscoverParser.primaryArchiveFile(
                identifier: "../evil",
                metadataData: Data(json.utf8)
            )
        }
    }
}

@Suite("Discover size cap (Phase 23)")
struct Phase23SizeCapTests {
    @Test func needsConfirmationClassification() {
        #expect(DiscoverSecurity.maxAutoBytes
            == 4 * 1024 * 1024 * 1024)
        #expect(!DiscoverSecurity.needsConfirmation(
            size: 0
        ))
        #expect(!DiscoverSecurity.needsConfirmation(
            size: DiscoverSecurity.maxAutoBytes
        ))
        #expect(DiscoverSecurity.needsConfirmation(
            size: DiscoverSecurity.maxAutoBytes + 1
        ))
        // Unknown or nonsense size: ask.
        #expect(DiscoverSecurity.needsConfirmation(
            size: nil
        ))
        #expect(DiscoverSecurity.needsConfirmation(
            size: -1
        ))
    }

    @Test func resolvedFileExposesConfirmation() throws {
        let url = try #require(URL(
            string: "https://archive.org/download/i/b.pdf"
        ))
        let small = DiscoverResolvedFile(
            url: url, fileName: "b.pdf", size: 100
        )
        #expect(!small.needsConfirmation)
        let huge = DiscoverResolvedFile(
            url: url, fileName: "b.pdf",
            size: DiscoverSecurity.maxAutoBytes + 1
        )
        #expect(huge.needsConfirmation)
    }
}

@Suite("Discover resolved-host policy (Phase 23)")
struct Phase23DiscoverResolvedTests {
    private func allowed(
        url: String,
        initial: String,
        answers: [String]
    ) throws -> Bool {
        DiscoverHostResolver.validateResolvedHost(
            url: try #require(URL(string: url)),
            initialURL: try #require(URL(string: initial)),
            resolver: { _ in answers }
        )
    }

    @Test func rebindingBlocked() throws {
        #expect(try !allowed(
            url: "https://archive.org/metadata/x",
            initial: "https://archive.org/metadata/x",
            answers: ["127.0.0.1"]
        ))
        #expect(try !allowed(
            url: "https://ia.example/x",
            initial: "https://archive.org/x",
            answers: ["93.184.216.34", "fd00::1"]
        ))
    }

    @Test func publicAnswersAllowed() throws {
        #expect(try allowed(
            url: "https://archive.org/metadata/x",
            initial: "https://archive.org/metadata/x",
            answers: ["207.241.237.3"]
        ))
    }

    @Test func resolutionFailureBlocks() throws {
        let result = DiscoverHostResolver
            .validateResolvedHost(
                url: try #require(URL(
                    string: "https://archive.org/x"
                )),
                initialURL: try #require(URL(
                    string: "https://archive.org/x"
                )),
                resolver: { _ in
                    throw DiscoverError.badResponse("dns")
                }
            )
        #expect(!result)
        #expect(try !allowed(
            url: "https://archive.org/x",
            initial: "https://archive.org/x",
            answers: []
        ))
    }

    @Test func classifierAlignment() {
        for host in [
            "100.64.0.1", "0x7f.0.0.1", "0177.0.0.1",
            "2002:7f00:1::1", "::ffff:127.0.0.1",
            "fe80::1", "fd00::1",
        ] {
            #expect(
                DiscoverHostSafety
                    .isPrivateOrLoopbackHost(host),
                "\(host)"
            )
        }
        #expect(DiscoverHostSafety.isPublicHost(
            "archive.org"
        ))
    }
}
