import FluxoraTorrent
import Foundation
import Testing

// Phase 11 torrent tests: pure magnet parsing, argument
// building, progress parsing, and tool discovery with
// injected search paths. No network, no real aria2c
// invocation, no peers contacted.

@Suite("Magnet link parser")
struct MagnetLinkParserTests {
    // Well-known test vector shape (40 hex chars).
    let hexHash = "0123456789abcdef0123456789abcdef01234567"

    @Test func parsesHexMagnetWithNameAndTrackers() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hexHash)"
                + "&dn=Ubuntu%2024.04%20ISO"
                + "&tr=udp%3A%2F%2Ftracker.example.com%3A6969"
                + "&tr=https%3A%2F%2Ftracker2.example.com%2Fannounce"
        )
        #expect(link.infoHash == hexHash)
        #expect(link.displayName == "Ubuntu 24.04 ISO")
        #expect(link.trackers == [
            "udp://tracker.example.com:6969",
            "https://tracker2.example.com/announce",
        ])
        #expect(link.displayTitle == "Ubuntu 24.04 ISO")
    }

    @Test func normalizesUppercaseHexHash() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hexHash.uppercased())"
        )
        #expect(link.infoHash == hexHash)
        #expect(link.displayName == nil)
        #expect(link.trackers.isEmpty)
    }

    @Test func parsesBase32Hash() throws {
        // 32 base32 characters (A-Z, 2-7).
        let base32 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(base32.lowercased())"
        )
        #expect(link.infoHash == base32)
    }

    @Test func displayNamePlusBecomesSpace() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hexHash)&dn=My+File+Name"
        )
        #expect(link.displayName == "My File Name")
    }

    @Test func unknownParametersDroppedFromRawValue() throws {
        // Phase 32: canonical link is allowlist-only.
        // xl= is unmodeled and dropped; the public
        // x.pe peer hint is kept.
        let raw = "magnet:?xt=urn:btih:\(hexHash)"
            + "&xl=12345&x.pe=1.2.3.4:6881"
        let link = try MagnetLinkParser.parse(raw)
        #expect(link.rawValue
            == "magnet:?xt=urn:btih:\(hexHash)"
            + "&x.pe=1.2.3.4:6881")
        #expect(!link.rawValue.contains("xl="))
    }

    @Test func rejectsNonMagnet() {
        #expect(throws: MagnetLinkError.notMagnetLink) {
            try MagnetLinkParser.parse(
                "https://example.com/file.torrent"
            )
        }
        #expect(!MagnetLinkParser.looksLikeMagnetLink(
            "https://example.com"
        ))
        #expect(MagnetLinkParser.looksLikeMagnetLink(
            "  magnet:?xt=urn:btih:\(hexHash) "
        ))
    }

    @Test func rejectsMissingInfoHash() {
        #expect(throws: MagnetLinkError.missingInfoHash) {
            try MagnetLinkParser.parse(
                "magnet:?dn=No+Hash+Here"
            )
        }
    }

    @Test func rejectsV2Magnet() {
        #expect(throws: MagnetLinkError.unsupportedInfoHash) {
            try MagnetLinkParser.parse(
                "magnet:?xt=urn:btmh:1220"
                    + "0123456789abcdef0123456789abcdef"
                    + "0123456789abcdef0123456789abcdef"
            )
        }
    }

    @Test func rejectsBadInfoHashes() {
        // Too short, and 40 chars but not hex.
        #expect(throws: MagnetLinkError.self) {
            try MagnetLinkParser.parse(
                "magnet:?xt=urn:btih:abc123"
            )
        }
        #expect(throws: MagnetLinkError.self) {
            try MagnetLinkParser.parse(
                "magnet:?xt=urn:btih:"
                    + "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"
            )
        }
        // 32 chars but contains 0/1/8/9 (not base32).
        #expect(throws: MagnetLinkError.self) {
            try MagnetLinkParser.parse(
                "magnet:?xt=urn:btih:"
                    + "01234567890123456789012345678901"
            )
        }
    }
}

@Suite("Torrent source parsing")
struct TorrentSourceTests {
    let hexHash = "0123456789abcdef0123456789abcdef01234567"

    @Test func parsesMagnetSource() throws {
        let source = try TorrentSource.parse(
            "magnet:?xt=urn:btih:\(hexHash)&dn=Test"
        )
        #expect(source.displayTitle == "Test")
        #expect(source.aria2Argument.hasPrefix("magnet:?"))
    }

