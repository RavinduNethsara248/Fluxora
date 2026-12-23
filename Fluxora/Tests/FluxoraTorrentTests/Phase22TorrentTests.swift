import Foundation
import Testing

@testable import FluxoraTorrent

// Phase 22 torrent security tests: tracker/discovery gate
// (M1), magnet canonical cap + private-host filtering,
// redirect policy (M3), absolute-path discovery and
// allowlisted environment (M11), capped buffer and runner
// status decoding (M9). Seeding stays off by default in
// every matrix row. Pure: no network, no peers.

@Suite("Phase 22 tracker gate (M1)")
struct Phase22TrackerGateTests {
    private let hash =
        "0123456789abcdef0123456789abcdef01234567"
    private let destination = URL(
        fileURLWithPath: "/tmp/downloads", isDirectory: true
    )

    private func arguments(
        for source: TorrentSource,
        seedMinutes: Int = 0
    ) -> [String] {
        TorrentArguments.build(request: TorrentRequest(
            source: source,
            destinationDirectory: destination,
            seedMinutes: seedMinutes
        ))
    }

    private func expectDiscoveryOff(
        _ args: [String],
        seedMinutes: Int = 0
    ) {
        #expect(!args.contains {
            $0.hasPrefix("--bt-tracker=")
        })
        #expect(!args.contains("--enable-dht=true"))
        #expect(!args.contains(
            "--enable-peer-exchange=true"
        ))
        #expect(!args.contains("--bt-enable-lpd=true"))
        // Explicitly off: aria2 defaults DHT/PEX to on.
        #expect(args.contains("--enable-dht=false"))
        #expect(args.contains(
            "--enable-peer-exchange=false"
        ))
        #expect(args.contains("--bt-enable-lpd=false"))
        if seedMinutes == 0 {
            #expect(args.contains("--seed-time=0"))
        }
    }

    @Test func hashOnlyMagnetGetsPublicDiscovery() throws {
        let source = try TorrentSource.parse(
            "magnet:?xt=urn:btih:\(hash)"
        )
        let args = arguments(for: source)
        #expect(args.contains("--enable-dht=true"))
        #expect(args.contains(
            "--enable-peer-exchange=true"
        ))
        #expect(args.contains("--bt-enable-lpd=true"))
        let tracker = try #require(args.first {
            $0.hasPrefix("--bt-tracker=")
        })
        #expect(tracker.contains("opentrackr"))
        #expect(args.contains("--seed-time=0"))
    }

    @Test func cachePageMagnetIsHashOnly() throws {
        // torrent.php?h=<hash> becomes a hash-only magnet.
        let source = try TorrentSource.parse(
            "https://torrage.info/torrent.php?h="
                + hash.uppercased()
        )
        let args = arguments(for: source)
        #expect(args.contains("--enable-dht=true"))
        #expect(args.contains {
            $0.hasPrefix("--bt-tracker=")
        })
        #expect(args.contains("--seed-time=0"))
    }

    @Test func magnetWithTrackersGetsNoAddedDiscovery()
        throws
    {
        let source = try TorrentSource.parse(
            "magnet:?xt=urn:btih:\(hash)"
                + "&tr=udp%3A%2F%2Ftracker.example.com"
                + "%3A6969%2Fannounce"
        )
        let args = arguments(for: source)
        expectDiscoveryOff(args)
        // Its own tracker rides in the magnet itself.
        #expect(args.last?.removingPercentEncoding?
            .contains("tracker.example.com") == true)
    }

    @Test func torrentFileGetsNoAddedDiscovery() {
        let args = arguments(for: .torrentFile(URL(
            fileURLWithPath: "/tmp/ubuntu.torrent"
        )))
        expectDiscoveryOff(args)
        #expect(args.last == "/tmp/ubuntu.torrent")
    }

    @Test func remoteTorrentGetsNoAddedDiscovery() throws {
        let url = try #require(URL(
            string: "https://example.com/ubuntu.torrent"
        ))
        let args = arguments(for: .remoteTorrentFile(url))
        expectDiscoveryOff(args)
        #expect(args.contains("--follow-torrent=true"))
    }

    @Test func privateOnlyMagnetDoesNotGainPublic() throws {
        // Declared a tracker, but it is private and gets
        // dropped: that must not turn the magnet hash-only
        // for discovery purposes.
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hash)"
                + "&tr=udp%3A%2F%2F192.168.1.10%3A6969"
                + "%2Fannounce"
        )
        #expect(link.trackers.isEmpty)
        #expect(link.declaredTrackerCount == 1)
        #expect(!link.isHashOnly)
        #expect(!link.rawValue.contains("192.168"))
        expectDiscoveryOff(arguments(for: .magnet(link)))
    }

    @Test func seedingOptInUnchanged() throws {
        let source = try TorrentSource.parse(
            "magnet:?xt=urn:btih:\(hash)"
                + "&tr=udp%3A%2F%2Ftracker.example.com"
                + "%3A6969%2Fannounce"
        )
        let args = arguments(for: source, seedMinutes: 30)
        #expect(args.contains("--seed-time=30"))
        #expect(args.contains("--seed-ratio=0.0"))
        #expect(!args.contains("--seed-time=0"))
        expectDiscoveryOff(args, seedMinutes: 30)
    }
}

