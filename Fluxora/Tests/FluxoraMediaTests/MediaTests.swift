import FluxoraMedia
import Foundation
import Testing

// Phase 9 media tests: pure parser, argument builder, and
// tool discovery with injected search paths. No network, no
// real yt-dlp invocation.

@Suite("Media progress parser")
struct MediaProgressParserTests {
    @Test func parsesProgressLine() {
        let event = MediaProgressParser.parse(
            line: "[download]  42.3% of  10.00MiB at  1.23MiB/s "
                + "ETA 00:05"
        )
        #expect(event == .progress(
            percent: 42.3,
            total: "10.00MiB",
            speed: "1.23MiB/s",
            eta: "00:05"
        ))
    }

    @Test func parsesApproximateTotalAndUnknownSpeed() {
        let event = MediaProgressParser.parse(
            line: "[download]  3.1% of ~50.00MiB at Unknown "
                + "ETA Unknown"
        )
        #expect(event == .progress(
            percent: 3.1, total: "50.00MiB", speed: nil, eta: nil
        ))
    }

    @Test func parsesCompleteProgress() {
        let event = MediaProgressParser.parse(
            line: "[download] 100% of 5.40MiB in 00:03"
        )
        #expect(event == .progress(
            percent: 100, total: "5.40MiB", speed: nil, eta: nil
        ))
    }

    @Test func parsesDestination() {
        let event = MediaProgressParser.parse(
            line: "[download] Destination: "
                + "/Users/x/Downloads/My Video.f137.mp4"
        )
        #expect(event == .destination(
            path: "/Users/x/Downloads/My Video.f137.mp4"
        ))
    }

    @Test func parsesMergerQuotedPath() {
        let event = MediaProgressParser.parse(
            line: "[Merger] Merging formats into "
                + "\"/Users/x/Downloads/My Video.mp4\""
        )
        #expect(event == .merging(
            path: "/Users/x/Downloads/My Video.mp4"
        ))
    }

    @Test func parsesExtractAudioDestination() {
        let event = MediaProgressParser.parse(
            line: "[ExtractAudio] Destination: "
                + "/Users/x/Downloads/Song.mp3"
        )
        #expect(event == .extractingAudio(
            path: "/Users/x/Downloads/Song.mp3"
        ))
    }

    @Test func parsesAlreadyDownloaded() {
        let event = MediaProgressParser.parse(
            line: "[download] /Users/x/Downloads/Song.mp3 "
                + "has already been downloaded"
        )
        #expect(event == .alreadyDownloaded(
            path: "/Users/x/Downloads/Song.mp3"
        ))
    }

    @Test func parsesErrorLine() {
        let event = MediaProgressParser.parse(
            line: "ERROR: [youtube] abc: Video unavailable"
        )
        #expect(event == .error(
            message: "[youtube] abc: Video unavailable"
        ))
    }

    @Test func ignoresUnknownAndEmptyLines() {
        #expect(MediaProgressParser.parse(line: "") == nil)
        #expect(MediaProgressParser.parse(
            line: "[youtube] abc: Downloading webpage"
        ) == nil)
        #expect(MediaProgressParser.parse(
            line: "[info] abc: Downloading 1 format(s): 137+140"
        ) == nil)
    }

    @Test func keepsUnicodePaths() {
        let event = MediaProgressParser.parse(
            line: "[download] Destination: "
                + "/Users/x/Downloads/සිංහල ගීතය.m4a"
        )
        #expect(event == .destination(
            path: "/Users/x/Downloads/සිංහල ගීතය.m4a"
        ))
    }
}

@Suite("Media argument builder")
struct MediaArgumentsTests {
    private func request(
        format: MediaFormat,
        playlist: Bool = false
    ) -> MediaRequest {
        MediaRequest(
            url: URL(string: "https://example.com/watch?v=abc")!,
            format: format,
            destinationDirectory: URL(
                fileURLWithPath: "/tmp/downloads",
                isDirectory: true
            ),
            playlist: playlist
        )
    }

    @Test func bestVideoArguments() {
        let args = MediaArguments.build(
            request: request(format: .bestVideo)
        )
        #expect(args.contains("--continue"))
        #expect(args.contains("--newline"))
        #expect(args.contains("--no-playlist"))
        #expect(args.contains("bv*[ext=mp4]+ba[ext=m4a]/bv*+ba/b"))
        #expect(args.contains("--merge-output-format"))
        #expect(args.contains("mp4"))
        #expect(args.last == "https://example.com/watch?v=abc")
        #expect(args[args.count - 2] == "--")
    }

