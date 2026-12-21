import Foundation
import Testing

@testable import FluxoraTorrent

// Phase 32 (specialist A): embedded .torrent tracker
// inspection, hash-only warning, extra host spellings.
// Magnet allowlist/6to4 basics live in
// Phase32TorrentTests.

private let phase32SecurityHash =
    "0123456789abcdef0123456789abcdef01234567"

@Suite("Phase 32 torrent metadata inspection")
struct Phase32TorrentMetadataTests {
    @Test func publicTrackerAndPrivateFlag() {
        let announce = "udp://tracker.example.com:6969/announce"
        let text = "d8:announce\(announce.count):\(announce)"
            + "4:infod6:lengthi100e4:name4:test"
            + "12:piece lengthi16384e6:pieces20:"
            + String(repeating: "a", count: 20)
            + "7:privatei1eee"
        let metadata = TorrentMetadataInspector.inspect(
            Data(text.utf8)
        )
        #expect(metadata?.trackers == [announce])
        #expect(metadata?.isPrivate == true)
        #expect(metadata?.endpointWarning == nil)
    }

    @Test func privateEmbeddedTrackerRefused() {
        let announce = "http://192.168.1.1:6969/announce"
        let text = "d8:announce\(announce.count):\(announce)"
            + "4:infod4:name4:testee"
        let metadata = TorrentMetadataInspector.inspect(
            Data(text.utf8)
        )
        #expect(metadata?.nonPublicEndpoints == [announce])
        #expect(metadata?.endpointWarning != nil)
        #expect(!TorrentDownloader.isValidTorrentData(
            Data(text.utf8)
        ))
    }

    @Test func announceListAndWebSeedChecked() {
        let tier = "udp://tracker.example.com:6969/announce"
        let seed = "http://127.0.0.1/files/"
        // One `e` closes `info`; the final `e` (after
        // url-list) closes the outer dict. A second `e`
        // after `test` would close the outer dict early
        // and leave url-list as trailing garbage.
        let text = "d13:announce-listll\(tier.count):\(tier)ee"
            + "4:infod4:name4:teste"
            + "8:url-list\(seed.count):\(seed)e"
        let metadata = TorrentMetadataInspector.inspect(
            Data(text.utf8)
        )
        #expect(metadata?.trackers == [tier])
        #expect(metadata?.webSeeds == [seed])
        #expect(metadata?.endpointWarning != nil)
    }

    @Test func malformedAndDuplicateKeysRefused() {
        #expect(TorrentMetadataInspector.inspect(
            Data("d4:infoe".utf8)
        ) == nil)
        #expect(TorrentMetadataInspector.inspect(
            Data("not bencode".utf8)
        ) == nil)
        let dup = "d8:announce3:foo8:announce3:bar"
            + "4:infodee"
        #expect(TorrentMetadataInspector.inspect(
            Data(dup.utf8)
        ) == nil)
        let trailing = "d4:infodeeXYZ"
        #expect(TorrentMetadataInspector.inspect(
            Data(trailing.utf8)
        ) == nil)
    }
}

@Suite("Phase 32 hash-only warning")
struct Phase32HashOnlyWarningTests {
    @Test func hashOnlyWarnsTrackedDoesNot() throws {
        let hashOnly = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(phase32SecurityHash)"
        )
        #expect(hashOnly.peerDiscoveryWarning != nil)
        let tracked = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(phase32SecurityHash)"
                + "&tr=udp%3A%2F%2Ftracker.example.com"
                + "%3A6969%2Fannounce"
        )
        #expect(tracked.peerDiscoveryWarning == nil)
    }
}

@Suite("Phase 32 extra host spellings")
struct Phase32ExtraHostTests {
    @Test func embeddedAndNonASCIIHostsNotPublic() {
        let hosts = [
            "0x7f.0.0.1",
            "2001:0:4136:e378:8000:63bf:3fff:fdd2",
            "64:ff9b:1::127.0.0.1",
            "::7f00:1",
            "tracker.example.com..",
        ]
        for host in hosts.dropLast() {
            #expect(
                !TorrentHostSafety.isPublicHost(host)
            )
        }
        // Trailing dots are stripped, name stays public.
        #expect(TorrentHostSafety.isPublicHost(
            "tracker.example.com.."
        ))
        #expect(!TorrentHostSafety.isPublicHost(
            "tr\u{00E4}cker.example.com"
        ))
    }
}
