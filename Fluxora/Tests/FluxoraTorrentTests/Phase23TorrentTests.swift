import Foundation
import Testing

@testable import FluxoraTorrent

// Phase 23 torrent hardening tests: aria2 config
// residue flags, HOME isolation, bounded --version
// capture, local .torrent size cap, --show-files parser
// validation, stdout path spoofing, duplicate-xt magnet
// canonicalization, and the resolved-host (DNS) policy.
// Pure: no network (resolver checks use IP literals
// only), no real tool invocation. Seeding stays off by
// default and is asserted as such.

private let hashA = String(repeating: "a", count: 40)
private let hashB = String(repeating: "b", count: 40)

private func torrentRequest(
    _ source: TorrentSource
) -> TorrentRequest {
    TorrentRequest(
        source: source,
        destinationDirectory: URL(
            fileURLWithPath: "/tmp/fluxora-torrent-test",
            isDirectory: true
        )
    )
}

@Suite("Phase 23 aria2 argument residue")
struct Phase23TorrentArgumentTests {
    @Test func downloadFlagsHardenedSeedingOff() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hashA)"
        )
        let arguments = TorrentArguments.build(
            request: torrentRequest(.magnet(link))
        )
        #expect(arguments.contains("--no-conf=true"))
        #expect(arguments.contains(
            "--follow-metalink=false"
        ))
        #expect(arguments.contains(
            "--bt-save-metadata=false"
        ))
        // Seeding OFF by default, unchanged.
        #expect(arguments.contains("--seed-time=0"))
        #expect(!arguments.contains {
            $0.hasPrefix("--seed-time=")
                && $0 != "--seed-time=0"
        })
    }

    @Test func trackerMagnetAlsoHardened() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hashA)"
                + "&tr=udp://tracker.example.com:1337/announce"
        )
        let arguments = TorrentArguments.build(
            request: torrentRequest(.magnet(link))
        )
        #expect(arguments.contains(
            "--follow-metalink=false"
        ))
        #expect(arguments.contains(
            "--bt-save-metadata=false"
        ))
        #expect(arguments.contains("--seed-time=0"))
    }
}

@Suite("Phase 23 duplicate-xt magnet canonicalization")
struct Phase23DuplicateXtTests {
    @Test func firstBtihWinsInCanonicalForm() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hashA)"
                + "&xt=urn:btih:\(hashB)&dn=Example"
        )
        #expect(link.infoHash == hashA)
        #expect(link.rawValue.contains(hashA))
        #expect(!link.rawValue.contains(hashB))
        #expect(
            link.rawValue.components(
                separatedBy: "xt="
            ).count == 2
        )
    }

    @Test func caseVariantsFirstWins() throws {
        let upperA = hashA.uppercased()
        let link = try MagnetLinkParser.parse(
            "magnet:?XT=urn:BTIH:\(upperA)"
                + "&xt=URN:BTIH:\(hashB.uppercased())"
        )
        #expect(link.infoHash == hashA)
        #expect(link.rawValue.contains(upperA))
        #expect(!link.rawValue.lowercased().contains(hashB))
    }

    @Test func btmhAfterBtihDroppedNotFatal() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hashA)"
                + "&xt=urn:btmh:1220\(hashB)"
        )
        #expect(link.infoHash == hashA)
        #expect(!link.rawValue.contains("btmh"))
    }

    @Test func btihAfterBtmhStillParses() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btmh:1220\(hashB)"
                + "&xt=urn:btih:\(hashA)"
        )
        #expect(link.infoHash == hashA)
        #expect(!link.rawValue.contains("btmh"))
        #expect(link.rawValue.contains(hashA))
    }

    @Test func duplicateSameHashKeptOnce() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hashA)"
                + "&xt=urn:btih:\(hashA)"
        )
        #expect(
            link.rawValue.components(
                separatedBy: "xt="
            ).count == 2
        )
    }

    @Test func displayNameControlCharactersStripped()
        throws
    {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hashA)"
                + "&dn=hello%0Aworld"
        )
        #expect(link.displayName == "helloworld")
        // The control-carrying dn= pair is dropped from
        // the canonical link handed to aria2.
        #expect(!link.rawValue.contains("dn="))
    }

    @Test func displayNameBidiStrippedAndCapped() throws {
        let long = String(repeating: "x", count: 300)
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hashA)"
                + "&dn=%E2%80%AE\(long)"
        )
        #expect(link.displayName?.count
            == MagnetLinkParser.maxDisplayNameCharacters)
        let name = try #require(link.displayName)
        #expect(!name.unicodeScalars.contains {
            $0.value == 0x202E
        })
    }
}

