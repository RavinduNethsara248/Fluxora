import Foundation
import Testing

@testable import FluxoraMedia

// Phase 22 media security tests: yt-dlp version floor
// (H2), playlist cap, absolute-path discovery and
// allowlisted environment (M11), capped line buffer, and
// process-group runner status decoding (M9). Pure: no
// network, no real tool invocation.

@Suite("Phase 22 yt-dlp version policy (H2)")
struct Phase22YtDlpVersionTests {
    @Test func parsesYtDlpDates() {
        #expect(MediaToolVersion.parse("2026.06.09")
            == MediaToolVersion(components: [2026, 6, 9]))
        #expect(MediaToolVersion.parse("2025.12.08")
            == MediaToolVersion(components: [2025, 12, 8]))
        // Nightly builds carry an extra component.
        let nightly = MediaToolVersion.parse(
            "2026.06.09.123456"
        )
        #expect(nightly != nil)
        #expect(nightly.map {
            $0 >= YtDlpVersionPolicy
                .minimumExternalDownloaderVersion
        } == true)
    }

    @Test func parsesToolVersionLines() {
        #expect(MediaToolVersion.parse(
            "ffmpeg version 8.0.1 Copyright (c) 2000-2026"
        ) == MediaToolVersion(components: [8, 0, 1]))
        #expect(MediaToolVersion.parse(
            "aria2 version 1.37.0"
        ) == MediaToolVersion(components: [1, 37, 0]))
    }

    @Test func unparseableVersionsFailClosed() {
        #expect(MediaToolVersion.parse("") == nil)
        #expect(MediaToolVersion.parse("unknown") == nil)
        #expect(MediaToolVersion.parse("2026") == nil)
        // A pre-release of the floor is not the floor.
        #expect(MediaToolVersion.parse("2026.06.09rc1")
            == nil)
        #expect(!YtDlpVersionPolicy
            .supportsExternalDownloader(version: nil))
        #expect(!YtDlpVersionPolicy
            .supportsExternalDownloader(version: "garbage"))
    }

    @Test func floorComparison() {
        #expect(YtDlpVersionPolicy
            .supportsExternalDownloader(
                version: "2026.06.09"
            ))
        #expect(YtDlpVersionPolicy
            .supportsExternalDownloader(
                version: "2026.12.12"
            ))
        #expect(!YtDlpVersionPolicy
            .supportsExternalDownloader(
                version: "2026.06.08"
            ))
        #expect(!YtDlpVersionPolicy
            .supportsExternalDownloader(
                version: "2025.12.08"
            ))
    }

    @Test func comparisonPadsMissingComponents() {
        let short = MediaToolVersion(components: [1, 37])
        let long = MediaToolVersion(components: [1, 37, 0])
        #expect(!(short < long))
        #expect(!(long < short))
        #expect(MediaToolVersion(components: [1, 9])
            < MediaToolVersion(components: [1, 37]))
    }

    @Test func stalenessHelper() {
        let floor = MediaToolVersion(components: [1, 37, 0])
        #expect(MediaToolVersion.isOlder(
            "aria2 version 1.36.0", than: floor
        ))
        #expect(!MediaToolVersion.isOlder(
            "aria2 version 1.37.0", than: floor
        ))
        #expect(MediaToolVersion.isOlder(nil, than: floor))
        #expect(MediaToolVersion.isOlder(
            "???", than: floor
        ))
    }
}

@Suite("Phase 22 media argument matrix (H2)")
struct Phase22MediaArgumentTests {
    private let aria2 = URL(
        fileURLWithPath: "/opt/homebrew/bin/aria2c"
    )