    @Test func parsesExistingTorrentFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-torrent-test-\(UUID().uuidString)"
            )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory
            .appendingPathComponent("ubuntu.torrent")
        try Data("d8:announce".utf8).write(to: file)
        let source = try TorrentSource.parse(file.path)
        #expect(source.displayTitle == "ubuntu")
        #expect(source.aria2Argument == file.path)
    }

    @Test func rejectsMissingTorrentFile() {
        #expect(throws: TorrentSourceError.self) {
            try TorrentSource.parse(
                "/nonexistent/definitely-not-here.torrent"
            )
        }
    }

    @Test func rejectsOtherInput() {
        #expect(throws: TorrentSourceError
            .notMagnetOrTorrentFile) {
            try TorrentSource.parse(
                "https://example.com/file.zip"
            )
        }
    }
}

@Suite("Torrent argument builder")
struct TorrentArgumentTests {
    let destination = URL(
        fileURLWithPath: "/Users/test/Downloads",
        isDirectory: true
    )

    private func magnetRequest(
        seedMinutes: Int = 0
    ) throws -> TorrentRequest {
        TorrentRequest(
            source: try TorrentSource.parse(
                "magnet:?xt=urn:btih:"
                    + "0123456789abcdef0123456789abcdef01234567"
            ),
            destinationDirectory: destination,
            seedMinutes: seedMinutes
        )
    }

    @Test func defaultArgumentsDoNotSeed() throws {
        let arguments = TorrentArguments.build(
            request: try magnetRequest()
        )
        #expect(arguments.contains("--no-conf=true"))
        #expect(arguments.contains(
            "--dir=/Users/test/Downloads"
        ))
        #expect(arguments.contains("--continue=true"))
        #expect(arguments.contains("--summary-interval=1"))
        #expect(arguments.contains(
            "--show-console-readout=false"
        ))
        #expect(arguments.contains("--seed-time=0"))
        #expect(!arguments.contains {
            $0.hasPrefix("--seed-ratio")
        })
        #expect(arguments.last?.hasPrefix("magnet:?") == true)
    }

    @Test func seedingArgumentsUseTimeOnly() throws {
        let arguments = TorrentArguments.build(
            request: try magnetRequest(seedMinutes: 30)
        )
        #expect(arguments.contains("--seed-time=30"))
        #expect(arguments.contains("--seed-ratio=0.0"))
        #expect(!arguments.contains("--seed-time=0"))
    }

    @Test func torrentFileArgumentIsPath() {
        let request = TorrentRequest(
            source: .torrentFile(URL(
                fileURLWithPath: "/tmp/ubuntu.torrent"
            )),
            destinationDirectory: destination
        )
        let arguments = TorrentArguments.build(request: request)
        #expect(arguments.last == "/tmp/ubuntu.torrent")
    }

    @Test func negativeSeedMinutesClampToZero() throws {
        let request = try magnetRequest(seedMinutes: -5)
        #expect(request.seedMinutes == 0)
    }
}