@Suite("Phase 22 magnet canonicalization")
struct Phase22MagnetTests {
    private let hash =
        "0123456789abcdef0123456789abcdef01234567"

    private func encoded(_ value: String) -> String {
        value.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics
        ) ?? value
    }

    @Test func trackerCapKeepsFirstTwenty() throws {
        var magnet = "magnet:?xt=urn:btih:\(hash)"
        for index in 0..<25 {
            magnet += "&tr=" + encoded(
                "udp://tracker\(index).example.com:6969"
                    + "/announce"
            )
        }
        let link = try MagnetLinkParser.parse(magnet)
        #expect(link.declaredTrackerCount == 25)
        #expect(link.trackers.count
            == MagnetLinkParser.maxTrackers)
        #expect(link.trackers.first?.contains("tracker0")
            == true)
        #expect(link.trackers.last?.contains("tracker19")
            == true)
        #expect(link.rawValue.components(
            separatedBy: "tr="
        ).count - 1 == 20)
    }

    @Test func privateTrackersDropped() throws {
        let privateTrackers = [
            "udp://127.0.0.1:6969/announce",
            "udp://10.0.0.5:6969/announce",
            "udp://172.16.0.5:6969/announce",
            "udp://192.168.0.5:6969/announce",
            "udp://169.254.1.1:6969/announce",
            "udp://[::1]:6969/announce",
            "udp://[fe80::1]:6969/announce",
            "udp://[fd00::1]:6969/announce",
            "udp://localhost:6969/announce",
            "udp://nas.local:6969/announce",
        ]
        var magnet = "magnet:?xt=urn:btih:\(hash)"
        for tracker in privateTrackers {
            magnet += "&tr=" + encoded(tracker)
        }
        magnet += "&tr=" + encoded(
            "udp://tracker.example.com:6969/announce"
        )
        let link = try MagnetLinkParser.parse(magnet)
        #expect(link.declaredTrackerCount
            == privateTrackers.count + 1)
        #expect(link.trackers == [
            "udp://tracker.example.com:6969/announce"
        ])
        #expect(!link.rawValue.contains("127.0.0.1"))
        #expect(!link.rawValue.contains("localhost"))
    }

    @Test func badTrackerSchemesAndCredentialsDropped()
        throws
    {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hash)"
                + "&tr=" + encoded("ftp://tracker.example.com/x")
                + "&tr=" + encoded(
                    "https://user:pass@tracker.example.com/a"
                )
                + "&tr=" + encoded(
                    "https://tracker.example.com/announce"
                )
        )
        #expect(link.trackers == [
            "https://tracker.example.com/announce"
        ])
    }

    @Test func webSeedsFiltered() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hash)"
                + "&ws=" + encoded("http://192.168.1.2/file")
                + "&ws=" + encoded(
                    "https://cdn.example.com/file"
                )
        )
        let decoded = link.rawValue.removingPercentEncoding
            ?? link.rawValue
        #expect(!decoded.contains("192.168"))
        #expect(decoded.contains("cdn.example.com"))
    }

    @Test func peerHintsFilteredUnknownDropped() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(hash)&xl=12345"
                + "&x.pe=192.168.1.9:6881"
                + "&x.pe=203.0.114.9:6881"
        )
        // Phase 32: unknown params dropped, not kept.
        #expect(!link.rawValue.contains("xl=12345"))
        #expect(!link.rawValue.contains("192.168"))
        #expect(link.rawValue.contains("203.0.114.9"))
    }

    @Test func hostSafetyTable() {
        for host in [
            "example.com", "tracker.opentrackr.org",
            "8.8.8.8", "203.0.114.9",
            "[2606:4700:4700::1111]",
        ] {
            #expect(TorrentHostSafety.isPublicHost(host),
                    "\(host) should be public")
        }
        for host in [
            "localhost", "x.localhost", "nas.local",
            "127.0.0.1", "10.1.2.3", "172.31.0.1",
            "192.168.1.1", "169.254.0.1", "100.64.0.1",
            "0.0.0.0", "224.0.0.1", "::1", "::",
            "fe80::1", "fd12::1", "ff02::1",
            "::ffff:127.0.0.1", "2130706433",
            "0x7f000001", "0177.0.0.1", "127.1",
        ] {
            #expect(
                TorrentHostSafety
                    .isPrivateOrLoopbackHost(host),
                "\(host) should be non-public"
            )
        }
    }
}