    @Test func video720CapsHeight() {
        let args = MediaArguments.build(
            request: request(format: .video720)
        )
        let selector = args[args.firstIndex(of: "-f")! + 1]
        // BUG-07: exact selector, no unrestricted `/b`.
        #expect(selector == "bv*[height<=720][ext=mp4]"
            + "+ba[ext=m4a]/bv*[height<=720]+ba"
            + "/b[height<=720]")
    }

    @Test func qualityLadderCapsHeight() {
        for (format, height) in [
            (MediaFormat.video144, 144),
            (.video240, 240), (.video360, 360),
            (.video480, 480), (.video1080, 1080),
            (.video1440, 1440), (.video2160, 2160),
        ] {
            let args = MediaArguments.build(
                request: request(format: format)
            )
            let selector =
                args[args.firstIndex(of: "-f")! + 1]
            #expect(selector == "bv*[height<=\(height)]"
                + "[ext=mp4]+ba[ext=m4a]"
                + "/bv*[height<=\(height)]+ba"
                + "/b[height<=\(height)]")
            for alternative in selector.split(separator: "/") {
                #expect(
                    alternative.contains("height<=\(height)")
                )
            }
            #expect(args.contains("--merge-output-format"))
            #expect(format.maxHeight == height)
            #expect(
                MediaFormat.video(maxHeight: height)
                    == format
            )
        }
        #expect(MediaFormat.video(maxHeight: 999) == nil)
        #expect(MediaFormat.bestVideo.maxHeight == nil)
    }

    @Test func audioMP3Extracts() {
        let args = MediaArguments.build(
            request: request(format: .audioMP3)
        )
        #expect(args.contains("-x"))
        #expect(args.contains("--audio-format"))
        #expect(args.contains("mp3"))
        #expect(!args.contains("--merge-output-format"))
    }

    @Test func audioM4AExtracts() {
        let args = MediaArguments.build(
            request: request(format: .audioM4A)
        )
        #expect(args.contains("m4a"))
        #expect(args.contains("ba[ext=m4a]/ba/b"))
    }

    @Test func playlistTemplateAndFlag() {
        let args = MediaArguments.build(
            request: request(format: .bestVideo, playlist: true)
        )
        #expect(args.contains("--yes-playlist"))
        let output = args[args.firstIndex(of: "-o")! + 1]
        #expect(output.contains("%(playlist_title)s"))
        #expect(output.hasPrefix("/tmp/downloads/"))
    }

    @Test func singleTemplateKeepsUnicodeTitles() {
        let args = MediaArguments.build(
            request: request(format: .bestVideo)
        )
        let output = args[args.firstIndex(of: "-o")! + 1]
        #expect(output == "/tmp/downloads/%(title)s.%(ext)s")
        #expect(!args.contains("--restrict-filenames"))
    }

    @Test func ffmpegLocationPassedWhenKnown() {
        let args = MediaArguments.build(
            request: request(format: .audioMP3),
            ffmpeg: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        )
        #expect(args.contains("--ffmpeg-location"))
        #expect(args.contains("/opt/homebrew/bin/ffmpeg"))
    }
}

@Suite("Media tool discovery")
struct ToolDiscoveryTests {
    private func makeExecutable(
        named name: String,
        in directory: URL
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: url.path
        )
        return url
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-media-tests-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        return directory
    }

    @Test func findsToolInSearchPath() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let expected = try makeExecutable(
            named: "yt-dlp", in: directory
        )
        let found = ToolDiscovery.locate(
            .ytDlp,
            searchPaths: [directory.path],
            environment: [:]
        )
        #expect(found == expected)
    }

    @Test func pathIsNotSearchedForTools() throws {
        // Phase 22 (M11): PATH is never searched; only
        // fixed trusted directories are.
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        _ = try makeExecutable(
            named: "ffmpeg", in: directory
        )
        let found = ToolDiscovery.locate(
            .ffmpeg,
            searchPaths: [],
            environment: ["PATH": "/nonexistent:\(directory.path)"]
        )
        #expect(found == nil)
    }

    @Test func missingToolReturnsNil() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let found = ToolDiscovery.locate(
            .ytDlp,
            searchPaths: [directory.path],
            environment: ["PATH": ""]
        )
        #expect(found == nil)
    }

    @Test func discoversAria2cAlongsideMediaTools() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let ytDlp = try makeExecutable(
            named: "yt-dlp", in: directory
        )
        let aria2c = try makeExecutable(
            named: "aria2c", in: directory
        )
        let tools = ToolDiscovery.discover(
            searchPaths: [directory.path],
            environment: [:]
        )
        #expect(tools.ytDlp == ytDlp)
        #expect(tools.aria2c == aria2c)
        #expect(tools.ffmpeg == nil)
        #expect(MediaTool.aria2c.installCommand
            == "brew install aria2")
    }

    @Test func nonExecutableFileIsIgnored() throws {
        let directory = try makeDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appendingPathComponent("yt-dlp")
        try Data("not a tool".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: url.path
        )
        let found = ToolDiscovery.locate(
            .ytDlp,
            searchPaths: [directory.path],
            environment: [:]
        )
        #expect(found == nil)
    }
}