@Suite("Phase 23 local .torrent size cap")
struct Phase23TorrentSizeTests {
    @Test func pureSizePolicy() {
        let max = Int64(TorrentFileSizeValidator.maxBytes)
        #expect(TorrentFileSizeValidator.maxBytes
            == 10 * 1024 * 1024)
        #expect(TorrentFileSizeValidator.isAcceptable(
            byteCount: 0
        ))
        #expect(TorrentFileSizeValidator.isAcceptable(
            byteCount: max
        ))
        #expect(!TorrentFileSizeValidator.isAcceptable(
            byteCount: max + 1
        ))
        #expect(!TorrentFileSizeValidator.isAcceptable(
            byteCount: nil
        ))
        #expect(!TorrentFileSizeValidator.isAcceptable(
            byteCount: -1
        ))
    }

    @Test func validateSmallFilePasses() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-\(UUID().uuidString).torrent"
            )
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("d4:infoe".utf8).write(to: file)
        try TorrentFileSizeValidator.validate(fileAt: file)
    }

    @Test func validateOversizedFileThrows() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-\(UUID().uuidString).torrent"
            )
        defer { try? FileManager.default.removeItem(at: file) }
        try Data().write(to: file)
        // Sparse-extend past the cap without writing 10 MB.
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(
            atOffset: UInt64(
                TorrentFileSizeValidator.maxBytes + 1
            )
        )
        try handle.close()
        do {
            try TorrentFileSizeValidator.validate(
                fileAt: file
            )
            Issue.record("expected validate to throw")
        } catch let error as TorrentFileSizeError {
            #expect(error == .tooLarge(
                bytes: Int64(
                    TorrentFileSizeValidator.maxBytes + 1
                ),
                limit: TorrentFileSizeValidator.maxBytes
            ))
        }
    }

    @Test func validateMissingAndDirectoryThrow() {
        let missing = FileManager.default
            .temporaryDirectory
            .appendingPathComponent(
                "fluxora-missing-\(UUID().uuidString).torrent"
            )
        #expect(throws: TorrentFileSizeError.self) {
            try TorrentFileSizeValidator.validate(
                fileAt: missing
            )
        }
        #expect(throws: TorrentFileSizeError.self) {
            try TorrentFileSizeValidator.validate(
                fileAt: FileManager.default
                    .temporaryDirectory
            )
        }
    }
}

@Suite("Phase 23 show-files parser validation")
struct Phase23ShowFilesTests {
    @Test func contiguousListingParses() {
        let entries = TorrentShowFilesParser.parse("""
            idx|path/length
            ===+===========
              1|./data/video.mkv
               |292KiB (300,000)
              2|./data/readme.txt
               |0.9KiB (1,000)
            """)
        #expect(entries.map(\.index) == [1, 2])
    }

