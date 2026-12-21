import FluxoraOrganize
import Foundation
import Testing

@Suite("Download categorizer")
struct CategorizerTests {
    @Test func documents() {
        #expect(DownloadCategorizer.category(
            forFilename: "paper.PDF") == .documents)
        #expect(DownloadCategorizer.category(
            forExtension: "epub") == .documents)
        #expect(DownloadCategorizer.category(
            forExtension: ".xlsx") == .documents)
    }

    @Test func archives() {
        #expect(DownloadCategorizer.category(
            forFilename: "backup.tar.gz") == .archives)
        #expect(DownloadCategorizer.category(
            forFilename: "app.dmg") == .archives)
        #expect(DownloadCategorizer.category(
            forExtension: "7z") == .archives)
    }

    @Test func mediaAndImages() {
        #expect(DownloadCategorizer.category(
            forFilename: "song.mp3") == .media)
        #expect(DownloadCategorizer.category(
            forFilename: "clip.MKV") == .media)
        #expect(DownloadCategorizer.category(
            forFilename: "photo.jpeg") == .images)
        #expect(DownloadCategorizer.category(
            forFilename: "shot.png") == .images)
    }

    @Test func unknownIsOther() {
        #expect(DownloadCategorizer.category(
            forFilename: "file.xyz") == .other)
        #expect(DownloadCategorizer.category(
            forFilename: "noextension") == .other)
        #expect(DownloadCategorizer.category(
            forExtension: "") == .other)
    }

    @Test func urlAndDestination() {
        let url = URL(
            string: "https://example.com/a/b/report.pdf?x=1"
        )!
        #expect(DownloadCategorizer.category(forURL: url)
            == .documents)
        let dest = DownloadCategorizer.destination(
            base: URL(fileURLWithPath: "/tmp/Downloads"),
            category: .documents
        )
        #expect(dest.path == "/tmp/Downloads/Documents")
    }
}

@Suite("Speed limit choices")
struct SpeedLimitTests {
    @Test func values() {
        #expect(SpeedLimit.off.bytesPerSecond == nil)
        #expect(SpeedLimit.kb512.bytesPerSecond == 524_288)
        #expect(SpeedLimit.mb5.bytesPerSecond == 5_242_880)
    }

    @Test func persistedFallback() {
        #expect(SpeedLimit.fromPersisted(524_288) == .kb512)
        #expect(SpeedLimit.fromPersisted(0) == .off)
        #expect(SpeedLimit.fromPersisted(12345) == .off)
    }
}

@Suite("History CSV")
struct HistoryCSVTests {
    @Test func headerAndRow() {
        let csv = HistoryCSV.build(entries: [
            HistoryEntry(
                filename: "report.pdf",
                url: "https://example.com/report.pdf",
                state: "completed",
                sizeBytes: 1234,
                completedDate: Date(
                    timeIntervalSince1970: 1_766_000_000
                ),
                destination: "/Users/x/Downloads/report.pdf"
            ),
        ])
        let lines = csv.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(String(lines[0]) == HistoryCSV.header)
        #expect(lines[1].contains("report.pdf"))
        #expect(lines[1].contains(",1234,"))
        #expect(lines[1].contains("2025-")) // ISO date
    }

    @Test func escaping() {
        let csv = HistoryCSV.build(entries: [
            HistoryEntry(
                filename: "a,b \"quoted\".pdf",
                url: "https://example.com/a,b",
                state: "failed",
                destination: "/tmp/x\ny"
            ),
        ])
        #expect(csv.contains("\"a,b \"\"quoted\"\".pdf\""))
        #expect(csv.contains("\"https://example.com/a,b\""))
        #expect(csv.contains("\"/tmp/x\ny\""))
    }

    @Test func emptyFieldsAndEmptyHistory() {
        #expect(HistoryCSV.build(entries: [])
            == HistoryCSV.header + "\n")
        let csv = HistoryCSV.build(entries: [
            HistoryEntry(
                filename: "x.zip", url: "magnet:?xt=1",
                state: "running", destination: "/tmp"
            ),
        ])
        #expect(csv.contains("x.zip,magnet:?xt=1,running,,,/tmp"))
    }
}