@Suite("Media link detector")
struct MediaLinkDetectorTests {
    @Test func youtubeWatchPageIsMedia() {
        let url = URL(
            string: "https://www.youtube.com/watch?v=0kbWMfwzbQo"
        )!
        #expect(MediaLinkDetector.isMediaPage(url))
    }

    @Test func shortAndSubdomainHostsAreMedia() {
        #expect(MediaLinkDetector.isMediaPage(
            URL(string: "https://youtu.be/abc123")!
        ))
        #expect(MediaLinkDetector.isMediaPage(
            URL(string: "https://m.tiktok.com/v/123")!
        ))
        #expect(MediaLinkDetector.isMediaPage(
            URL(string: "https://music.youtube.com/watch?v=x")!
        ))
    }

    @Test func directFilesAreNeverMedia() {
        #expect(!MediaLinkDetector.isMediaPage(
            URL(string: "https://www.youtube.com/file.mp4")!
        ))
        #expect(!MediaLinkDetector.isMediaPage(
            URL(string: "https://example.com/video.mp4")!
        ))
        #expect(!MediaLinkDetector.isMediaPage(
            URL(string: "https://example.com/paper.pdf")!
        ))
    }

    @Test func ordinaryPagesAreNotMedia() {
        #expect(!MediaLinkDetector.isMediaPage(
            URL(string: "https://example.com/article")!
        ))
        // Lookalike host must not match by suffix tricks.
        #expect(!MediaLinkDetector.isMediaPage(
            URL(string: "https://notyoutube.com/watch?v=x")!
        ))
        #expect(!MediaLinkDetector.isMediaPage(
            URL(string: "https://youtube.com.evil.example/watch")!
        ))
    }
}

@Suite("Media speed limit (Phase 12)")
struct MediaSpeedLimitTests {
    @Test func limitRateArgument() {
        let request = MediaRequest(
            url: URL(string: "https://example.com/watch?v=abc")!,
            format: .video720,
            destinationDirectory: URL(
                fileURLWithPath: "/tmp/downloads"
            ),
            speedLimitBytesPerSecond: 524_288
        )
        let args = MediaArguments.build(request: request)
        let index = args.firstIndex(of: "--limit-rate")
        #expect(index != nil)
        #expect(args[index! + 1] == "524288")
    }

    @Test func noLimitByDefault() {
        let request = MediaRequest(
            url: URL(string: "https://example.com/watch?v=abc")!,
            format: .bestVideo,
            destinationDirectory: URL(
                fileURLWithPath: "/tmp/downloads"
            )
        )
        #expect(!MediaArguments.build(request: request)
            .contains("--limit-rate"))
        // Non-positive limits normalize to unlimited.
        let zero = MediaRequest(
            url: request.url, format: .bestVideo,
            destinationDirectory: request.destinationDirectory,
            speedLimitBytesPerSecond: 0
        )
        #expect(zero.speedLimitBytesPerSecond == nil)
    }
}

@Suite("Media fast download (Phase 20)")
struct MediaFastDownloadTests {
    private let aria2 = URL(
        fileURLWithPath: "/opt/homebrew/bin/aria2c"
    )

    private func request(
        fastDownload: Bool = true,
        speedLimit: Int? = nil
    ) -> MediaRequest {
        MediaRequest(
            url: URL(string: "https://example.com/watch?v=abc")!,
            format: .video720,
            destinationDirectory: URL(
                fileURLWithPath: "/tmp/downloads",
                isDirectory: true
            ),
            speedLimitBytesPerSecond: speedLimit,
            fastDownload: fastDownload
        )
    }

    @Test func fastDownloadDefaultsOn() {
        let plain = MediaRequest(
            url: URL(string: "https://example.com/watch?v=abc")!,
            format: .bestVideo,
            destinationDirectory: URL(
                fileURLWithPath: "/tmp/downloads"
            )
        )
        #expect(plain.fastDownload)
    }

