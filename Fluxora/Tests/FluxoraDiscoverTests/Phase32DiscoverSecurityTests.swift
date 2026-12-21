import FluxoraDiscover
import Foundation
import Testing

// Phase 32 (specialist A): honest rights wording,
// license surfacing, largest-file sanity.

@Suite("Phase 32 Discover rights wording")
struct Phase32DiscoverWordingTests {
    @Test func rightsNoticeIsHonest() {
        let archive =
            DiscoverSource.internetArchive.rightsNotice
        #expect(archive.contains("not filtered by license"))
        #expect(archive.contains("in copyright"))
        let gutenberg =
            DiscoverSource.projectGutenberg.rightsNotice
        #expect(gutenberg.contains("public domain"))
    }

    @Test func licenseSurfacedWhenDeclared() throws {
        let json = """
        {"response":{"docs":[
          {"identifier":"item_one","title":"One",
           "licenseurl":"https://creativecommons.org/licenses/by/4.0/"},
          {"identifier":"item_two","title":"Two"}
        ]}}
        """
        let results = try DiscoverParser
            .parseInternetArchive(data: Data(json.utf8))
        #expect(results.count == 2)
        #expect(results[0].license?.contains(
            "creativecommons"
        ) == true)
        #expect(results[1].license == nil)
    }

    @Test func allOverCapPicksSmallest() throws {
        let gib: Int64 = 1024 * 1024 * 1024
        let json = """
        {"files":[
          {"name":"huge.pdf","size":\(5 * gib)},
          {"name":"smaller.pdf","size":\(3 * gib)}
        ]}
        """
        let picked = try DiscoverParser.primaryArchiveFile(
            identifier: "some_item",
            metadataData: Data(json.utf8)
        )
        #expect(picked.fileName == "smaller.pdf")
    }

    @Test func reasonablePoolStillPicksLargest() throws {
        let json = """
        {"files":[
          {"name":"small.pdf","size":1000},
          {"name":"big.pdf","size":2000}
        ]}
        """
        let picked = try DiscoverParser.primaryArchiveFile(
            identifier: "some_item",
            metadataData: Data(json.utf8)
        )
        #expect(picked.fileName == "big.pdf")
    }
}