@Suite("Link extractor (Phase 14 batch add)")
struct LinkExtractorTests {
    private func values(_ text: String) -> [String] {
        LinkExtractor.extractLinks(from: text).map(\.value)
    }

    @Test func singleLink() {
        #expect(values("https://example.com/file.zip")
            == ["https://example.com/file.zip"])
        #expect(LinkExtractor.extractLinks(
            from: "https://example.com/file.zip"
        ).first?.kind == .web)
    }

    @Test func onePerLineAndWhitespaceSeparated() {
        let text = """
            https://example.com/a.zip
            https://example.com/b.zip https://example.com/c.zip

            http://example.com/d.zip
            """
        #expect(values(text) == [
            "https://example.com/a.zip",
            "https://example.com/b.zip",
            "https://example.com/c.zip",
            "http://example.com/d.zip",
        ])
    }

    @Test func embeddedInProseWithPunctuation() {
        let text = "Get it from (https://example.com/a.zip), "
            + "then see [mirror](https://example.com/b.zip). "
            + "Or <https://example.com/c.zip>!"
        #expect(values(text) == [
            "https://example.com/a.zip",
            "https://example.com/b.zip",
            "https://example.com/c.zip",
        ])
    }

    @Test func balancedBracketsKept() {
        #expect(values(
            "https://example.com/file_(1).zip"
        ) == ["https://example.com/file_(1).zip"])
    }

    @Test func queryStringPreserved() {
        #expect(values(
            "https://example.com/dl?id=42&token=a%20b done"
        ) == ["https://example.com/dl?id=42&token=a%20b"])
    }

    @Test func duplicatesRemovedPreservingOrder() {
        let text = """
            https://example.com/b.zip
            https://example.com/a.zip
            https://example.com/b.zip
            """
        #expect(values(text) == [
            "https://example.com/b.zip",
            "https://example.com/a.zip",
        ])
    }

    @Test func schemeAndHostCaseDedupesPathCaseDoesNot() {
        #expect(values(
            "HTTPS://EXAMPLE.com/a.zip "
                + "https://example.com/a.zip"
        ) == ["HTTPS://EXAMPLE.com/a.zip"])
        #expect(values(
            "https://example.com/A.zip "
                + "https://example.com/a.zip"
        ).count == 2)
    }

    @Test func magnetLink() {
        let magnet = "magnet:?xt=urn:btih:"
            + "0123456789abcdef0123456789abcdef01234567"
            + "&dn=Example"
        let links = LinkExtractor.extractLinks(
            from: "try \(magnet) please"
        )
        #expect(links.count == 1)
        #expect(links.first?.kind == .magnet)
        #expect(links.first?.value == magnet)
    }

    @Test func magnetDedupesByInfoHash() {
        let hash = "0123456789ABCDEF0123456789abcdef01234567"
        let text = "magnet:?xt=urn:btih:\(hash)&dn=One\n"
            + "magnet:?xt=urn:btih:"
            + "\(hash.lowercased())&dn=Two"
        #expect(values(text).count == 1)
    }

    @Test func mixedWebAndMagnetKeepOrder() {
        let text = "magnet:?xt=urn:btih:abc123\n"
            + "https://example.com/a.zip\n"
            + "magnet:?xt=urn:btih:def456"
        #expect(LinkExtractor.extractLinks(from: text)
            .map(\.kind) == [.magnet, .web, .magnet])
    }

    @Test func junkIgnored() {
        let text = """
            ftp://example.com/a.zip
            www.example.com/b.zip
            example.com/c.zip
            magnet:?dn=NoHashHere
            https://
            just some words
            """
        #expect(values(text).isEmpty)
    }

    @Test func emptyAndWhitespaceOnly() {
        #expect(values("").isEmpty)
        #expect(values("  \n\t ").isEmpty)
    }

    @Test func credentialsLinkStillExtracted() {
        // The app validator rejects these with a reason;
        // the parser must not silently drop them.
        #expect(values(
            "https://user:pass@example.com/a.zip"
        ) == ["https://user:pass@example.com/a.zip"])
    }

    @Test func trailingSentencePeriodStripped() {
        #expect(values(
            "Download https://example.com/a.zip."
        ) == ["https://example.com/a.zip"])
    }
}