@Suite("Torrent progress parser")
struct TorrentProgressParserTests {
    @Test func parsesProgressLine() {
        let event = TorrentProgressParser.parse(
            line: "[#2089b0 1.2GiB/3.4GiB(35%) CN:12 SD:3 "
                + "DL:5.2MiB UL:10KiB ETA:7m30s]"
        )
        #expect(event == .progress(
            percent: 35,
            downloaded: "1.2GiB",
            total: "3.4GiB",
            peers: 12,
            seeds: 3,
            downloadSpeed: "5.2MiB/s",
            uploadSpeed: "10KiB/s",
            eta: "7m30s"
        ))
    }

    @Test func parsesMetadataPhaseWithoutPercent() {
        let event = TorrentProgressParser.parse(
            line: "[#2089b0 0B/0B CN:1 SD:0 DL:0B UL:0B]"
        )
        #expect(event == .progress(
            percent: nil,
            downloaded: nil,
            total: nil,
            peers: 1,
            seeds: 0,
            downloadSpeed: nil,
            uploadSpeed: nil,
            eta: nil
        ))
    }

    @Test func parsesSeedingLineWithoutETA() {
        let event = TorrentProgressParser.parse(
            line: "[#2089b0 3.4GiB/3.4GiB(100%) CN:5 SD:0 "
                + "DL:0B UL:100KiB]"
        )
        guard case .progress(let percent, _, _, _, _,
                             let downloadSpeed,
                             let uploadSpeed, let eta) = event
        else {
            Issue.record("expected progress, got \(String(describing: event))")
            return
        }
        #expect(percent == 100)
        #expect(downloadSpeed == nil)
        #expect(uploadSpeed == "100KiB/s")
        #expect(eta == nil)
    }

    @Test func parsesFileLine() {
        #expect(TorrentProgressParser.parse(
            line: "FILE: /Users/test/Downloads/ubuntu.iso"
        ) == .file(
            path: "/Users/test/Downloads/ubuntu.iso"
        ))
    }

    @Test func parsesDownloadCompleteWithTimestamp() {
        #expect(TorrentProgressParser.parse(
            line: "2026-12-18 17:00:00.000+05:30 [NOTICE] "
                + "Download complete: "
                + "/Users/test/Downloads/ubuntu.iso"
        ) == .downloadComplete(
            path: "/Users/test/Downloads/ubuntu.iso"
        ))
    }

    @Test func parsesErrorLines() {
        guard case .error = TorrentProgressParser.parse(
            line: "2026-12-18 17:00:00.000+05:30 [ERROR] "
                + "CUID#7 - Download aborted. URI=magnet:?xt=…"
        ) else {
            Issue.record("expected error event")
            return
        }
        guard case .error = TorrentProgressParser.parse(
            line: "Exception: [AbstractCommand.cc:351] "
                + "errorCode=1 URI=magnet:?xt=…"
        ) else {
            Issue.record("expected error event")
            return
        }
    }

    @Test func ignoresSummaryAndUnknownLines() {
        #expect(TorrentProgressParser.parse(
            line: "*** Download Progress Summary as of "
                + "Fri Dec 18 17:00:00 2026 ***"
        ) == nil)
        #expect(TorrentProgressParser.parse(
            line: "Download Results:"
        ) == nil)
        #expect(TorrentProgressParser.parse(line: "") == nil)
        #expect(TorrentProgressParser.parse(
            line: "[NOTICE] Downloading 1 item(s)"
        ) == nil)
    }

    @Test func keepsUnicodePaths() {
        #expect(TorrentProgressParser.parse(
            line: "FILE: /Users/test/Downloads/සිංහල පොත.pdf"
        ) == .file(
            path: "/Users/test/Downloads/සිංහල පොත.pdf"
        ))
    }
}

@Suite("Torrent tool discovery")
struct TorrentToolDiscoveryTests {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-aria2-test-\(UUID().uuidString)"
            )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        return directory
    }

    @Test func findsAria2cInSearchPath() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let tool = directory.appendingPathComponent("aria2c")
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: tool.path
        )
        let found = TorrentToolDiscovery.locate(
            searchPaths: [directory.path],
            environment: [:]
        )
        #expect(found?.path == tool.path)
    }

    @Test func pathIsNotSearchedForAria2c() throws {
        // Phase 22 (M11): PATH is never searched.
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let tool = directory.appendingPathComponent("aria2c")
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: tool.path
        )
        let found = TorrentToolDiscovery.locate(
            searchPaths: [],
            environment: ["PATH": directory.path]
        )
        #expect(found == nil)
    }

    @Test func missingToolReturnsNil() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let found = TorrentToolDiscovery.locate(
            searchPaths: [directory.path],
            environment: [:]
        )
        #expect(found == nil)
        #expect(TorrentTools().canDownload == false)
    }

    @Test func nonExecutableFileIsIgnored() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let tool = directory.appendingPathComponent("aria2c")
        try Data("not a tool".utf8).write(to: tool)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: tool.path
        )
        let found = TorrentToolDiscovery.locate(
            searchPaths: [directory.path],
            environment: [:]
        )
        #expect(found == nil)
    }
}