@Suite("Phase 22 torrent redirects (M3)")
struct Phase22TorrentRedirectTests {
    private func url(_ text: String) throws -> URL {
        try #require(URL(string: text))
    }

    @Test func publicHttpsHopAllowed() throws {
        let initial = try url("https://example.com/a.torrent")
        #expect(TorrentRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("https://cdn.example.com/a.torrent"),
            initial: initial
        ))
    }

    @Test func downgradeBlocked() throws {
        let initial = try url("https://example.com/a.torrent")
        #expect(!TorrentRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("http://example.com/a.torrent"),
            initial: initial
        ))
    }

    @Test func publicToPrivateBlocked() throws {
        let initial = try url("https://example.com/a.torrent")
        for target in [
            "https://127.0.0.1/admin",
            "https://192.168.1.1/admin",
            "https://[::1]/admin",
            "https://localhost/admin",
        ] {
            #expect(!TorrentRedirectPolicy.allowsRedirect(
                from: initial,
                to: try url(target),
                initial: initial
            ), "\(target) should be blocked")
        }
    }

    @Test func sameClassPrivateAllowed() throws {
        // User typed a LAN URL: LAN hops stay allowed, but
        // a hop to a different non-public class does not.
        let initial = try url("http://192.168.1.5/a.torrent")
        #expect(TorrentRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("http://192.168.1.6/a.torrent"),
            initial: initial
        ))
        #expect(!TorrentRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("http://127.0.0.1/a.torrent"),
            initial: initial
        ))
    }

    @Test func userinfoAndSchemeBlocked() throws {
        let initial = try url("https://example.com/a.torrent")
        #expect(!TorrentRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("https://user:pass@example.com/a"),
            initial: initial
        ))
        #expect(!TorrentRedirectPolicy.allowsRedirect(
            from: initial,
            to: try url("file:///etc/passwd"),
            initial: initial
        ))
    }

    @Test func initialValidation() throws {
        #expect(TorrentRedirectPolicy.isAcceptableInitial(
            try url("https://example.com/a.torrent")
        ))
        #expect(TorrentRedirectPolicy.isAcceptableInitial(
            try url("http://192.168.1.5/a.torrent")
        ))
        #expect(!TorrentRedirectPolicy.isAcceptableInitial(
            try url("https://user@example.com/a.torrent")
        ))
        #expect(!TorrentRedirectPolicy.isAcceptableInitial(
            try url("ftp://example.com/a.torrent")
        ))
    }
}