@Suite("Categorize destination helper (Phase 15)")
struct DestinationHelperTests {
    private let base = URL(
        fileURLWithPath: "/tmp/Downloads", isDirectory: true
    )

    @Test func pdfGoesToDocumentsWhenOn() {
        let dest = DownloadCategorizer.destination(
            base: base,
            url: URL(
                string: "https://example.com/dummy.pdf"
            )!,
            categorize: true
        )
        #expect(dest.path == "/tmp/Downloads/Documents")
    }

    @Test func pdfStaysInBaseWhenOff() {
        let dest = DownloadCategorizer.destination(
            base: base,
            url: URL(
                string: "https://example.com/dummy.pdf"
            )!,
            categorize: false
        )
        #expect(dest.path == "/tmp/Downloads")
    }

    @Test func epubGoesToDocumentsWhenOn() {
        let dest = DownloadCategorizer.destination(
            base: base,
            url: URL(
                string: "https://example.com/book.epub?dl=1"
            )!,
            categorize: true
        )
        #expect(dest.path == "/tmp/Downloads/Documents")
    }

    @Test func unknownExtensionGoesToOtherWhenOn() {
        let dest = DownloadCategorizer.destination(
            base: base,
            url: URL(
                string: "https://example.com/file.xyz"
            )!,
            categorize: true
        )
        #expect(dest.path == "/tmp/Downloads/Other")
    }

    @Test func filenameVariant() {
        #expect(DownloadCategorizer.destination(
            base: base, filename: "report.PDF",
            categorize: true
        ).path == "/tmp/Downloads/Documents")
        #expect(DownloadCategorizer.destination(
            base: base, filename: "report.PDF",
            categorize: false
        ).path == "/tmp/Downloads")
    }

    @Test func fixedCategoryVariant() {
        #expect(DownloadCategorizer.destination(
            base: base, category: .media, categorize: true
        ).path == "/tmp/Downloads/Media")
        #expect(DownloadCategorizer.destination(
            base: base, category: .torrents,
            categorize: false
        ).path == "/tmp/Downloads")
    }
}