    private func request(
        playlist: Bool = false,
        speedLimit: Int? = nil,
        fastDownload: Bool = true
    ) throws -> MediaRequest {
        MediaRequest(
            url: try #require(URL(
                string: "https://example.com/watch?v=abc"
            )),
            format: .video720,
            destinationDirectory: URL(
                fileURLWithPath: "/tmp/downloads",
                isDirectory: true
            ),
            playlist: playlist,
            speedLimitBytesPerSecond: speedLimit,
            fastDownload: fastDownload
        )
    }

    @Test func currentYtDlpUsesAria2ByAbsolutePath() throws {
        let args = MediaArguments.build(
            request: try request(),
            aria2: aria2,
            ytDlpVersion: "2026.12.12"
        )
        let external = try #require(
            args.firstIndex(of: "--external-downloader")
        )
        // Absolute path, never a PATH-resolved name (M11).
        #expect(args[external + 1]
            == "/opt/homebrew/bin/aria2c")
        // DASH/HLS stay native (H2).
        let downloader = try #require(
            args.firstIndex(of: "--downloader")
        )
        #expect(args[downloader + 1] == "dash,m3u8:native")
        #expect(args.contains("--concurrent-fragments"))
        let externalArgs = try #require(
            args.firstIndex(of: "--external-downloader-args")
        )
        #expect(args[externalArgs + 1].hasPrefix("aria2c:-x 8"))
    }

    @Test func oldYtDlpKeepsFragmentsOnly() throws {
        let args = MediaArguments.build(
            request: try request(),
            aria2: aria2,
            ytDlpVersion: "2025.12.08"
        )
        #expect(args.contains("--concurrent-fragments"))
        #expect(!args.contains("--external-downloader"))
        #expect(!args.contains("--downloader"))
    }

    @Test func unknownYtDlpVersionKeepsFragmentsOnly()
        throws
    {
        // Nil version = not probed yet: fail safe.
        let args = MediaArguments.build(
            request: try request(), aria2: aria2
        )
        #expect(args.contains("--concurrent-fragments"))
        #expect(!args.contains("--external-downloader"))
    }

    @Test func speedLimitStillDisablesExternal() throws {
        let args = MediaArguments.build(
            request: try request(speedLimit: 524_288),
            aria2: aria2,
            ytDlpVersion: "2026.12.12"
        )
        #expect(args.contains("--limit-rate"))
        #expect(!args.contains("--external-downloader"))
    }

    @Test func fastOffAddsNeither() throws {
        let args = MediaArguments.build(
            request: try request(fastDownload: false),
            aria2: aria2,
            ytDlpVersion: "2026.12.12"
        )
        #expect(!args.contains("--concurrent-fragments"))
        #expect(!args.contains("--external-downloader"))
        #expect(!args.contains("--downloader"))
    }

    @Test func playlistIsCapped() throws {
        let args = MediaArguments.build(
            request: try request(playlist: true)
        )
        #expect(args.contains("--yes-playlist"))
        let cap = try #require(
            args.firstIndex(of: "--playlist-end")
        )
        #expect(args[cap + 1] == "100")
        #expect(MediaArguments.maxPlaylistItems == 100)
    }

    @Test func singleItemHasNoPlaylistCap() throws {
        let args = MediaArguments.build(
            request: try request()
        )
        #expect(args.contains("--no-playlist"))
        #expect(!args.contains("--playlist-end"))
    }

    @Test func mediaToolsCarryYtDlpVersion() {
        #expect(MediaTools().ytDlpVersion == nil)
        var tools = MediaTools()
        tools.ytDlpVersion = "2026.12.12"
        #expect(tools.ytDlpVersion == "2026.12.12")
    }
}

@Suite("Phase 22 media tool discovery (M11)")
struct Phase22MediaDiscoveryTests {
    private func makeExecutableDirectory() throws -> URL {
        let directory = FileManager.default
            .temporaryDirectory
            .appendingPathComponent(
                "fluxora-phase22-media-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        let tool = directory.appendingPathComponent("yt-dlp")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: tool)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: tool.path
        )
        return directory
    }

    @Test func pathIsNeverSearched() throws {
        let directory = try makeExecutableDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        // Even with the tool on PATH, no search paths means
        // not found: PATH is not a tool source.
        let found = ToolDiscovery.locate(
            .ytDlp,
            searchPaths: [],
            environment: ["PATH": directory.path]
        )
        #expect(found == nil)
        // The same directory as an explicit search path
        // still works (injected paths are the caller's
        // explicit choice, as in existing tests).
        let explicit = ToolDiscovery.locate(
            .ytDlp,
            searchPaths: [directory.path],
            environment: [:]
        )
        #expect(explicit?.lastPathComponent == "yt-dlp")
    }