@Suite("Torrent file links")
struct TorrentFileLinkTests {
    @Test func torragePhpLinkIsTorrentFile() throws {
        let url = URL(
            string: "https://torrage.info/torrent.php"
                + "?h=6A49C5B4921F48506BF29BCF7C064D10F36E1032"
        )!
        #expect(TorrentFileLinkDetector.isTorrentFileLink(url))
        #expect(
            TorrentFileLinkDetector.infoHash(in: url)
                == "6A49C5B4921F48506BF29BCF7C064D10F36E1032"
        )
        // Cache-page link becomes a magnet built from the
        // hash (the .torrent itself is JS-token gated).
        let source = try TorrentSource.parse(url.absoluteString)
        #expect(source.aria2Argument
            == "magnet:?xt=urn:btih:"
            + "6A49C5B4921F48506BF29BCF7C064D10F36E1032")
    }

    @Test func dotTorrentPathIsTorrentFile() {
        #expect(TorrentFileLinkDetector.isTorrentFileLink(
            URL(string: "https://example.com/ubuntu.torrent")!
        ))
        #expect(TorrentFileLinkDetector.isTorrentFileLink(
            URL(
                string: "https://example.com/a.TORRENT?x=1"
            )!
        ))
    }

    @Test func ordinaryLinksAreNotTorrentFiles() {
        #expect(!TorrentFileLinkDetector.isTorrentFileLink(
            URL(string: "https://example.com/file.zip")!
        ))
        // torrent.php without a valid hash is just a page.
        #expect(!TorrentFileLinkDetector.isTorrentFileLink(
            URL(string: "https://example.com/torrent.php")!
        ))
        #expect(!TorrentFileLinkDetector.isTorrentFileLink(
            URL(
                string: "https://example.com/torrent.php?h=xyz"
            )!
        ))
        // Credentials in URL never route.
        #expect(!TorrentFileLinkDetector.isTorrentFileLink(
            URL(
                string: "https://user:pass@example.com/a.torrent"
            )!
        ))
    }

    @Test func remoteSourceFollowsTorrent() throws {
        let url = URL(
            string: "https://torrage.info/torrent.php"
                + "?h=6A49C5B4921F48506BF29BCF7C064D10F36E1032"
        )!
        let request = TorrentRequest(
            source: .remoteTorrentFile(url),
            destinationDirectory: URL(
                fileURLWithPath: "/tmp/downloads"
            )
        )
        let arguments = TorrentArguments.build(
            request: request
        )
        #expect(arguments.contains("--follow-torrent=true"))
        #expect(arguments.last == url.absoluteString)
    }
}

@Suite("Torrent fetch and seeding")
struct TorrentFetchTests {
    @Test func validTorrentDataRecognized() {
        let data = Data(
            "d8:announce12:http://x/ann4:infodee".utf8
        )
        #expect(TorrentDownloader.isValidTorrentData(data))
        #expect(!TorrentDownloader.isValidTorrentData(
            Data("<html>not a torrent</html>".utf8)
        ))
        #expect(!TorrentDownloader.isValidTorrentData(Data()))
    }

    @Test func seedingOffByDefault() throws {
        let magnet = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:"
                + "6A49C5B4921F48506BF29BCF7C064D10F36E1032"
        )
        let request = TorrentRequest(
            source: .magnet(magnet),
            destinationDirectory: URL(
                fileURLWithPath: "/tmp/downloads"
            )
        )
        #expect(request.seedMinutes == 0)
        let arguments = TorrentArguments.build(
            request: request
        )
        // aria2 exits on completion: no seeding/uploading
        // from this Mac after the download finishes.
        #expect(arguments.contains("--seed-time=0"))
    }
}

@Suite("Peer discovery")
struct PeerDiscoveryTests {
    @Test func publicTrackersAndDHTEnabled() throws {
        let magnet = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:"
                + "6A49C5B4921F48506BF29BCF7C064D10F36E1032"
        )
        let arguments = TorrentArguments.build(
            request: TorrentRequest(
                source: .magnet(magnet),
                destinationDirectory: URL(
                    fileURLWithPath: "/tmp/downloads"
                )
            )
        )
        #expect(arguments.contains("--enable-dht=true"))
        #expect(arguments.contains(
            "--enable-peer-exchange=true"
        ))
        let tracker = arguments.first {
            $0.hasPrefix("--bt-tracker=")
        }
        #expect(tracker?.contains("opentrackr") == true)
        #expect(tracker?.contains("openbittorrent") == true)
    }

    @Test func metadataPseudoFileIgnored() {
        let event = TorrentProgressParser.parse(
            line: "FILE: [MEMORY][METADATA]6a49c5b4"
        )
        #expect(event == nil)
    }
}

@Suite("Torrent speed limit (Phase 12)")
struct TorrentSpeedLimitTests {
    @Test func maxDownloadLimitArgument() throws {
        let magnet = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:"
                + "6A49C5B4921F48506BF29BCF7C064D10F36E1032"
        )
        let arguments = TorrentArguments.build(
            request: TorrentRequest(
                source: .magnet(magnet),
                destinationDirectory: URL(
                    fileURLWithPath: "/tmp/downloads"
                ),
                speedLimitBytesPerSecond: 524_288
            )
        )
        #expect(arguments.contains(
            "--max-download-limit=524288"
        ))
        // Seeding still off by default with a limit set.
        #expect(arguments.contains("--seed-time=0"))
    }

    @Test func noLimitByDefault() throws {
        let magnet = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:"
                + "6A49C5B4921F48506BF29BCF7C064D10F36E1032"
        )
        let arguments = TorrentArguments.build(
            request: TorrentRequest(
                source: .magnet(magnet),
                destinationDirectory: URL(
                    fileURLWithPath: "/tmp/downloads"
                )
            )
        )
        #expect(!arguments.contains {
            $0.hasPrefix("--max-download-limit")
        })
    }
}

