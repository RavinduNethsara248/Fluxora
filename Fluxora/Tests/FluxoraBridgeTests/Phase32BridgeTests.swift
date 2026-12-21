import FluxoraBridge
import Foundation
import Testing

// Phase 32 — audit Low (bridge duplicate xt / IDN) plus
// Tests-section gaps: bridge property round-trip and
// oversize bounds. The fluxora:// scheme can be triggered
// by any website/app, so rejection cases matter most.
//
// Base API verified by grep (phase24 snapshot):
//   FluxoraURLRequest      FluxoraURL.swift:49
//   FluxoraURL.maxLength   FluxoraURL.swift:70
//   FluxoraURL.parse(_:)   FluxoraURL.swift:72,76
// Expected RED until fixes land:
//   duplicateXtDifferentHashRejected,
//   duplicateXtSameHashRejected,
//   rawUnicodeIDNHostRejected.
// Assumed fix direction: exactly one xt topic (mirroring
// MagnetLinkParser first-wins by rejecting ambiguity at
// the consent boundary instead), and inner hosts must be
// ASCII/punycode as written — a raw Unicode host is not
// the host the sheet can truthfully display.

private let phase32BridgeHash =
    "0123456789abcdef0123456789abcdef01234567"

private func phase32Scheme(
    _ inner: String, media: Bool = false
) -> String {
    let encoded = inner.addingPercentEncoding(
        withAllowedCharacters: .alphanumerics
    ) ?? ""
    return "fluxora://add?url=\(encoded)"
        + (media ? "&media=1" : "")
}

@Suite("Phase 32 bridge duplicate xt")
struct Phase32BridgeDuplicateXtTests {
    @Test func duplicateXtDifferentHashRejected() {
        let other =
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        let inner = "magnet:?xt=urn:btih:\(phase32BridgeHash)"
            + "&xt=urn:btih:\(other)"
        let request = FluxoraURL.parse(phase32Scheme(inner))
        #expect(request == nil, "\(inner)")
    }

    @Test func duplicateXtSameHashRejected() {
        // Even an identical repeat is ambiguity the
        // consent sheet should not have to reason about.
        let inner = "magnet:?xt=urn:btih:\(phase32BridgeHash)"
            + "&xt=urn:btih:\(phase32BridgeHash)"
        let request = FluxoraURL.parse(phase32Scheme(inner))
        #expect(request == nil, "\(inner)")
    }

    @Test func singleXtStillAccepted() {
        let inner = "magnet:?xt=urn:btih:\(phase32BridgeHash)"
            + "&dn=Example"
        let request = FluxoraURL.parse(phase32Scheme(inner))
        let urlString: String? = request?.urlString
        #expect(urlString == inner)
        let isMagnet: Bool? = request?.isMagnet
        #expect(isMagnet == true)
    }
}

@Suite("Phase 32 bridge IDN hosts")
struct Phase32BridgeIDNTests {
    @Test func rawUnicodeIDNHostRejected() {
        // "münchen" with a raw ü: display/fetch parser
        // disagreement (IDNA mapping) is exactly what the
        // confirm sheet must not paper over.
        let inner = "https://m\u{00FC}nchen.example/file.zip"
        let request = FluxoraURL.parse(phase32Scheme(inner))
        #expect(request == nil, "\(inner)")
    }

    @Test func punycodeHostAccepted() {
        let inner =
            "https://xn--mnchen-3ya.example/file.zip"
        let request = FluxoraURL.parse(phase32Scheme(inner))
        let urlString: String? = request?.urlString
        #expect(urlString == inner)
    }

    @Test func percentEncodedHostRejected() {
        let inner = "https://%65xample.com/file.zip"
        let request = FluxoraURL.parse(phase32Scheme(inner))
        #expect(request == nil, "\(inner)")
    }
}

@Suite("Phase 32 bridge oversize bounds")
struct Phase32BridgeOversizeTests {
    @Test func exactlyMaxLengthAcceptedOneMoreRejected() {
        // Pad the inner path with 'a' (never percent-
        // encoded) so the outer URL lands exactly on the
        // cap, then one byte past it.
        let baseInner = "https://example.com/"
        let baseOuter = phase32Scheme(baseInner)
        let room = FluxoraURL.maxLength - baseOuter.count
        #expect(room > 0)
        let exactInner = baseInner
            + String(repeating: "a", count: room)
        let exactOuter = phase32Scheme(exactInner)
        #expect(exactOuter.utf8.count == FluxoraURL.maxLength)
        let exactRequest = FluxoraURL.parse(exactOuter)
        let exactURL: String? = exactRequest?.urlString
        #expect(exactURL == exactInner)

        let overInner = exactInner + "a"
        let overOuter = phase32Scheme(overInner)
        #expect(
            overOuter.utf8.count == FluxoraURL.maxLength + 1
        )
        let overRequest = FluxoraURL.parse(overOuter)
        #expect(overRequest == nil)
    }

    @Test func capCountsUTF8BytesNotCharacters() {
        // 4,100 raw "é" in the outer value: character
        // count stays far under the cap, UTF-8 bytes pass
        // it. The cap is bytes (FluxoraURL.swift:70).
        let base = "fluxora://add?url="
            + "https%3A%2F%2Fexample.com%2F"
        let padded = base
            + String(repeating: "\u{00E9}", count: 4_100)
        #expect(padded.count < FluxoraURL.maxLength)
        #expect(padded.utf8.count > FluxoraURL.maxLength)
        let request = FluxoraURL.parse(padded)
        #expect(request == nil)
    }
}

