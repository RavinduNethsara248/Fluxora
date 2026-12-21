import FluxoraBridge
import Foundation
import Testing

// Phase 32 (specialist A): bridge media SSRF gate.
// Duplicate-xt/IDN basics live in Phase32BridgeTests.

private func phase32Scheme(
    _ inner: String, media: Bool = false
) -> String {
    let encoded = inner.addingPercentEncoding(
        withAllowedCharacters: .alphanumerics
    )!
    return "fluxora://add?url=\(encoded)"
        + (media ? "&media=1" : "")
}

@Suite("Phase 32 bridge media SSRF gate")
struct Phase32BridgeMediaGateTests {
    @Test func privateMediaHostsRejected() {
        let inners = [
            "http://127.0.0.1:8096/video",
            "http://192.168.1.10/video",
            "http://10.0.0.5/video",
            "http://[::1]/video",
            "http://[2002:7f00:1::]/video",
            "http://0x7f.0.0.1/video",
            "http://nas.local/video",
            "http://localhost/video",
            "http://169.254.169.254/latest/meta-data",
        ]
        for inner in inners {
            let request = FluxoraURL.parse(
                phase32Scheme(inner, media: true)
            )
            #expect(request == nil)
        }
    }

    @Test func publicMediaAndPrivatePlainAddAllowed() {
        let media = FluxoraURL.parse(phase32Scheme(
            "https://www.youtube.com/watch?v=x",
            media: true
        ))
        #expect(media?.mediaHint == true)
        // Plain add to a LAN server stays allowed; the
        // regular engine policy governs it.
        let plain = FluxoraURL.parse(phase32Scheme(
            "http://192.168.1.10:8096/file.zip"
        ))
        #expect(plain?.mediaHint == false)
    }
}
