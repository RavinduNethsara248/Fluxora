import Foundation
import Testing

@testable import FluxoraDiscover

// Phase 22 Discover security tests: redirect policy (M3),
// response/entry caps (M8). Pure: no network.

@Suite("Phase 22 Discover redirects (M3)")
struct Phase22DiscoverRedirectTests {
    private func url(_ text: String) throws -> URL {
        try #require(URL(string: text))
    }

    @Test func publicHttpsHopAllowed() throws {
        let initial = try url(
            "https://archive.org/advancedsearch.php?q=x"
        )
        #expect(DiscoverRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("https://ia800300.us.archive.org/x"),
            initial: initial
        ))
    }

    @Test func downgradeBlocked() throws {
        let initial = try url("https://www.gutenberg.org/x")
        #expect(!DiscoverRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("http://www.gutenberg.org/x"),
            initial: initial
        ))
    }

    @Test func publicToPrivateBlocked() throws {
        // Discover initials are fixed public https, so any
        // non-public hop is blocked.
        let initial = try url("https://archive.org/metadata/x")
        for target in [
            "https://127.0.0.1/admin",
            "https://10.0.0.1/admin",
            "https://192.168.1.1/admin",
            "https://169.254.169.254/latest/meta-data",
            "https://[::1]/admin",
            "https://[fe80::1]/admin",
            "https://localhost/admin",
            "https://nas.local/admin",
        ] {
            #expect(!DiscoverRedirectPolicy.allowsRedirect(
                from: initial,
                to: try url(target),
                initial: initial
            ), "\(target) should be blocked")
        }
    }

    @Test func userinfoAndSchemeBlocked() throws {
        let initial = try url("https://archive.org/x")
        #expect(!DiscoverRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("https://user:pass@archive.org/x"),
            initial: initial
        ))
        #expect(!DiscoverRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("file:///etc/passwd"),
            initial: initial
        ))
        #expect(!DiscoverRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("ftp://archive.org/x"),
            initial: initial
        ))
    }

    @Test func hostSafetySpotChecks() {
        #expect(DiscoverHostSafety.isPublicHost(
            "archive.org"
        ))
        #expect(DiscoverHostSafety.isPublicHost(
            "www.gutenberg.org"
        ))
        #expect(DiscoverHostSafety
            .isPrivateOrLoopbackHost("127.0.0.1"))
        #expect(DiscoverHostSafety
            .isPrivateOrLoopbackHost("::ffff:10.0.0.1"))
        #expect(DiscoverHostSafety
            .isPrivateOrLoopbackHost("2130706433"))
    }
}

@Suite("Phase 22 Discover caps (M8)")
struct Phase22DiscoverCapTests {
    @Test func capConstants() {
        #expect(DiscoverClient.maxResponseBytes
            == 10 * 1024 * 1024)
        #expect(DiscoverParser.maxResults == 100)
        #expect(DiscoverParser.maxMetadataFiles == 5_000)
    }

    @Test func archiveResultsCapped() throws {
        var docs: [String] = []
        for index in 0..<150 {
            docs.append(
                "{\"identifier\":\"item\(index)\","
                    + "\"title\":\"Title \(index)\"}"
            )
        }
        let json = "{\"response\":{\"docs\":["
            + docs.joined(separator: ",") + "]}}"
        let results = try DiscoverParser
            .parseInternetArchive(data: Data(json.utf8))
        #expect(results.count == DiscoverParser.maxResults)
        #expect(results.first?.id == "item0")
    }

    @Test func gutenbergResultsCapped() throws {
        var feed = "<feed>"
        for index in 0..<120 {
            let id = 10_000 + index
            feed += "<entry><id>https://www.gutenberg.org"
                + "/ebooks/\(id).opds</id>"
                + "<title>Book \(id)</title>"
                + "<content>Author</content></entry>"
        }
        feed += "</feed>"
        let results = try DiscoverParser.parseGutenberg(
            data: Data(feed.utf8)
        )
        #expect(results.count == DiscoverParser.maxResults)
    }

    @Test func metadataFilesCapped() {
        // The only PDF sits beyond the file cap, so it is
        // never considered.
        var files: [String] = []
        for index in 0..<DiscoverParser.maxMetadataFiles {
            files.append(
                "{\"name\":\"f\(index).txt\",\"size\":10}"
            )
        }
        files.append(
            "{\"name\":\"book.pdf\",\"size\":99999}"
        )
        let json = "{\"files\":["
            + files.joined(separator: ",") + "]}"
        #expect(throws: DiscoverError.self) {
            try DiscoverParser.primaryArchiveFile(
                identifier: "item",
                metadataData: Data(json.utf8)
            )
        }
    }

    @Test func metadataWithinCapStillWorks() throws {
        let json = "{\"files\":["
            + "{\"name\":\"book.pdf\",\"size\":1234}]}"
        let primary = try DiscoverParser.primaryArchiveFile(
            identifier: "item",
            metadataData: Data(json.utf8)
        )
        #expect(primary.fileName == "book.pdf")
        #expect(primary.size == 1234)
    }
}