// MARK: - Phase 15 file picker

@Suite("Show-files parser (Phase 15)")
struct TorrentShowFilesParserTests {
    @Test func parsesRealMultiFileListing() {
        // Real aria2 1.37 --show-files shape: two lines
        // per file, exact bytes in parentheses.
        let entries = TorrentShowFilesParser.parse("""
            Mode: multi
            Piece Length: 32KiB
            Total Length: 362KiB (371,000)
            Name: data
            Files:
            idx|path/length
            ===+==========================
              1|./data/video.mkv
               |292KiB (300,000)
              2|./data/sub/readme.txt
               |0.9KiB (1,000)
              3|./data/sub/cover.jpg
               |68KiB (70,000)
            """)
        #expect(entries == [
            TorrentFileEntry(
                index: 1, path: "data/video.mkv",
                sizeText: "292KiB", sizeBytes: 300_000
            ),
            TorrentFileEntry(
                index: 2, path: "data/sub/readme.txt",
                sizeText: "0.9KiB", sizeBytes: 1_000
            ),
            TorrentFileEntry(
                index: 3, path: "data/sub/cover.jpg",
                sizeText: "68KiB", sizeBytes: 70_000
            ),
        ])
        #expect(entries[1].displayName == "readme.txt")
    }

    @Test func parsesSingleFileListing() {
        let entries = TorrentShowFilesParser.parse("""
            Mode: single
            Piece Length: 256KiB
            Total Length: 1.2GiB (1,288,490,189)
            Name: ubuntu.iso
            Files:
            idx|path/length
            ===+==========================
              1|./ubuntu.iso
               |1.2GiB (1,288,490,189)
            """)
        #expect(entries == [
            TorrentFileEntry(
                index: 1, path: "ubuntu.iso",
                sizeText: "1.2GiB",
                sizeBytes: 1_288_490_189
            ),
        ])
    }

    @Test func parsesOneLineVariantWithExtraColumns() {
        // Tolerated variant: index|path|size, optionally
        // with completed-length/bitfield columns after.
        let entries = TorrentShowFilesParser.parse("""
            *** Download Progress Summary as of now ***
            FILE: /path/name.torrent
            idx|path/length|completed length|bitfield
            ===+===========+================+========
              1|folder/file1.mkv|1.2GiB|0|00000000
              2|folder/subs.srt|45KiB
            """)
        #expect(entries.count == 2)
        #expect(entries[0].path == "folder/file1.mkv")
        #expect(entries[0].sizeText == "1.2GiB")
        // Approximated from the binary unit.
        #expect(entries[0].sizeBytes == 1_288_490_189)
        #expect(entries[1].sizeBytes == Int64(46_080))
    }

    @Test func parsesOldSeparatorStyle() {
        // Older aria2 separated entries with ---+--- rules
        // and printed no exact byte count.
        let entries = TorrentShowFilesParser.parse("""
            idx|path/length
            ===+======================
              1|dist/base-2.6.18.iso
               |99.9MiB
            ---+----------------------
              2|dist/driver-2.6.18.iso
               |169.0MiB
            ---+----------------------
            """)
        #expect(entries.count == 2)
        #expect(entries[0].path == "dist/base-2.6.18.iso")
        #expect(entries[0].sizeBytes == 104_752_742)
        #expect(entries[1].sizeText == "169.0MiB")
    }

    @Test func ignoresGarbage() {
        #expect(TorrentShowFilesParser.parse("").isEmpty)
        #expect(TorrentShowFilesParser.parse("""
            hello world
            idx|path/length
            ===+===========
            not|a|file
              0|zero-index.mkv|1KiB
             -1|negative.mkv|1KiB
            [NOTICE] Downloading 1 item(s)
            """).isEmpty)
    }

    @Test func keepsSpacesUnicodeAndPipeInPath() {
        let entries = TorrentShowFilesParser.parse("""
            idx|path/length
            ===+===========
              1|./my folder/සිංහල පොත.pdf
               |2.5MiB (2,621,440)
              2|./my folder/file|part.mkv
               |10KiB (10,240)
            """)
        #expect(entries.count == 2)
        #expect(entries[0].path
            == "my folder/සිංහල පොත.pdf")
        // A "|" inside a two-line path is re-joined
        // (spaces around it are trimmed by the split).
        #expect(entries[1].path
            == "my folder/file|part.mkv")
    }

    @Test func sizeUnitsApproximateToBytes() {
        let entries = TorrentShowFilesParser.parse("""
              1|a.bin|0B
              2|b.bin|123B
              3|c.bin|45KiB
              4|d.bin|2MiB
              5|e.bin|1.2GiB
            """)
        let sizes: [Int64?] = entries.map(\.sizeBytes)
        let expected: [Int64?] = [
            0, 123, 45 * 1_024, 2 * 1_024 * 1_024,
            1_288_490_189,
        ]
        #expect(sizes == expected)
    }

    @Test func duplicateIndexFirstWinsAndSorted() {
        let entries = TorrentShowFilesParser.parse("""
              2|second.mkv|2KiB
              1|first.mkv|1KiB
              1|duplicate.mkv|9KiB
            """)
        let indices: [Int] = entries.map(\.index)
        #expect(indices == [1, 2])
        #expect(entries[0].path == "first.mkv")
    }

    @Test func entryWithoutSizeLineStillListed() {
        let entries = TorrentShowFilesParser.parse("""
            idx|path/length
            ===+===========
              1|./only.mkv
            """)
        #expect(entries.count == 1)
        #expect(entries.first?.index == 1)
        #expect(entries.first?.path == "only.mkv")
    }
}

@Suite("File selection (Phase 15)")
struct TorrentFileSelectionTests {
    private func magnetRequest(
        selected: [Int]?
    ) throws -> TorrentRequest {
        TorrentRequest(
            source: try TorrentSource.parse(
                "magnet:?xt=urn:btih:"
                    + "0123456789abcdef0123456789abcdef01234567"
            ),
            destinationDirectory: URL(
                fileURLWithPath: "/tmp/downloads"
            ),
            selectedFileIndices: selected
        )
    }

    @Test func selectFileArgument() throws {
        let arguments = TorrentArguments.build(
            request: try magnetRequest(selected: [1, 3])
        )
        #expect(arguments.contains("--select-file=1,3"))
        // Seeding stays off by default with a selection.
        #expect(arguments.contains("--seed-time=0"))
        #expect(arguments.last?.hasPrefix("magnet:?") == true)
    }

    @Test func noSelectFileByDefault() throws {
        for selected in [nil, []] as [[Int]?] {
            let arguments = TorrentArguments.build(
                request: try magnetRequest(
                    selected: selected
                )
            )
            #expect(!arguments.contains {
                $0.hasPrefix("--select-file")
            })
            #expect(arguments.contains("--seed-time=0"))
        }
    }

    @Test func selectionNormalizedInRequest() throws {
        let request = try magnetRequest(
            selected: [3, 1, 3, 0, -2]
        )
        #expect(request.selectedFileIndices == [1, 3])
        let arguments = TorrentArguments.build(
            request: request
        )
        #expect(arguments.contains("--select-file=1,3"))
    }

    @Test func selectionParserAcceptsCommaList() throws {
        let first: [Int] =
            try TorrentFileSelection.parse("1,3")
        #expect(first == [1, 3])
        let second: [Int] =
            try TorrentFileSelection.parse(" 3, 1 ,3 ")
        #expect(second == [1, 3])
        let third: [Int] =
            try TorrentFileSelection.parse("7")
        #expect(third == [7])
    }

    @Test func selectionParserRejectsInvalid() {
        for invalid in [
            "", " ", "0", "-1", "abc", "1,,3", "1-3",
            "1,", ",1", "1.5", "1;3",
        ] {
            #expect(
                throws: TorrentFileSelectionError.self
            ) {
                try TorrentFileSelection.parse(invalid)
            }
        }
    }

    @Test func listerWithoutAria2Throws() async {
        let lister = TorrentFileLister(tools: TorrentTools())
        do {
            _ = try await lister.listFiles(
                for: .torrentFile(URL(
                    fileURLWithPath: "/tmp/ubuntu.torrent"
                ))
            )
            Issue.record("expected aria2NotInstalled")
        } catch let error as TorrentFileListError {
            #expect(error == .aria2NotInstalled)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }
}
