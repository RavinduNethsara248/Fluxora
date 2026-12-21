import Foundation
import Testing

@testable import FluxoraTorrent

// Phase 34 (specialist E): explicit never-overwrite
// aria2 flags and the friendly exit-13 message.
// Seeding stays OFF by default and is asserted here
// too, since this suite touches the exact argv.

@Suite("Phase 34 torrent never-overwrite")
struct Phase34TorrentOverwriteTests {
    private func arguments() throws -> [String] {
        let hash = String(repeating: "a", count: 40)
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hash)"
        )
        return TorrentArguments.build(
            request: TorrentRequest(
                source: .magnet(link),
                destinationDirectory: URL(
                    fileURLWithPath: "/tmp/fluxora-p34",
                    isDirectory: true
                )
            )
        )
    }

    @Test func overwriteAndRenamingExplicitlyOff()
        throws
    {
        let arguments = try arguments()
        #expect(arguments.contains(
            "--allow-overwrite=false"
        ))
        // Renaming would silently duplicate to
        // "name.1.ext" and break control-file resume
        // naming; refusal is the designed outcome.
        #expect(arguments.contains(
            "--auto-file-renaming=false"
        ))
        #expect(!arguments.contains(
            "--allow-overwrite=true"
        ))
        #expect(!arguments.contains(
            "--auto-file-renaming=true"
        ))
    }

    @Test func seedingStillOffByDefault() throws {
        let arguments = try arguments()
        #expect(arguments.contains("--seed-time=0"))
        #expect(!arguments.contains {
            $0.hasPrefix("--seed-time=")
                && $0 != "--seed-time=0"
        })
    }
}

@Suite("Phase 34 torrent failure message")
struct Phase34TorrentFailureTests {
    @Test func exit13IsFriendlyRefusal() {
        let message = TorrentFailureMessage.message(
            exitCode: 13,
            lastError: "ERROR: File already exists",
            stderrTail: "some tail"
        )
        #expect(message.contains("already exists"))
        #expect(message.contains("left unchanged"))
        #expect(message.contains("different folder"))
        // The raw aria2 line must not win over the
        // mapped message.
        #expect(!message.hasPrefix("ERROR:"))
    }

    @Test func otherExitsKeepExistingBehaviour() {
        #expect(TorrentFailureMessage.message(
            exitCode: 1,
            lastError: "tracker unreachable",
            stderrTail: "tail"
        ) == "tracker unreachable")
        #expect(TorrentFailureMessage.message(
            exitCode: 1,
            lastError: nil,
            stderrTail: "line one\nline two\n"
        ) == "line one\nline two")
        let fallback = TorrentFailureMessage.message(
            exitCode: 7, lastError: nil, stderrTail: ""
        )
        #expect(fallback.contains("code 7"))
        #expect(fallback.contains("no reachable peers"))
    }
}
