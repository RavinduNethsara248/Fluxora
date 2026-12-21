import Foundation
import Testing

@testable import FluxoraTorrent

// Phase 32 — audit Medium (media/torrent/bridge):
// magnet unknown parameters preserved into the canonical
// link handed to aria2; tracker filter literal-only
// (hex-IP / 6to4-embedded private hosts slip through).
//
// Base API verified by grep (phase23 snapshot):
//   MagnetLink             MagnetLink.swift:12
//   MagnetLinkParser.parse MagnetLink.swift:110
//   TorrentHostSafety.isPublicHost
//                          TorrentSecurity.swift:40
// Expected RED until fixes land:
//   unknownParametersDroppedFromCanonicalLink,
//   bareUnknownParameterDropped,
//   sixToFourEmbeddedPrivateHostNotPublic,
//   trackerWithSixToFourPrivateHostDropped.
// Fix as landed: canonical link is an allowlist
// (xt/dn/tr/ws/x.pe only — xl included in the drop,
// see unmodeledStandardParameterAlsoDropped), unknown
// pairs are dropped, not preserved.

private let phase32Hash =
    "0123456789abcdef0123456789abcdef01234567"

@Suite("Phase 32 magnet unknown parameters")
struct Phase32MagnetUnknownParamTests {
    @Test func unknownParametersDroppedFromCanonicalLink()
        throws
    {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(phase32Hash)"
                + "&dn=Example"
                + "&foo=bar"
                + "&seed-time=999"
                + "&dir=%2Ftmp%2Fevil"
                + "&out=evil.bin"
                + "&x.custom=1"
        )
        let raw = link.rawValue
        for smuggled in [
            "foo=bar", "seed-time", "dir=", "out=",
            "x.custom",
        ] {
            let present = raw.contains(smuggled)
            #expect(!present, "\(smuggled) in \(raw)")
        }
        // Modeled/standard parameters survive.
        let hasHash = raw.contains("xt=urn:btih:")
        #expect(hasHash, "\(raw)")
        let hasName = raw.contains("dn=Example")
        #expect(hasName, "\(raw)")
        #expect(link.infoHash == phase32Hash)
    }

    @Test func bareUnknownParameterDropped() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(phase32Hash)&evil"
        )
        let present = link.rawValue.contains("evil")
        #expect(!present, "\(link.rawValue)")
    }

    @Test func unmodeledStandardParameterAlsoDropped()
        throws
    {
        // xl (exact length) is standard BEP 9, but the
        // canonical link is modeled-parameters-only:
        // anything Fluxora does not model is dropped,
        // standard or not, so the allowlist has no
        // exceptions to audit.
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(phase32Hash)&xl=12345"
        )
        let present = link.rawValue.contains("xl=12345")
        #expect(!present, "\(link.rawValue)")
    }

    @Test func duplicateXtFirstStillWins() throws {
        // Regression guard for the Phase 23 behaviour the
        // bridge duplicate-xt test mirrors: canonical link
        // carries exactly one xt, the first btih.
        let other =
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(phase32Hash)"
                + "&xt=urn:btih:\(other)"
        )
        #expect(link.infoHash == phase32Hash)
        let otherPresent = link.rawValue.contains(other)
        #expect(!otherPresent, "\(link.rawValue)")
    }
}

@Suite("Phase 32 tracker host filter")
struct Phase32TrackerFilterTests {
    @Test func nonCanonicalPrivateHostsNotPublic() {
        // inet_aton / integer spellings of 127.0.0.1 and
        // friends must never classify as public.
        for host in [
            "127.0.0.1", "0x7f000001", "2130706433",
            "0177.0.0.1", "127.1", "10.0.0.5",
            "192.168.1.1", "169.254.1.1", "localhost",
            "foo.local", "[::1]", "::ffff:127.0.0.1",
            "64:ff9b::127.0.0.1",
        ] {
            let isPublic = TorrentHostSafety.isPublicHost(host)
            #expect(!isPublic, "\(host)")
        }
    }

    @Test func sixToFourEmbeddedPrivateHostNotPublic() {
        // 2002:7f00:0001:: is 6to4 embedding 127.0.0.1;
        // 2002:0a00:0005:: embeds 10.0.0.5. A literal-only
        // IPv6 classifier calls both public.
        for host in ["2002:7f00:1::", "2002:a00:5::"] {
            let isPublic = TorrentHostSafety.isPublicHost(host)
            #expect(!isPublic, "\(host)")
        }
    }

    @Test func plainPublicHostsStayPublic() {
        for host in [
            "tracker.example.com", "8.8.8.8",
            "2001:4860:4860::8888",
        ] {
            let isPublic = TorrentHostSafety.isPublicHost(host)
            #expect(isPublic, "\(host)")
        }
    }

    @Test func privateTrackersDroppedAndCounted() throws {
        // Declared-but-dropped trackers must keep the
        // magnet non-hash-only, so it cannot gain public
        // trackers/DHT by having its own filtered out.
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(phase32Hash)"
                + "&tr=udp%3A%2F%2F127.0.0.1%3A1337"
                + "&tr=udp%3A%2F%2F192.168.1.1%3A1337"
        )
        #expect(link.trackers.isEmpty)
        #expect(link.declaredTrackerCount == 2)
        #expect(!link.isHashOnly)
        let rawHasPrivate = link.rawValue.contains("127.0.0.1")
        #expect(!rawHasPrivate, "\(link.rawValue)")
    }

    @Test func trackerWithSixToFourPrivateHostDropped()
        throws
    {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(phase32Hash)"
                + "&tr=udp%3A%2F%2F%5B2002%3A7f00%3A1%3A%3A"
                + "%5D%3A1337"
        )
        #expect(link.trackers.isEmpty, "\(link.trackers)")
        #expect(link.declaredTrackerCount == 1)
        #expect(!link.isHashOnly)
    }

    @Test func trackerWithCredentialsDropped() throws {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(phase32Hash)"
                + "&tr=https%3A%2F%2Fuser%3Apass"
                + "%40tracker.example.com%2Fannounce"
        )
        #expect(link.trackers.isEmpty, "\(link.trackers)")
    }

    @Test func publicTrackerKeptPrivateWebSeedDropped()
        throws
    {
        let link = try MagnetLinkParser.parse(
            "magnet:?xt=urn:btih:\(phase32Hash)"
                + "&tr=udp%3A%2F%2Ftracker.example.com%3A1337"
                + "&ws=http%3A%2F%2F10.0.0.5%2Ffile.bin"
                + "&x.pe=192.168.1.9%3A6881"
        )
        #expect(link.trackers.count == 1)
        let raw = link.rawValue
        let hasWebSeed = raw.contains("10.0.0.5")
        #expect(!hasWebSeed, "\(raw)")
        let hasPeerHint = raw.contains("192.168.1.9")
        #expect(!hasPeerHint, "\(raw)")
    }

    @Test func trackerCapHolds() throws {
        var text = "magnet:?xt=urn:btih:\(phase32Hash)"
        for index in 0..<30 {
            text += "&tr=udp%3A%2F%2Ft\(index)"
                + ".example.com%3A1337"
        }
        let link = try MagnetLinkParser.parse(text)
        #expect(
            link.trackers.count
                == MagnetLinkParser.maxTrackers
        )
        #expect(link.declaredTrackerCount == 30)
    }
}