    @Test func relativeSearchPathsRejected() {
        #expect(!ToolDiscovery.isTrustedSearchDirectory(
            "relative/bin", posixPermissions: 0o755
        ))
        #expect(!ToolDiscovery.isTrustedSearchDirectory(
            "", posixPermissions: 0o755
        ))
        #expect(ToolDiscovery.isTrustedSearchDirectory(
            "/opt/homebrew/bin", posixPermissions: 0o755
        ))
    }

    @Test func worldWritableSearchPathsRejected() {
        #expect(!ToolDiscovery.isTrustedSearchDirectory(
            "/tmp/bin", posixPermissions: 0o777
        ))
        #expect(!ToolDiscovery.isTrustedSearchDirectory(
            "/tmp/bin", posixPermissions: 0o775 | 0o002
        ))
        #expect(ToolDiscovery.isTrustedSearchDirectory(
            "/usr/local/bin", posixPermissions: 0o775
        ))
    }

    @Test func environmentIsAllowlisted() {
        let env = SubprocessEnvironment.sanitized(from: [
            "PATH": "/tmp/evil:/usr/bin",
            "HOME": "/Users/test",
            "TMPDIR": "/tmp/",
            "LANG": "en_US.UTF-8",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
            "SOME_TOKEN": "secret",
            "AWS_SECRET_ACCESS_KEY": "secret",
        ])
        #expect(env["PATH"]
            == "/opt/homebrew/bin:/usr/local/bin"
                + ":/usr/bin:/bin")
        #expect(env["HOME"] == "/Users/test")
        #expect(env["TMPDIR"] == "/tmp/")
        #expect(env["LANG"] == "en_US.UTF-8")
        #expect(env["DYLD_INSERT_LIBRARIES"] == nil)
        #expect(env["SOME_TOKEN"] == nil)
        #expect(env["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(env.count == 4)
    }

    @Test func environmentDefaultsLocale() {
        let env = SubprocessEnvironment.sanitized(from: [:])
        #expect(env["LANG"] == "en_US.UTF-8")
        #expect(env["HOME"] == nil)
    }
}

@Suite("Phase 22 media buffers and runner (M9)")
struct Phase22MediaBufferTests {
    @Test func partialLineCapDropsGarbage() {
        var buffer = CappedLineBuffer()
        let garbage = Data(
            repeating: UInt8(ascii: "x"),
            count: CappedLineBuffer.maxPartialLineBytes + 1
        )
        #expect(buffer.append(garbage).isEmpty)
        // Dropped whole: the next real line parses cleanly,
        // with no spliced prefix.
        #expect(buffer.append(
            Data("[download] Destination: /tmp/a.mp4\n".utf8)
        ) == ["[download] Destination: /tmp/a.mp4"])
        #expect(buffer.flush() == nil)
    }

    @Test func overLongLineSkipped() {
        var buffer = CappedLineBuffer()
        var chunk = Data(
            repeating: UInt8(ascii: "y"),
            count: CappedLineBuffer.maxPartialLineBytes + 10
        )
        chunk.append(Data("\nok\n".utf8))
        #expect(buffer.append(chunk) == ["ok"])
    }

    @Test func flushReturnsFinalLine() {
        var buffer = CappedLineBuffer()
        #expect(buffer.append(Data("partial".utf8)).isEmpty)
        #expect(buffer.flush() == "partial")
        #expect(buffer.flush() == nil)
    }

    @Test func waitStatusDecoding() {
        #expect(ProcessGroupRunner
            .exitStatus(fromWaitStatus: 0) == 0)
        #expect(ProcessGroupRunner
            .exitStatus(fromWaitStatus: 3 << 8) == 3)
        // Killed by SIGTERM / SIGKILL: signal number,
        // matching Process.terminationStatus.
        #expect(ProcessGroupRunner
            .exitStatus(fromWaitStatus: 15) == 15)
        #expect(ProcessGroupRunner
            .exitStatus(fromWaitStatus: 9) == 9)
    }
}