    @Test func fastWithAria2UsesExternalDownloader() {
        let args = MediaArguments.build(
            request: request(), aria2: aria2,
            ytDlpVersion: "2026.12.12"
        )
        let fragments = args.firstIndex(
            of: "--concurrent-fragments"
        )
        #expect(fragments != nil)
        #expect(args[fragments! + 1] == "8")
        let external = args.firstIndex(
            of: "--external-downloader"
        )
        #expect(external != nil)
        // Phase 22 (M11): absolute path, never PATH lookup.
        #expect(args[external! + 1] == aria2.path)
        let native = args.firstIndex(of: "--downloader")
        #expect(native != nil)
        #expect(args[native! + 1] == "dash,m3u8:native")
        let externalArgs = args.firstIndex(
            of: "--external-downloader-args"
        )
        #expect(externalArgs != nil)
        #expect(args[externalArgs! + 1]
            == "aria2c:-x 8 -s 8 -k 1M"
                + " --summary-interval=1"
                + " --console-log-level=notice"
                + " --no-conf=true"
                + " --follow-metalink=false"
                + " --bt-save-metadata=false"
                + " --follow-torrent=false"
                + " --seed-time=0"
                + " --enable-dht=false"
                + " --enable-peer-exchange=false"
                + " --bt-enable-lpd=false")
        // URL still guarded at the end.
        #expect(args.last == "https://example.com/watch?v=abc")
        #expect(args[args.count - 2] == "--")
    }

    @Test func fastWithoutAria2OnlyConcurrentFragments() {
        let args = MediaArguments.build(request: request())
        #expect(args.contains("--concurrent-fragments"))
        #expect(!args.contains("--external-downloader"))
        #expect(!args.contains("--external-downloader-args"))
    }

    @Test func speedLimitDisablesExternalDownloader() {
        // --limit-rate does not govern aria2c, so the limit
        // wins; fragment concurrency (which it does govern)
        // stays.
        let args = MediaArguments.build(
            request: request(speedLimit: 524_288),
            aria2: aria2
        )
        #expect(args.contains("--limit-rate"))
        #expect(args.contains("--concurrent-fragments"))
        #expect(!args.contains("--external-downloader"))
        #expect(!args.contains("--external-downloader-args"))
    }

    @Test func fastOffAddsNeither() {
        let args = MediaArguments.build(
            request: request(fastDownload: false),
            aria2: aria2
        )
        #expect(!args.contains("--concurrent-fragments"))
        #expect(!args.contains("--external-downloader"))
        #expect(!args.contains("--external-downloader-args"))
        // A limit still applies with fast download off.
        let limited = MediaArguments.build(
            request: request(
                fastDownload: false, speedLimit: 524_288
            ),
            aria2: aria2
        )
        #expect(limited.contains("--limit-rate"))
        #expect(!limited.contains("--concurrent-fragments"))
        #expect(!limited.contains("--external-downloader"))
    }
}

@Suite("Media aria2 progress parser (Phase 20)")
struct MediaAria2ParserTests {
    @Test func parsesAria2SummaryLine() {
        let event = MediaProgressParser.parse(
            line: "[#abc123 10MiB/100MiB(10%) CN:8"
                + " DL:5MiB ETA:18s]"
        )
        #expect(event == .progress(
            percent: 10,
            total: "100MiB",
            speed: "5MiB/s",
            eta: "18s"
        ))
    }

    @Test func parsesAria2SpeedWithPerSecondSuffix() {
        let event = MediaProgressParser.parse(
            line: "[#abc123 10MiB/100MiB(10%) CN:8"
                + " DL:5.0MiB/s ETA:18s]"
        )
        #expect(event == .progress(
            percent: 10,
            total: "100MiB",
            speed: "5.0MiB/s",
            eta: "18s"
        ))
    }

    @Test func parsesAria2FileLineStrippingPartSuffix() {
        #expect(MediaProgressParser.parse(
            line: "FILE: /Users/x/Downloads/My Video.mp4.part"
        ) == .destination(
            path: "/Users/x/Downloads/My Video.mp4"
        ))
        #expect(MediaProgressParser.parse(
            line: "FILE: /Users/x/Downloads/My Video.mp4"
        ) == .destination(
            path: "/Users/x/Downloads/My Video.mp4"
        ))
    }

    @Test func aria2LineWithoutPercentIsIgnored() {
        // Total not known yet: no fabricated 0% progress.
        #expect(MediaProgressParser.parse(
            line: "[#abc123 0B/0B CN:0 DL:0B]"
        ) == nil)
    }

    @Test func parsesNewestCarriageReturnSegment() {
        let line = "[#abc123 5MiB/100MiB(5%) CN:8"
            + " DL:5MiB ETA:19s]\r"
            + "[#abc123 10MiB/100MiB(10%) CN:8"
            + " DL:5MiB ETA:18s]"
        #expect(MediaProgressParser.parse(line: line)
            == .progress(
                percent: 10,
                total: "100MiB",
                speed: "5MiB/s",
                eta: "18s"
            ))
    }
}