@Suite("Phase 32 bridge property round-trip")
struct Phase32BridgeRoundTripTests {
    /// Deterministic LCG so the property run is identical
    /// on every machine (no SystemRandom flakiness).
    private func phase32NextRandom(
        _ state: inout UInt64
    ) -> UInt64 {
        state = state &* 6_364_136_223_846_793_005
            &+ 1_442_695_040_888_963_407
        return state >> 33
    }

    @Test func generatedInnerURLsRoundTripExactly() {
        let pathAlphabet: [Character] = Array(
            "abcdefghijklmnopqrstuvwxyz0123456789-._~"
        )
        // No "%" in the alphabet: a bare percent would
        // generate malformed escapes (e.g. "%=x", "%&a"),
        // which the parser rightly rejects, so the
        // round-trip property could never hold. Valid
        // escapes are covered deterministically in
        // validPercentEscapesRoundTripExactly and
        // malformed ones in
        // malformedPercentEscapesRejected below.
        let queryAlphabet: [Character] = Array(
            "abcdefghijklmnopqrstuvwxyz0123456789=+&"
        )
        var state: UInt64 = 0x243F_6A88_85A3_08D3
        for iteration in 0..<200 {
            let pathLength = Int(
                phase32NextRandom(&state) % 40
            ) + 1
            var path = ""
            for _ in 0..<pathLength {
                let pick = Int(
                    phase32NextRandom(&state)
                        % UInt64(pathAlphabet.count)
                )
                path.append(pathAlphabet[pick])
            }
            let queryLength = Int(
                phase32NextRandom(&state) % 20
            )
            var query = ""
            for _ in 0..<queryLength {
                let pick = Int(
                    phase32NextRandom(&state)
                        % UInt64(queryAlphabet.count)
                )
                query.append(queryAlphabet[pick])
            }
            var inner = "https://example.com/\(path).zip"
            if !query.isEmpty {
                inner += "?\(query)"
            }
            let media = iteration % 2 == 0
            let request = FluxoraURL.parse(
                phase32Scheme(inner, media: media)
            )
            let urlString: String? = request?.urlString
            #expect(urlString == inner, "\(inner)")
            let mediaHint: Bool? = request?.mediaHint
            #expect(mediaHint == media, "\(inner)")
        }
    }

    @Test func validPercentEscapesRoundTripExactly() {
        // Well-formed %XX escapes in path and query are
        // part of the inner URL and round-trip verbatim.
        let inners = [
            "https://example.com/a%20b.zip?x=1%262",
            "https://example.com/%41%42.zip?token=a%2Fb",
            "https://example.com/file.zip?q=%7Euser%3D1",
        ]
        for inner in inners {
            let request = FluxoraURL.parse(
                phase32Scheme(inner)
            )
            let urlString: String? = request?.urlString
            #expect(urlString == inner, "\(inner)")
        }
    }

    @Test func malformedPercentEscapesRejected() {
        // A "%" not followed by two hex digits is a
        // malformed escape: reject, never guess.
        let inners = [
            "https://example.com/a%zzb.zip",
            "https://example.com/a%2.zip",
            "https://example.com/file.zip?x=%",
            "https://example.com/file.zip?x=%g1",
            "https://example.com/file.zip?x=100%&y=1",
        ]
        for inner in inners {
            let request = FluxoraURL.parse(
                phase32Scheme(inner)
            )
            #expect(request == nil, "\(inner)")
        }
    }

    @Test func forbiddenScalarsAlwaysRejected() {
        // Raw and percent-encoded bidi/control characters
        // in the inner URL must never reach the sheet.
        let scalars: [String] = [
            "\u{202E}", "\u{2066}", "\u{200B}",
            "\u{0007}", "\u{007F}", "\u{FEFF}",
        ]
        for scalar in scalars {
            let inner = "https://example.com/a\(scalar)b.zip"
            let request = FluxoraURL.parse(
                phase32Scheme(inner)
            )
            #expect(request == nil, "\(inner.debugDescription)")
        }
    }

    @Test func parseIsDeterministic() {
        // Consent precondition: the same link always
        // yields the identical request value, so what the
        // sheet shows cannot drift between parse calls.
        let outer = phase32Scheme(
            "https://example.com/file.zip", media: true
        )
        let first = FluxoraURL.parse(outer)
        let second = FluxoraURL.parse(outer)
        #expect(first != nil)
        #expect(first == second)
    }
}