    @Test func gapRejectsWholeListing() {
        #expect(TorrentShowFilesParser.parse("""
            idx|path/length
            ===+===========
              1|data/a.mkv
               |1KiB (1,024)
              3|data/c.mkv
               |1KiB (1,024)
            """).isEmpty)
    }

    @Test func notStartingAtOneRejects() {
        #expect(TorrentShowFilesParser.parse("""
            idx|path/length
            ===+===========
              2|data/b.mkv
               |1KiB (1,024)
            """).isEmpty)
    }

    @Test func duplicateIndexFirstWinsStillValid() {
        let entries = TorrentShowFilesParser.parse("""
            idx|path/length
            ===+===========
              1|data/first.mkv|1KiB
              1|data/second.mkv|2KiB
              2|data/other.mkv|3KiB
            """)
        #expect(entries.map(\.path)
            == ["data/first.mkv", "data/other.mkv"])
    }

    @Test func controlCharacterPathRejectsListing() {
        #expect(TorrentShowFilesParser.parse(
            "idx|path/length\n"
                + "===+===========\n"
                + "  1|data/a\tb.mkv\n"
                + "   |1KiB (1,024)\n"
                + "  2|data/ok.mkv\n"
                + "   |1KiB (1,024)\n"
        ).isEmpty)
        #expect(TorrentShowFilesParser.parse(
            "1|data/\u{202E}gpj.mkv|1KiB\n"
                + "2|data/ok.mkv|1KiB\n"
        ).isEmpty)
    }

    @Test func overLongPathRejectsListing() {
        let long = String(
            repeating: "a",
            count: TorrentShowFilesParser
                .maxPathCharacters + 1
        )
        #expect(TorrentShowFilesParser.parse(
            "1|\(long)|1KiB\n"
        ).isEmpty)
        let exact = String(
            repeating: "a",
            count: TorrentShowFilesParser
                .maxPathCharacters
        )
        #expect(TorrentShowFilesParser.parse(
            "1|\(exact)|1KiB\n"
        ).count == 1)
    }

    @Test func entryCountCap() {
        func listing(_ count: Int) -> String {
            (1...count).map { "\($0)|f\($0).mkv|1KiB" }
                .joined(separator: "\n")
        }
        #expect(TorrentShowFilesParser.parse(
            listing(TorrentShowFilesParser.maxEntries)
        ).count == TorrentShowFilesParser.maxEntries)
        #expect(TorrentShowFilesParser.parse(
            listing(TorrentShowFilesParser.maxEntries + 1)
        ).isEmpty)
    }
}

@Suite("Phase 23 torrent stdout path spoofing")
struct Phase23TorrentPathTests {
    @Test func normalPathsStillParse() {
        #expect(TorrentProgressParser.parse(
            line: "FILE: /Users/x/Downloads/ubuntu.iso"
        ) == .file(path: "/Users/x/Downloads/ubuntu.iso"))
        #expect(TorrentProgressParser.parse(
            line: "[NOTICE] Download complete: "
                + "/Users/x/Downloads/ubuntu.iso"
        ) == .downloadComplete(
            path: "/Users/x/Downloads/ubuntu.iso"
        ))
    }

    @Test func controlCharacterPathsRejected() {
        for line in [
            "FILE: /tmp/a\u{1B}[2Jb.iso",
            "FILE: /tmp/a\tb.iso",
            "[NOTICE] Download complete: "
                + "/tmp/\u{202E}osi.iso",
        ] {
            #expect(
                TorrentProgressParser.parse(line: line)
                    == nil,
                "\(line.debugDescription)"
            )
        }
    }

    @Test func overLongPathAndErrorSanitizing() {
        let path = "/tmp/"
            + String(repeating: "a", count: 5_000)
        #expect(TorrentProgressParser.parse(
            line: "FILE: \(path)"
        ) == nil)
        #expect(TorrentProgressParser.parse(
            line: "[ERROR] bad\u{1B}[31m thing"
        ) == .error(message: "[ERROR] bad[31m thing"))
    }
}

@Suite("Phase 23 torrent tool-home and version capture")
struct Phase23TorrentToolHomeTests {
    @Test func environmentOverridesHomeAndXdgOnly()
        throws
    {
        let toolHome = try #require(
            TorrentToolHomeEnvironment.toolHomeDirectory(
                realHome: "/Users/test"
            )
        )
        #expect(toolHome.path == "/Users/test/Library"
            + "/Application Support/Fluxora/tool-home")
        let env = TorrentToolHomeEnvironment.environment(
            base: [
                "PATH": "/usr/bin",
                "HOME": "/Users/test",
                "TMPDIR": "/tmp/",
            ],
            toolHome: toolHome
        )
        #expect(env["HOME"] == toolHome.path)
        #expect(env["XDG_CONFIG_HOME"]
            == toolHome.path + "/.config")
        #expect(env["PATH"] == "/usr/bin")
        #expect(env["TMPDIR"] == "/tmp/")
        #expect(TorrentToolHomeEnvironment
            .toolHomeDirectory(realHome: "relative") == nil)
    }

    @Test func prepareRefusesSymlink() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-toolhome-\(UUID().uuidString)",
                isDirectory: true
            )
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent(
            "real", isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: target, withIntermediateDirectories: true
        )
        let link = root.appendingPathComponent("tool-home")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: target
        )
        #expect(!TorrentToolHomeEnvironment
            .prepareToolHome(at: link))
    }

    @Test func versionCaptureOverflow() {
        let capture = TorrentVersionCapture()
        capture.append(Data("aria2 version 1.37.0\n".utf8))
        #expect(capture.firstLine == "aria2 version 1.37.0")
        let flooded = TorrentVersionCapture()
        flooded.append(Data(
            repeating: 0x61,
            count: TorrentToolDiscovery
                .maxVersionOutputBytes + 1
        ))
        #expect(flooded.overflowed)
        #expect(flooded.firstLine == nil)
    }
}

@Suite("Phase 23 resolved-host policy")
struct Phase23ResolvedHostTests {
    @Test func publicInitialBlocksNonPublicAnswers() {
        #expect(TorrentResolvedHostPolicy.allows(
            resolvedClasses: [.publicHost],
            initialClass: .publicHost
        ))
        #expect(!TorrentResolvedHostPolicy.allows(
            resolvedClasses: [.publicHost, .privateNetwork],
            initialClass: .publicHost
        ))
        #expect(!TorrentResolvedHostPolicy.allows(
            resolvedClasses: [.loopback],
            initialClass: .publicHost
        ))
        #expect(!TorrentResolvedHostPolicy.allows(
            resolvedClasses: [],
            initialClass: .publicHost
        ))
    }

    @Test func privateInitialKeepsSameClass() {
        #expect(TorrentResolvedHostPolicy.allows(
            resolvedClasses: [.privateNetwork],
            initialClass: .privateNetwork
        ))
        #expect(TorrentResolvedHostPolicy.allows(
            resolvedClasses: [.publicHost, .privateNetwork],
            initialClass: .privateNetwork
        ))
        #expect(!TorrentResolvedHostPolicy.allows(
            resolvedClasses: [.loopback],
            initialClass: .privateNetwork
        ))
        #expect(TorrentResolvedHostPolicy.allows(
            resolvedClasses: [.loopback],
            initialClass: .loopback
        ))
    }

    @Test func ipLiteralDetection() {
        #expect(TorrentHostSafety.isIPLiteral("127.0.0.1"))
        #expect(TorrentHostSafety.isIPLiteral("192.168.1.5"))
        #expect(TorrentHostSafety.isIPLiteral("::1"))
        #expect(TorrentHostSafety.isIPLiteral(
            "2001:db8::1"
        ))
        #expect(!TorrentHostSafety.isIPLiteral(
            "example.com"
        ))
        #expect(!TorrentHostSafety.isIPLiteral("localhost"))
    }

    @Test func resolverClassifiesLiterals() {
        // IP literals: getaddrinfo answers locally, no
        // network traffic.
        let loopback = TorrentHostResolver
            .resolvedClasses(forHost: "127.0.0.1")
        #expect(!loopback.isEmpty)
        #expect(loopback.allSatisfy { $0 == .loopback })
        let lan = TorrentHostResolver
            .resolvedClasses(forHost: "192.168.1.5")
        #expect(!lan.isEmpty)
        #expect(lan.allSatisfy { $0 == .privateNetwork })
        let v6 = TorrentHostResolver
            .resolvedClasses(forHost: "::1")
        #expect(!v6.isEmpty)
        #expect(v6.allSatisfy { $0 == .loopback })
    }

    @Test func resolvedRedirectLiteralHops() throws {
        let publicInitial = try #require(
            URL(string: "https://example.com/a.torrent")
        )
        let loopback = try #require(
            URL(string: "https://127.0.0.1/a.torrent")
        )
        #expect(!TorrentRedirectPolicy
            .allowsResolvedRedirect(
                from: publicInitial,
                to: loopback,
                initial: publicInitial
            ))
        let lanInitial = try #require(
            URL(string: "http://192.168.1.5/a.torrent")
        )
        let lanHop = try #require(
            URL(string: "http://192.168.1.6/a.torrent")
        )
        #expect(TorrentRedirectPolicy
            .allowsResolvedRedirect(
                from: lanInitial,
                to: lanHop,
                initial: lanInitial
            ))
    }
}