@Suite("Archive extractor plan (Phase 15)")
struct ArchiveExtractorTests {
    @Test func recognizesArchives() {
        for name in [
            "a.zip", "a.ZIP", "a.tar", "a.tar.gz",
            "a.tgz", "a.tar.bz2", "a.tar.xz", "a.7z",
            "a.rar",
        ] {
            #expect(
                ArchiveExtractor.isArchive(filename: name),
                "\(name) should be an archive"
            )
        }
    }

    @Test func rejectsNonArchives() {
        // Plain .gz/.bz2/.xz are single compressed files;
        // .dmg/.iso/.pkg are images/installers.
        for name in [
            "a.pdf", "a.gz", "a.bz2", "a.xz", "a.dmg",
            "a.iso", "a.pkg", "noextension", ".zip",
        ] {
            #expect(
                !ArchiveExtractor.isArchive(filename: name),
                "\(name) should not be an archive"
            )
        }
    }

    @Test func kinds() {
        #expect(ArchiveExtractor.kind(
            forFilename: "a.zip") == .zip)
        #expect(ArchiveExtractor.kind(
            forFilename: "a.tar.gz") == .tar)
        #expect(ArchiveExtractor.kind(
            forFilename: "a.tgz") == .tar)
        #expect(ArchiveExtractor.kind(
            forFilename: "a.7z") == .sevenZip)
        #expect(ArchiveExtractor.kind(
            forFilename: "a.rar") == .sevenZip)
        #expect(ArchiveExtractor.kind(
            forFilename: "a.pdf") == nil)
    }

    @Test func outputFolderNames() {
        #expect(ArchiveExtractor.outputFolderName(
            forFilename: "backup.tar.gz") == "backup")
        #expect(ArchiveExtractor.outputFolderName(
            forFilename: "backup.TAR.BZ2") == "backup")
        #expect(ArchiveExtractor.outputFolderName(
            forFilename: "my.files.zip") == "my.files")
        #expect(ArchiveExtractor.outputFolderName(
            forFilename: "photos.tgz") == "photos")
        #expect(ArchiveExtractor.outputFolderName(
            forFilename: "a.pdf") == nil)
        #expect(ArchiveExtractor.outputFolderName(
            forFilename: ".tar.gz") == nil)
    }

    @Test func collisionNaming() {
        let archive = URL(
            fileURLWithPath: "/tmp/Downloads/backup.zip"
        )
        #expect(ArchiveExtractor.outputDirectory(
            forArchiveAt: archive, existingNames: []
        )?.path == "/tmp/Downloads/backup")
        #expect(ArchiveExtractor.outputDirectory(
            forArchiveAt: archive,
            existingNames: ["backup"]
        )?.path == "/tmp/Downloads/backup (1)")
        #expect(ArchiveExtractor.outputDirectory(
            forArchiveAt: archive,
            existingNames: ["backup", "backup (1)"]
        )?.path == "/tmp/Downloads/backup (2)")
        // APFS is case-insensitive by default.
        #expect(ArchiveExtractor.outputDirectory(
            forArchiveAt: archive,
            existingNames: ["BACKUP"]
        )?.path == "/tmp/Downloads/backup (1)")
    }

    @Test func zipPlanUsesDitto() {
        let plan = ArchiveExtractor.plan(
            archiveURL: URL(
                fileURLWithPath: "/tmp/Downloads/a.zip"
            ),
            existingNames: ["a"],
            sevenZipPath: nil
        )
        #expect(plan?.kind == .zip)
        #expect(plan?.toolPath == "/usr/bin/ditto")
        #expect(plan?.arguments == [
            "-x", "-k", "/tmp/Downloads/a.zip",
            "/tmp/Downloads/a (1)",
        ])
        #expect(plan?.outputDirectory.path
            == "/tmp/Downloads/a (1)")
    }

    @Test func tarPlanUsesTar() {
        for name in [
            "a.tar", "a.tar.gz", "a.tgz", "a.tar.bz2",
            "a.tar.xz",
        ] {
            let plan = ArchiveExtractor.plan(
                archiveURL: URL(
                    fileURLWithPath: "/tmp/Downloads/\(name)"
                ),
                existingNames: [],
                sevenZipPath: nil
            )
            #expect(plan?.kind == .tar, "\(name)")
            #expect(plan?.toolPath == "/usr/bin/tar")
            #expect(plan?.arguments == [
                "-xf", "/tmp/Downloads/\(name)",
                "-C", "/tmp/Downloads/a",
            ], "\(name)")
        }
    }

    @Test func sevenZipNeedsTool() {
        let archive = URL(
            fileURLWithPath: "/tmp/Downloads/a.7z"
        )
        // No 7z installed: no plan, caller skips silently.
        #expect(ArchiveExtractor.plan(
            archiveURL: archive, existingNames: [],
            sevenZipPath: nil
        ) == nil)
        let plan = ArchiveExtractor.plan(
            archiveURL: archive, existingNames: [],
            sevenZipPath: "/opt/homebrew/bin/7z",
            sevenZipBanner: "7-Zip 25.01 (arm64)"
        )
        #expect(plan?.kind == .sevenZip)
        #expect(plan?.toolPath == "/opt/homebrew/bin/7z")
        #expect(plan?.arguments == [
            "x", "-y", "-o/tmp/Downloads/a",
            "/tmp/Downloads/a.7z",
        ])
    }

    @Test func rarUsesSevenZipTool() {
        let plan = ArchiveExtractor.plan(
            archiveURL: URL(
                fileURLWithPath: "/tmp/Downloads/a.rar"
            ),
            existingNames: [],
            sevenZipPath: "/usr/local/bin/7zz",
            sevenZipBanner: "7-Zip 25.01 (arm64)"
        )
        #expect(plan?.kind == .sevenZip)
        #expect(plan?.toolPath == "/usr/local/bin/7zz")
    }

    @Test func nonArchiveHasNoPlan() {
        #expect(ArchiveExtractor.plan(
            archiveURL: URL(
                fileURLWithPath: "/tmp/Downloads/a.pdf"
            ),
            existingNames: [],
            sevenZipPath: "/opt/homebrew/bin/7z"
        ) == nil)
    }
}
