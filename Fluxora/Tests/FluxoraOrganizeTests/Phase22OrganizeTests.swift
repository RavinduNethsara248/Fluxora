import FluxoraOrganize
import Foundation
import Testing

// Phase 22 organize fixes: LinkExtractor index corruption
// and quadratic bracket trimming (M5/M6), history CSV
// formula injection and URL query stripping.

@Suite("Link extractor Unicode safety (M5)")
struct LinkExtractorUnicodeTests {
    private func values(_ text: String) -> [String] {
        LinkExtractor.extractLinks(from: text).map(\.value)
    }

    @Test func dottedCapitalIBeforeLink() {
        // "İ" lowercases to two scalars ("i̇"); the old
        // lowercased-copy indices shifted and corrupted the
        // link after it.
        #expect(values(
            "İstanbul'dan indir: https://example.com/a.zip"
        ) == ["https://example.com/a.zip"])
        #expect(values(
            "İİİ https://example.com/a.zip İ https://example.com/b.zip"
        ) == [
            "https://example.com/a.zip",
            "https://example.com/b.zip",
        ])
    }

    @Test func dottedCapitalIAgainstScheme() {
        #expect(values("İİİHTTP://EXAMPLE.COM/x.zip")
            == ["HTTP://EXAMPLE.COM/x.zip"])
        #expect(values(
            "İ magnet:?xt=urn:btih:abc123 İ"
        ) == ["magnet:?xt=urn:btih:abc123"])
    }

    @Test func existingSemanticsPreserved() {
        #expect(values(
            "Get (https://example.com/a.zip), "
                + "or [mirror](https://example.com/b_(1).zip). "
                + "dup https://example.com/a.zip"
        ) == [
            "https://example.com/a.zip",
            "https://example.com/b_(1).zip",
        ])
        #expect(values(
            "ftp://example.com/a www.example.com/b "
                + "magnet:?dn=NoHash"
        ).isEmpty)
        #expect(values(
            "https://user:pass@example.com/a.zip"
        ) == ["https://user:pass@example.com/a.zip"])
    }
}

@Suite("Link extractor bracket trimming (M6)")
struct LinkExtractorBracketTests {
    private func values(_ text: String) -> [String] {
        LinkExtractor.extractLinks(from: text).map(\.value)
    }

    @Test func fiftyThousandTrailingBrackets() {
        let brackets = String(repeating: ")", count: 50_000)
        #expect(values(
            "https://example.com/a.zip" + brackets
        ) == ["https://example.com/a.zip"])
    }

    @Test func balancedPairSurvivesBracketFlood() {
        let brackets = String(repeating: ")", count: 49_999)
        #expect(values(
            "https://example.com/a_(1).zip" + brackets
        ) == ["https://example.com/a_(1).zip"])
    }

    @Test func mixedBracketKindsAndSentencePunctuation() {
        let flood = String(repeating: "]}).", count: 10_000)
        #expect(values(
            "see https://example.com/a.zip" + flood
        ) == ["https://example.com/a.zip"])
        #expect(values(
            "[https://example.com/a[1].zip]"
        ) == ["https://example.com/a[1].zip"])
    }
}

@Suite("History CSV hardening")
struct HistoryCSVHardeningTests {
    private func csv(
        filename: String = "file.bin",
        url: String = "https://example.com/file.bin",
        destination: String = "/tmp/file.bin"
    ) -> String {
        HistoryCSV.build(entries: [HistoryEntry(
            filename: filename,
            url: url,
            state: "completed",
            destination: destination
        )])
    }

    @Test func formulaPrefixesNeutralized() {
        for prefix in ["=", "+", "-", "@", "\t", "\r"] {
            let output = csv(filename: prefix + "cmd")
            #expect(
                output.contains("'\(prefix)cmd")
                    || output.contains("\"'\(prefix)cmd\""),
                "prefix \(prefix.debugDescription) not neutralized"
            )
        }
        // Every field is neutralized, not just filename.
        #expect(csv(destination: "=HYPERLINK(x)")
            .contains("'=HYPERLINK(x)"))
        #expect(csv(url: "@evil").contains("'@evil"))
    }

    @Test func ordinaryFieldsUntouched() {
        #expect(csv().contains(
            "file.bin,https://example.com/file.bin,completed,,,"
                + "/tmp/file.bin"
        ))
        // A formula character that is not first is fine.
        #expect(csv(filename: "a=b.bin").contains("a=b.bin,"))
    }

    @Test func queryFragmentAndUserinfoStripped() {
        let output = csv(
            url: "https://user:pass@example.com/dl/file.bin"
                + "?token=secret&x=1#section"
        )
        #expect(output.contains(
            "https://example.com/dl/file.bin,completed"
        ))
        #expect(!output.contains("secret"))
        #expect(!output.contains("pass"))
        #expect(!output.contains("section"))
    }

    @Test func magnetURLPreserved() {
        // A magnet link's query is the link itself.
        let magnet = "magnet:?xt=urn:btih:abc123&dn=Example"
        #expect(csv(url: magnet).contains(magnet))
    }

    @Test func quotingStillApplied() {
        #expect(csv(filename: "a,b \"quoted\".bin")
            .contains("\"a,b \"\"quoted\"\".bin\""))
        // Neutralized + quoted when both apply.
        #expect(csv(filename: "=a,b").contains("\"'=a,b\""))
    }
}