@Suite("Phase 22 torrent tools and buffers (M9/M11)")
struct Phase22TorrentToolTests {
    @Test func pathIsNeverSearched() throws {
        let directory = FileManager.default
            .temporaryDirectory
            .appendingPathComponent(
                "fluxora-phase22-torrent-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let tool = directory.appendingPathComponent("aria2c")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: tool)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: tool.path
        )
        #expect(TorrentToolDiscovery.locate(
            searchPaths: [],
            environment: ["PATH": directory.path]
        ) == nil)
        #expect(TorrentToolDiscovery.locate(
            searchPaths: [directory.path],
            environment: [:]
        )?.lastPathComponent == "aria2c")
        #expect(!TorrentToolDiscovery
            .isTrustedSearchDirectory(
                "/tmp/bin", posixPermissions: 0o777
            ))
        #expect(!TorrentToolDiscovery
            .isTrustedSearchDirectory(
                "bin", posixPermissions: 0o755
            ))
    }

    @Test func environmentIsAllowlisted() {
        let env = SubprocessEnvironment.sanitized(from: [
            "PATH": "/tmp/evil",
            "HOME": "/Users/test",
            "LC_ALL": "en_US.UTF-8",
            "DYLD_LIBRARY_PATH": "/tmp/evil",
            "TOKEN": "secret",
        ])
        #expect(env["PATH"]
            == "/opt/homebrew/bin:/usr/local/bin"
                + ":/usr/bin:/bin")
        #expect(env["HOME"] == "/Users/test")
        #expect(env["LC_ALL"] == "en_US.UTF-8")
        #expect(env["DYLD_LIBRARY_PATH"] == nil)
        #expect(env["TOKEN"] == nil)
    }

    @Test func aria2VersionAndStaleness() {
        #expect(TorrentToolVersion.parse(
            "aria2 version 1.37.0"
        ) == TorrentToolVersion(components: [1, 37, 0]))
        let floor = TorrentToolVersion(
            components: [1, 37, 0]
        )
        #expect(TorrentToolVersion.isOlder(
            "aria2 version 1.35.0", than: floor
        ))
        #expect(!TorrentToolVersion.isOlder(
            "aria2 version 1.37.0", than: floor
        ))
        #expect(TorrentToolVersion.isOlder(nil, than: floor))
    }

    @Test func partialLineCapDropsGarbage() {
        var buffer = CappedLineBuffer(
            separators: [0x0A, 0x0D]
        )
        let garbage = Data(
            repeating: UInt8(ascii: "x"),
            count: CappedLineBuffer.maxPartialLineBytes + 1
        )
        #expect(buffer.append(garbage).isEmpty)
        #expect(buffer.append(Data("FILE: /tmp/a\r".utf8))
            == ["FILE: /tmp/a"])
    }

    @Test func waitStatusDecoding() {
        #expect(ProcessGroupRunner
            .exitStatus(fromWaitStatus: 0) == 0)
        #expect(ProcessGroupRunner
            .exitStatus(fromWaitStatus: 1 << 8) == 1)
        #expect(ProcessGroupRunner
            .exitStatus(fromWaitStatus: 15) == 15)
    }

    @Test func torrentFetchCapConstant() {
        #expect(TorrentDownloader.maxTorrentFileBytes
            == 10 * 1024 * 1024)
    }
}

// RISK-03: torrent stderr twin — split chunks must
// reassemble into complete lines before parsing.
@Suite("RISK-03 torrent stderr buffering")
struct Risk03TorrentStderrTests {
    @Test func errorAndUtf8SplitAcrossChunks() {
        var buffer = CappedLineBuffer(
            separators: [0x0A, 0x0D]
        )
        #expect(buffer.append(Data("ERR".utf8)).isEmpty)
        #expect(buffer.append(
            Data("OR: café fermé\n".utf8)
        ) == ["ERROR: café fermé"])
        let full = Data("ERROR: résumé\n".utf8)
        // Split inside the final é sequence.
        let split = full.count - 2
        #expect(buffer.append(full[..<split]).isEmpty)
        #expect(buffer.append(full[split...])
            == ["ERROR: résumé"])
        #expect(buffer.flush() == nil)
    }
}
