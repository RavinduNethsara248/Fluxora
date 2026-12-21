import FluxoraBridge
import Foundation
import Testing

/// Phase 24 hardened fluxora:// parser tests. The scheme
/// can be triggered by any website/app, so rejection cases
/// matter as much as acceptance cases.
@Suite("fluxora:// URL parser (Phase 24 hardened)")
struct FluxoraURLTests {
    /// Builds a scheme URL the way the extension does.
    private func scheme(
        _ inner: String, media: Bool = false
    ) -> String {
        let encoded = inner.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics
        )!
        return "fluxora://add?url=\(encoded)"
            + (media ? "&media=1" : "")
    }

    private let hexHash =
        "0123456789abcdef0123456789abcdef01234567"
    private let base32Hash =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"

    // MARK: Acceptance

    @Test func parsesPlainAdd() {
        let request = FluxoraURL.parse(
            "fluxora://add?url="
                + "https%3A%2F%2Fexample.com%2Ffile.zip"
        )
        #expect(request == FluxoraURLRequest(
            urlString: "https://example.com/file.zip",
            mediaHint: false
        ))
    }

    @Test func parsesViaURLOverload() {
        let request = FluxoraURL.parse(URL(
            string: scheme("https://example.com/a.zip")
        )!)
        #expect(request?.urlString == "https://example.com/a.zip")
    }

    @Test func parsesMediaHintBothOrders() {
        #expect(FluxoraURL.parse(
            scheme("https://youtu.be/abc", media: true)
        )?.mediaHint == true)
        let inner = "https%3A%2F%2Fyoutu.be%2Fabc"
        #expect(FluxoraURL.parse(
            "fluxora://add?media=true&url=\(inner)"
        )?.mediaHint == true)
        #expect(FluxoraURL.parse(
            "fluxora://add?media=0&url=\(inner)"
        )?.mediaHint == false)
        #expect(FluxoraURL.parse(
            "fluxora://add?media=false&url=\(inner)"
        )?.mediaHint == false)
    }

    @Test func innerQueryAndFragmentSurviveEncoding() {
        let inner =
            "https://www.youtube.com/watch?v=abc&t=42#t=1m"
        #expect(FluxoraURL.parse(scheme(inner))?.urlString
            == inner)
    }

    @Test func plusStaysLiteral() {
        let inner = "https://example.com/a+b.zip"
        #expect(FluxoraURL.parse(scheme(inner))?.urlString
            == inner)
        // Unencoded + in the value is also a literal plus.
        #expect(FluxoraURL.parse(
            "fluxora://add?url=https%3A%2F%2Fexample.com%2Fa+b.zip"
        )?.urlString == inner)
    }

    @Test func percentEncodedSpaceInFilenameAccepted() {
        let inner = "https://example.com/my%20file.zip"
        #expect(FluxoraURL.parse(scheme(inner))?.urlString
            == inner)
    }

    @Test func httpAndPortsAndIPv6Accepted() {
        for inner in [
            "http://example.com/file.zip",
            "https://example.com:8443/file.zip",
            "https://127.0.0.1:8080/file.zip",
            "https://[::1]/file.zip",
            "https://[2001:db8::1]:443/file.zip",
            "HTTPS://EXAMPLE.COM/File.ZIP",
        ] {
            #expect(
                FluxoraURL.parse(scheme(inner))?.urlString
                    == inner,
                "should accept \(inner)"
            )
        }
    }

    @Test func magnetHexAndBase32Accepted() {
        for hash in [hexHash, hexHash.uppercased(), base32Hash,
                     base32Hash.lowercased()] {
            let inner = "magnet:?xt=urn:btih:\(hash)"
                + "&dn=Example&tr=udp%3A%2F%2Ftracker.example%3A1337"
            let request = FluxoraURL.parse(scheme(inner))
            #expect(request?.urlString == inner)
            #expect(request?.isMagnet == true)
        }
    }

    @Test func magnetEncodedTopicAccepted() {
        let inner = "magnet:?xt=urn%3Abtih%3A\(hexHash)"
        #expect(FluxoraURL.parse(scheme(inner))?.urlString
            == inner)
    }

    @Test func schemeAndHostCaseInsensitive() {
        #expect(FluxoraURL.parse(
            "FLUXORA://ADD?url=https%3A%2F%2Fexample.com%2Fa.zip"
        )?.urlString == "https://example.com/a.zip")
    }

    // MARK: Outer shape

    @Test func wrongSchemeHostOrPathRejected() {
        let inner = "url=https%3A%2F%2Fexample.com%2Fa.zip"
        for bad in [
            "https://add?\(inner)",
            "fluxora://download?\(inner)",
            "fluxora://add/?\(inner)",
            "fluxora://add/extra?\(inner)",
            "fluxora://add:8080?\(inner)",
            "fluxora://user@add?\(inner)",
            "fluxora:add?\(inner)",
            "fluxora://add?\(inner)#fragment",
            "fluxora://add",
            "fluxora://add?",
            "fluxora://add?media=1",
            "fluxora://add?url=",
            "fluxora://add?url=%20%20",
            "fluxora://add?URL=https%3A%2F%2Fexample.com",
        ] {
            #expect(FluxoraURL.parse(bad) == nil,
                    "should reject \(bad)")
        }
    }

    @Test func unknownParamsRejectedNotIgnored() {
        // Phase 10 ignored these; Phase 24 rejects the
        // whole request so smuggled intent is visible.
        let base = scheme("https://example.com/a.zip")
        for extra in ["&dest=/tmp", "&autostart=1",
                      "&segments=16", "&priority=high",
                      "&seed=1", "&x=1", "&mediaa=1"] {
            #expect(FluxoraURL.parse(base + extra) == nil,
                    "should reject \(extra)")
        }
    }

    @Test func duplicateParamsRejected() {
        let inner = "https%3A%2F%2Fexample.com%2Fa.zip"
        let other = "https%3A%2F%2Fevil.example%2Fb.zip"
        #expect(FluxoraURL.parse(
            "fluxora://add?url=\(inner)&url=\(other)"
        ) == nil)
        #expect(FluxoraURL.parse(
            "fluxora://add?url=\(inner)&url=\(inner)"
        ) == nil)
        #expect(FluxoraURL.parse(
            "fluxora://add?media=1&media=0&url=\(inner)"
        ) == nil)
    }

    @Test func malformedQueryRejected() {
        let inner = "https%3A%2F%2Fexample.com%2Fa.zip"
        for bad in [
            "fluxora://add?url",
            "fluxora://add?&url=\(inner)",
            "fluxora://add?url=\(inner)&",
            "fluxora://add?url=\(inner)&&media=1",
            "fluxora://add?media=yes&url=\(inner)",
            "fluxora://add?media=&url=\(inner)",
            "fluxora://add?media=2&url=\(inner)",
        ] {
            #expect(FluxoraURL.parse(bad) == nil,
                    "should reject \(bad)")
        }
    }

    @Test func malformedPercentEncodingRejected() {
        for bad in [
            "fluxora://add?url=https%3A%2F%2Fexample.com%2",
            "fluxora://add?url=https%3A%2F%2Fexample.com%zz",
            "fluxora://add?url=%FF%FE",
            // Malformed escape inside the inner URL itself.
            scheme("https://example.com/%zz"),
            scheme("https://example.com/%2"),
        ] {
            #expect(FluxoraURL.parse(bad) == nil,
                    "should reject \(bad)")
        }
    }

    @Test func lengthCapEnforced() {
        // Exactly at the cap: accepted.
        let overhead = "fluxora://add?url=".count
            + "https%3A%2F%2Fexample.com%2F".count
        let filler = String(
            repeating: "a",
            count: FluxoraURL.maxLength - overhead
        )
        let atCap = "fluxora://add?url="
            + "https%3A%2F%2Fexample.com%2F" + filler
        #expect(atCap.utf8.count == FluxoraURL.maxLength)
        #expect(FluxoraURL.parse(atCap) != nil)
        #expect(FluxoraURL.parse(atCap + "a") == nil)
        #expect(FluxoraURL.parse(
            scheme("https://example.com/"
                + String(repeating: "a", count: 9000))
        ) == nil)
    }

    // MARK: Inner URL policy

    @Test func nonWebSchemesRejected() {
        for inner in [
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html;base64,PHNjcmlwdD4=",
            "ftp://example.com/file.zip",
            "ssh://example.com/",
            "fluxora://add?url=https://example.com",
            "//example.com/file.zip",
            "example.com/file.zip",
            "not a url",
            "https:example.com/file.zip",
            "https:///file.zip",
            "https://",
        ] {
            #expect(FluxoraURL.parse(scheme(inner)) == nil,
                    "should reject \(inner)")
        }
    }

    @Test func credentialsInURLRejected() {
        for inner in [
            "https://user:pass@example.com/file.zip",
            "https://user@example.com/file.zip",
            "https://@example.com/file.zip",
            "https://:pass@example.com/file.zip",
            // @ later in the path is fine; in the
            // authority it is not, even percent-encoded
            // userinfo separators stay encoded and inert.
            "https://example.com@evil.example/file.zip",
        ] {
            #expect(FluxoraURL.parse(scheme(inner)) == nil,
                    "should reject \(inner)")
        }
        #expect(FluxoraURL.parse(
            scheme("https://example.com/path@file.zip")
        ) != nil)
    }

    @Test func badPortsAndHostsRejected() {
        for inner in [
            "https://example.com:0/file.zip",
            "https://example.com:65536/file.zip",
            "https://example.com:99999/file.zip",
            "https://example.com:abc/file.zip",
            "https://example.com:/file.zip",
            "https://exa%6dple.com/file.zip",
            "https://::1/file.zip",
            "https://[::1/file.zip",
            "https://[]/file.zip",
        ] {
            #expect(FluxoraURL.parse(scheme(inner)) == nil,
                    "should reject \(inner)")
        }
    }

    @Test func controlAndBidiRejectedRawAndEncoded() {
        // Raw in the outer URL.
        #expect(FluxoraURL.parse(
            "fluxora://add?url=https%3A%2F%2Fexample.com%2Fa.zip\u{202E}"
        ) == nil)
        #expect(FluxoraURL.parse(
            "fluxora://add?url=https%3A%2F%2Fexample.com%2Fa.zip\n"
        ) == nil)
        // Inside the inner URL, raw and percent-encoded.
        for inner in [
            "https://example.com/a\u{202E}gpj.zip",
            "https://example.com/%E2%80%AEgpj.zip",
            "https://example.com/a%00.zip",
            "https://example.com/a%0A.zip",
            "https://exam\u{200B}ple.com/a.zip",
            "https://example.com/a\u{2066}b.zip",
            "https://example.com/\u{FEFF}a.zip",
            "magnet:?xt=urn:btih:\(hexHash)&dn=a%E2%80%AEb",
        ] {
            #expect(FluxoraURL.parse(scheme(inner)) == nil,
                    "should reject \(inner)")
        }
    }

    @Test func whitespaceAndBackslashRejected() {
        for inner in [
            " https://example.com/a.zip",
            "https://example.com/a.zip ",
            "https://example.com/a b.zip",
            "https:\\\\example.com\\a.zip",
            "https://example.com\\@evil.example/a.zip",
        ] {
            #expect(FluxoraURL.parse(scheme(inner)) == nil,
                    "should reject \(inner)")
        }
    }

    // MARK: Magnet shape

    @Test func invalidMagnetsRejected() {
        for inner in [
            "magnet:?",
            "magnet:?dn=Example",
            "magnet:?xt=urn:btih:xyz",
            "magnet:?xt=urn:btih:\(String(hexHash.dropLast()))",
            "magnet:?xt=urn:btih:\(hexHash)0",
            "magnet:?xt=urn:btih:\(String(repeating: "g", count: 40))",
            // 32 chars but outside base32 (0, 1, 8, 9).
            "magnet:?xt=urn:btih:\(String(repeating: "1", count: 32))",
            "magnet:?xt=urn:btmh:1220\(hexHash)",
            "magnet:?xt=urn:sha1:\(hexHash)",
            // One good topic does not excuse a bad one.
            "magnet:?xt=urn:btih:\(hexHash)&xt=urn:btmh:1220aa",
            "magnet:?xt=urn:btih:\(hexHash)&xt=urn:btih:bad",
            "magnet:xt=urn:btih:\(hexHash)",
        ] {
            #expect(FluxoraURL.parse(scheme(inner)) == nil,
                    "should reject \(inner)")
        }
    }

    @Test func magnetMediaHintParsedButFlaggedMagnet() {
        let inner = "magnet:?xt=urn:btih:\(hexHash)"
        let request = FluxoraURL.parse(scheme(inner, media: true))
        #expect(request?.mediaHint == true)
        #expect(request?.isMagnet == true)
    }
}
