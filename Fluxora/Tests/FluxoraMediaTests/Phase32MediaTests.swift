import Foundation
import Testing

@testable import FluxoraMedia

// Phase 32 — audit H1: media fast-path aria2 (yt-dlp
// external downloader) must never follow a .torrent /
// metalink into BitTorrent mode and must never seed
// (seeding OFF is a hard rule; aria2 defaults are
// follow-torrent=true, seed-ratio=1.0).
//
// Base API verified by grep (phase23 snapshot):
//   MediaRequest          MediaFormat.swift:101
//   MediaArguments        MediaFormat.swift:236
//   MediaArguments.build  MediaFormat.swift:256
//   YtDlpVersionPolicy    ToolDiscovery.swift:538
// The args builder IS public, so H1 is tested exactly,
// not via a proxy surface. Expected RED until the H1
// flags land: exactAria2ArgumentSet,
// aria2NeverSeedsOrFollowsTorrent (all formats).
// If the fixer adds further hardening flags, update the
// exact token set below in the same commit — that is
// the point of an exact-argv snapshot.

private func phase32MediaRequest(
    format: MediaFormat = .bestVideo,
    fastDownload: Bool = true,
    speedLimit: Int? = nil
) throws -> MediaRequest {
    let url = try #require(
        URL(string: "https://example.com/watch?v=1")
    )
    return MediaRequest(
        url: url,
        format: format,
        destinationDirectory: URL(
            fileURLWithPath: "/tmp/fluxora-phase32-media",
            isDirectory: true
        ),
        speedLimitBytesPerSecond: speedLimit,
        fastDownload: fastDownload
    )
}

private func phase32Aria2ArgsValue(
    _ arguments: [String]
) throws -> String {
    let index = try #require(
        arguments.firstIndex(of: "--external-downloader-args")
    )
    let valueIndex = index + 1
    #expect(valueIndex < arguments.count)
    return arguments[valueIndex]
}

@Suite("Phase 32 H1 media aria2 hardening")
struct Phase32MediaAria2Tests {
    @Test func exactAria2ArgumentSet() throws {
        let request = try phase32MediaRequest()
        let arguments = MediaArguments.build(
            request: request,
            aria2: URL(
                fileURLWithPath: "/opt/homebrew/bin/aria2c"
            ),
            ytDlpVersion: "2026.06.09"
        )
        let value = try phase32Aria2ArgsValue(arguments)
        let tokens: Set<String> = Set(
            value.split(separator: " ").map(String.init)
        )
        let expected: Set<String> = [
            "aria2c:-x", "8", "-s", "-k", "1M",
            "--summary-interval=1",
            "--console-log-level=notice",
            "--no-conf=true",
            "--follow-metalink=false",
            "--bt-save-metadata=false",
            // H1: never enter BT mode, never seed, no
            // peer discovery of any kind.
            "--follow-torrent=false",
            "--seed-time=0",
            "--enable-dht=false",
            "--enable-peer-exchange=false",
            "--bt-enable-lpd=false",
        ]
        #expect(tokens == expected, "\(value)")
    }

    @Test func aria2NeverSeedsOrFollowsTorrent() throws {
        // Every format takes the same external-downloader
        // path; none may omit the H1 flags.
        for format in MediaFormat.allCases {
            let request = try phase32MediaRequest(
                format: format
            )
            let arguments = MediaArguments.build(
                request: request,
                aria2: URL(
                    fileURLWithPath: "/opt/homebrew/bin/aria2c"
                ),
                ytDlpVersion: "2026.06.09"
            )
            let value = try phase32Aria2ArgsValue(arguments)
            let required: [String] = [
                "--follow-torrent=false",
                "--seed-time=0",
                "--enable-dht=false",
                "--enable-peer-exchange=false",
                "--bt-enable-lpd=false",
            ]
            for flag in required {
                let present = value.contains(flag)
                #expect(
                    present,
                    "\(format.rawValue) missing \(flag)"
                )
            }
            // No seed-enabling spelling may appear.
            let forbidden: [String] = [
                "--seed-ratio", "--seed-time=1",
                "--follow-torrent=true",
                "--enable-dht=true",
                "--enable-peer-exchange=true",
                "--bt-enable-lpd=true",
            ]
            for flag in forbidden {
                let present = value.contains(flag)
                #expect(
                    !present,
                    "\(format.rawValue) has \(flag)"
                )
            }
        }
    }

    @Test func noExternalDownloaderWhenFastOff() throws {
        let request = try phase32MediaRequest(
            fastDownload: false
        )
        let arguments = MediaArguments.build(
            request: request,
            aria2: URL(
                fileURLWithPath: "/opt/homebrew/bin/aria2c"
            ),
            ytDlpVersion: "2026.06.09"
        )
        let hasExternal = arguments.contains(
            "--external-downloader"
        )
        #expect(!hasExternal)
        let hasArgs = arguments.contains(
            "--external-downloader-args"
        )
        #expect(!hasArgs)
    }

    @Test func noExternalDownloaderWithSpeedLimit() throws {
        let request = try phase32MediaRequest(
            speedLimit: 1_000_000
        )
        let arguments = MediaArguments.build(
            request: request,
            aria2: URL(
                fileURLWithPath: "/opt/homebrew/bin/aria2c"
            ),
            ytDlpVersion: "2026.06.09"
        )
        let hasExternal = arguments.contains(
            "--external-downloader"
        )
        #expect(!hasExternal)
    }

    @Test func noExternalDownloaderBelowVersionFloor() throws {
        let request = try phase32MediaRequest()
        for version in ["2026.06.08", "2025.01.01", "junk"] {
            let arguments = MediaArguments.build(
                request: request,
                aria2: URL(
                    fileURLWithPath:
                        "/opt/homebrew/bin/aria2c"
                ),
                ytDlpVersion: version
            )
            let hasExternal = arguments.contains(
                "--external-downloader"
            )
            #expect(!hasExternal, "\(version)")
        }
        let unknown = MediaArguments.build(
            request: request,
            aria2: URL(
                fileURLWithPath: "/opt/homebrew/bin/aria2c"
            ),
            ytDlpVersion: nil
        )
        let unknownHasExternal = unknown.contains(
            "--external-downloader"
        )
        #expect(!unknownHasExternal)
    }

    @Test func urlIsLastAfterDoubleDash() throws {
        let request = try phase32MediaRequest()
        let arguments = MediaArguments.build(
            request: request,
            aria2: URL(
                fileURLWithPath: "/opt/homebrew/bin/aria2c"
            ),
            ytDlpVersion: "2026.06.09"
        )
        let count = arguments.count
        #expect(count >= 2)
        let last: String = arguments[count - 1]
        let secondLast: String = arguments[count - 2]
        #expect(last == "https://example.com/watch?v=1")
        #expect(secondLast == "--")
        // Fragmented protocols stay on yt-dlp native.
        let downloaderIndex = try #require(
            arguments.firstIndex(of: "--downloader")
        )
        let downloaderValue: String =
            arguments[downloaderIndex + 1]
        #expect(downloaderValue == "dash,m3u8:native")
    }
}
