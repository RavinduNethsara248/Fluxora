import Foundation
import Testing

@testable import FluxoraMedia

// Phase 23 media hardening tests: tool config residue
// (--no-netrc, aria2 external-downloader flags), HOME
// isolation (tool-home), bounded --version capture,
// request-layer URL validation, and stdout path
// spoofing. Pure: no network, no real tool invocation
// (temp directories only for tool-home preparation).

private func mediaRequest(
    _ url: String,
    playlist: Bool = false
) throws -> MediaRequest {
    MediaRequest(
        url: try #require(URL(string: url)),
        format: .bestVideo,
        destinationDirectory: URL(
            fileURLWithPath: "/tmp/fluxora-media-test",
            isDirectory: true
        ),
        playlist: playlist
    )
}

@Suite("Phase 23 yt-dlp argument residue")
struct Phase23MediaArgumentTests {
    @Test func noNetrcAndNoPluginDirsFlag() throws {
        let arguments = MediaArguments.build(
            request: try mediaRequest(
                "https://example.com/watch?v=1"
            )
        )
        #expect(arguments.contains("--ignore-config"))
        #expect(arguments.contains("--no-netrc"))
        // Plugins are excluded by HOME/XDG isolation, not
        // by --plugin-dirs (which only adds directories).
        #expect(!arguments.contains("--plugin-dirs"))
    }

    @Test func aria2ExternalDownloaderIsHardened() throws {
        let arguments = MediaArguments.build(
            request: try mediaRequest(
                "https://example.com/watch?v=1"
            ),
            aria2: URL(
                fileURLWithPath: "/opt/homebrew/bin/aria2c"
            ),
            ytDlpVersion: "2026.06.09"
        )
        let index = try #require(
            arguments.firstIndex(
                of: "--external-downloader-args"
            )
        )
        let value = arguments[index + 1]
        #expect(value.contains("--no-conf=true"))
        #expect(value.contains("--follow-metalink=false"))
        #expect(value.contains("--bt-save-metadata=false"))
    }
}

@Suite("Phase 23 media URL validation")
struct Phase23MediaURLValidationTests {
    @Test func acceptsHttpAndHttps() throws {
        for text in [
            "https://example.com/watch?v=1",
            "http://192.168.1.5:8080/video",
            "https://sub.example.co.uk/a/b?x=1#t=3",
        ] {
            let url = try #require(URL(string: text))
            #expect(MediaURLValidator.isValid(url), "\(text)")
            try MediaURLValidator.validate(url)
        }
    }

    @Test func rejectsNonHttpSchemes() throws {
        for (text, scheme) in [
            ("file:///etc/passwd", "file"),
            ("ftp://example.com/video.mp4", "ftp"),
            ("magnet:?xt=urn:btih:abc", "magnet"),
        ] {
            let url = try #require(URL(string: text))
            #expect(
                MediaURLValidator.validationError(for: url)
                    == .unsupportedScheme(scheme),
                "\(text)"
            )
        }
    }

    @Test func rejectsEmbeddedCredentials() throws {
        for text in [
            "https://user:pass@example.com/watch",
            "https://user@example.com/watch",
        ] {
            let url = try #require(URL(string: text))
            #expect(
                MediaURLValidator.validationError(for: url)
                    == .embeddedCredentials,
                "\(text)"
            )
        }
    }

    @Test func rejectsMissingHost() throws {
        let url = try #require(
            URL(string: "https:example.com/watch")
        )
        #expect(
            MediaURLValidator.validationError(for: url)
                == .missingHost
        )
    }

    @Test func requestValidateThrowsClearError() throws {
        let request = try mediaRequest("file:///tmp/x.mp4")
        do {
            try request.validate()
            Issue.record("expected validate() to throw")
        } catch let error as MediaURLValidationError {
            #expect(error == .unsupportedScheme("file"))
            #expect(
                error.description.contains("http(s)")
            )
        }
    }
}

