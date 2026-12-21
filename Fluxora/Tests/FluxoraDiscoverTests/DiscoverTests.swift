import Foundation
import Testing
@testable import FluxoraDiscover

@Suite("Discover URLs")
struct DiscoverURLTests {
    @Test func archiveSearchURLEncodesQuery() {
        let url = DiscoverURLs.searchURL(
            source: .internetArchive,
            query: "sherlock holmes"
        )
        #expect(url?.host == "archive.org")
        #expect(url?.absoluteString.contains(
            "title"
        ) == true)
        #expect(url?.absoluteString.contains(
            "sherlock%20holmes"
        ) == true)
        #expect(url?.absoluteString.contains(
            "output=json"
        ) == true)
    }

    @Test func gutenbergSearchURL() {
        let url = DiscoverURLs.searchURL(
            source: .projectGutenberg,
            query: "pride & prejudice"
        )
        #expect(url?.host == "www.gutenberg.org")
        #expect(url?.absoluteString.contains(
            "query=pride%20%26%20prejudice"
        ) == true)
    }

    @Test func emptyQueryHasNoURL() {
        #expect(DiscoverURLs.searchURL(
            source: .internetArchive, query: "   "
        ) == nil)
    }

    @Test func archiveFileURLEncodesSpaces() {
        let url = DiscoverURLs.archiveFileURL(
            identifier: "some_item",
            fileName: "My Book (2020).pdf"
        )
        #expect(url?.absoluteString ==
            "https://archive.org/download/some_item/"
            + "My%20Book%20%282020%29.pdf")
    }
}

@Suite("Internet Archive parsing")
struct ArchiveParseTests {
    let searchJSON = """
    {"response":{"numFound":2,"docs":[
      {"identifier":"adventuresofsher0000doyl",
       "title":"The Adventures of Sherlock Holmes",
       "creator":"Doyle, Arthur Conan","year":1892,
       "mediatype":"texts","downloads":1234},
      {"identifier":"sherlock_film_1916",
       "title":"Sherlock Holmes (1916)",
       "creator":["Essanay","Gillette, William"],
       "year":"1916","mediatype":"movies"}
    ]}}
    """

    @Test func parsesSearchResults() throws {
        let results = try DiscoverParser.parse(
            source: .internetArchive,
            data: Data(searchJSON.utf8)
        )
        #expect(results.count == 2)
        #expect(results[0].title
            == "The Adventures of Sherlock Holmes")
        #expect(results[0].creator
            == "Doyle, Arthur Conan")
        #expect(results[0].year == 1892)
        #expect(results[0].downloadURL == nil)
        #expect(results[0].detailURL.absoluteString
            == "https://archive.org/details/"
            + "adventuresofsher0000doyl")
        #expect(results[1].creator
            == "Essanay, Gillette, William")
        #expect(results[1].year == 1916)
    }

    @Test func emptyDocsParseToEmpty() throws {
        let results = try DiscoverParser.parse(
            source: .internetArchive,
            data: Data(
                #"{"response":{"docs":[]}}"#.utf8
            )
        )
        #expect(results.isEmpty)
    }

    @Test func garbageJSONThrows() {
        #expect(throws: DiscoverError.self) {
            _ = try DiscoverParser.parse(
                source: .internetArchive,
                data: Data("not json".utf8)
            )
        }
    }

    let metadataJSON = """
    {"files":[
      {"name":"item_meta.xml","size":"100"},
      {"name":"item_files.xml","size":"200"},
      {"name":"item_scandata.zip","size":"300"},
      {"name":"item.epub","size":"500000"},
      {"name":"item_text.pdf","size":"2000000"},
      {"name":"item_full.pdf","size":"9000000"},
      {"name":"__ia_thumb.jpg","size":"1000"}
    ]}
    """

    @Test func picksLargestPreferredFile() throws {
        let picked = try DiscoverParser
            .primaryArchiveFile(
                identifier: "item",
                metadataData: Data(metadataJSON.utf8)
            )
        #expect(picked.fileName == "item_full.pdf")
        #expect(picked.size == 9_000_000)
        #expect(picked.url.absoluteString
            == "https://archive.org/download/item/"
            + "item_full.pdf")
    }

    @Test func noSuitableFileThrows() {
        let json = """
        {"files":[{"name":"item_meta.xml","size":"1"},
                  {"name":"item.djvu","size":"2"}]}
        """
        #expect(throws: DiscoverError.self) {
            _ = try DiscoverParser.primaryArchiveFile(
                identifier: "item",
                metadataData: Data(json.utf8)
            )
        }
    }

    @Test func oversizedFileDeprioritized() throws {
        let json = """
        {"files":[
          {"name":"huge.pdf","size":"5000000000"},
          {"name":"small.pdf","size":"1000000"}
        ]}
        """
        let picked = try DiscoverParser
            .primaryArchiveFile(
                identifier: "item",
                metadataData: Data(json.utf8)
            )
        #expect(picked.fileName == "small.pdf")
    }
}

@Suite("Gutenberg parsing")
struct GutenbergParseTests {
    let feed = """
    <?xml version="1.0" encoding="utf-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
    <entry>
    <id>https://www.gutenberg.org/ebooks/subjects/search.opds/?query=x</id>
    <title>Subjects</title>
    </entry>
    <entry>
    <id>https://www.gutenberg.org/ebooks/1661.opds</id>
    <title>The Adventures of Sherlock Holmes</title>
    <content type="text">Arthur Conan Doyle</content>
    </entry>
    <entry>
    <id>https://www.gutenberg.org/ebooks/1342.opds</id>
    <title>Pride &amp; Prejudice</title>
    <content type="text">Jane Austen</content>
    </entry>
    </feed>
    """

    @Test func parsesBooksSkipsNavigation() throws {
        let results = try DiscoverParser.parse(
            source: .projectGutenberg,
            data: Data(feed.utf8)
        )
        #expect(results.count == 2)
        #expect(results[0].formatLabel == "EPUB")
        #expect(results[0].downloadURL?.absoluteString
            == "https://www.gutenberg.org/ebooks/"
                + "1661.epub.images")
        #expect(results[0].creator
            == "Arthur Conan Doyle")
        #expect(results[0].detailURL.absoluteString
            == "https://www.gutenberg.org/ebooks/1661")
        #expect(results[1].title == "Pride & Prejudice")
    }

    @Test func emptyFeedParsesToEmpty() throws {
        let results = try DiscoverParser.parse(
            source: .projectGutenberg,
            data: Data("<feed></feed>".utf8)
        )
        #expect(results.isEmpty)
    }

    @Test func garbageThrows() {
        #expect(throws: (any Error).self) {
            try DiscoverParser.parse(
                source: .projectGutenberg,
                data: Data("not xml".utf8)
            )
        }
    }
}