@Suite("Phase 23 tool-home HOME isolation")
struct Phase23ToolHomeTests {
    @Test func toolHomePath() {
        let home = ToolHomeEnvironment.toolHomeDirectory(
            realHome: "/Users/test"
        )
        #expect(home?.path == "/Users/test/Library"
            + "/Application Support/Fluxora/tool-home")
        #expect(ToolHomeEnvironment.toolHomeDirectory(
            realHome: nil
        ) == nil)
        #expect(ToolHomeEnvironment.toolHomeDirectory(
            realHome: ""
        ) == nil)
        #expect(ToolHomeEnvironment.toolHomeDirectory(
            realHome: "relative/home"
        ) == nil)
    }

    @Test func environmentOverridesHomeAndXdgOnly() throws {
        let toolHome = try #require(
            ToolHomeEnvironment.toolHomeDirectory(
                realHome: "/Users/test"
            )
        )
        let base = [
            "PATH": "/opt/homebrew/bin:/usr/bin",
            "HOME": "/Users/test",
            "TMPDIR": "/var/folders/xx/T/",
            "LANG": "en_US.UTF-8",
        ]
        let env = ToolHomeEnvironment.environment(
            base: base, toolHome: toolHome
        )
        #expect(env["HOME"] == toolHome.path)
        #expect(env["XDG_CACHE_HOME"]
            == toolHome.path + "/.cache")
        #expect(env["XDG_CONFIG_HOME"]
            == toolHome.path + "/.config")
        #expect(env["XDG_DATA_HOME"]
            == toolHome.path + "/.local/share")
        // Allowlist entries survive untouched.
        #expect(env["PATH"] == base["PATH"])
        #expect(env["TMPDIR"] == base["TMPDIR"])
        #expect(env["LANG"] == base["LANG"])
    }

    @Test func prepareCreates0700Directories() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-toolhome-\(UUID().uuidString)",
                isDirectory: true
            )
        defer { try? FileManager.default.removeItem(at: root) }
        let toolHome = root.appendingPathComponent(
            "tool-home", isDirectory: true
        )
        #expect(ToolHomeEnvironment.prepareToolHome(
            at: toolHome
        ))
        for suffix in ["", "/.cache", "/.config", "/.local/share"] {
            let attributes = try FileManager.default
                .attributesOfItem(
                    atPath: toolHome.path + suffix
                )
            let permissions = try #require(
                attributes[.posixPermissions] as? Int
            )
            #expect(permissions & 0o777 == 0o700, "\(suffix)")
        }
        // Idempotent, and tightens loosened permissions.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: toolHome.path
        )
        #expect(ToolHomeEnvironment.prepareToolHome(
            at: toolHome
        ))
        let attributes = try FileManager.default
            .attributesOfItem(atPath: toolHome.path)
        let permissions = try #require(
            attributes[.posixPermissions] as? Int
        )
        #expect(permissions & 0o777 == 0o700)
    }

    @Test func prepareRefusesSymlinkedToolHome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-toolhome-\(UUID().uuidString)",
                isDirectory: true
            )
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent(
            "real-home", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: target, withIntermediateDirectories: true
        )
        let link = root.appendingPathComponent("tool-home")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: target
        )
        #expect(!ToolHomeEnvironment.prepareToolHome(
            at: link
        ))
    }

    @Test func prepareRefusesSymlinkedSubdirectory()
        throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-toolhome-\(UUID().uuidString)",
                isDirectory: true
            )
        defer { try? FileManager.default.removeItem(at: root) }
        let toolHome = root.appendingPathComponent(
            "tool-home", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: toolHome, withIntermediateDirectories: true
        )
        let target = root.appendingPathComponent(
            "real-config", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: target, withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: toolHome.appendingPathComponent(".config"),
            withDestinationURL: target
        )
        #expect(!ToolHomeEnvironment.prepareToolHome(
            at: toolHome
        ))
    }
}

private final class OverflowFlag: @unchecked Sendable {
    var fired = false
}

@Suite("Phase 23 bounded version capture")
struct Phase23VersionCaptureTests {
    @Test func normalBannerFirstLine() {
        let capture = VersionCapture()
        capture.append(Data("2026.06.09\n".utf8))
        capture.append(Data("extra lines\n".utf8))
        #expect(!capture.overflowed)
        #expect(capture.firstLine == "2026.06.09")
    }

    @Test func overflowFlagsKillsAndYieldsNil() {
        let capture = VersionCapture()
        let flag = OverflowFlag()
        capture.setOnOverflow { flag.fired = true }
        capture.append(Data(
            repeating: 0x61,
            count: ToolDiscovery.maxVersionOutputBytes + 1
        ))
        #expect(capture.overflowed)
        #expect(flag.fired)
        #expect(capture.firstLine == nil)
    }

    @Test func exactlyAtCapIsNotOverflow() {
        let capture = VersionCapture()
        capture.append(Data(
            repeating: 0x61,
            count: ToolDiscovery.maxVersionOutputBytes
        ))
        #expect(!capture.overflowed)
        // First line is length-bounded for display.
        #expect(capture.firstLine?.count == 512)
    }

    @Test func controlCharactersStrippedFromBanner() {
        let capture = VersionCapture()
        capture.append(Data("2026.06.09\u{1B}[31m\n".utf8))
        #expect(capture.firstLine == "2026.06.09[31m")
    }
}

@Suite("Phase 23 stdout path spoofing")
struct Phase23MediaPathTests {
    @Test func normalPathsStillParse() {
        #expect(MediaProgressParser.parse(
            line: "[download] Destination: "
                + "/Users/x/Downloads/My Video.mp4"
        ) == .destination(
            path: "/Users/x/Downloads/My Video.mp4"
        ))
        #expect(MediaProgressParser.parse(
            line: "FILE: /Users/x/Downloads/a.mp4.part"
        ) == .destination(path: "/Users/x/Downloads/a.mp4"))
        #expect(MediaProgressParser.parse(
            line: "[Merger] Merging formats into "
                + "\"/Users/x/Downloads/a.mp4\""
        ) == .merging(path: "/Users/x/Downloads/a.mp4"))
    }

    @Test func controlCharacterPathsRejected() {
        for line in [
            "[download] Destination: /tmp/a\u{1B}[2Jb.mp4",
            "[download] Destination: /tmp/a\tb.mp4",
            "[ExtractAudio] Destination: /tmp/a\u{07}b.mp3",
            "FILE: /tmp/a\u{1B}b.mp4",
            "[Merger] Merging formats into "
                + "\"/tmp/a\u{202E}gpj.mp4\"",
            "[download] /tmp/a\u{2066}b.mp4 "
                + "has already been downloaded",
        ] {
            #expect(
                MediaProgressParser.parse(line: line) == nil,
                "\(line.debugDescription)"
            )
        }
    }

    @Test func overLongPathRejected() {
        let path = "/tmp/"
            + String(repeating: "a", count: 5_000)
        #expect(MediaProgressParser.parse(
            line: "[download] Destination: \(path)"
        ) == nil)
        #expect(!MediaProgressParser
            .isAcceptableReportedPath(""))
        #expect(MediaProgressParser
            .isAcceptableReportedPath("/tmp/ok.mp4"))
    }

    @Test func errorMessageSanitizedNotDropped() {
        #expect(MediaProgressParser.parse(
            line: "ERROR: bad\u{1B}[31m thing\u{202E}"
        ) == .error(message: "bad[31m thing"))
    }
}
