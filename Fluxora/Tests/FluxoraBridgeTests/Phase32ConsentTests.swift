import FluxoraBridge
import Foundation
import Testing

// Phase 32 — audit H5/H6 (consent integrity):
//   H5 no sheet-presentation arbitration; anySheetOpen
//      incomplete (AppModel omits About/Welcome), second
//      sheet dropped/undefined, flag true with nothing
//      on screen, may pop later.
//   H6 scheme-confirm silently replaced under click:
//      pendingSchemeRequest overwritten unconditionally
//      while the confirm sheet is showing, receivedAt
//      never checked, no expiry; Confirm is the default
//      (Return) button, so a Return aimed at link A can
//      enqueue link B; a stashed request can surface
//      hours later.
//
// WHY THIS FILE TESTS ONLY BRIDGE PRECONDITIONS:
// There is no app test target, and the consent state
// machine lives in FluxoraApp (AppModel/ContentView),
// which no test target imports. FluxoraBridge exposes
// only the parser below — no request identity, expiry,
// or presentation-arbitration type exists to test
// against (verified by grep of the phase24 bridge and
// the phase32 Sources/FluxoraApp copy: pendingScheme-
// Request is AppModel @Published state, receivedAt is
// a local in the scheme handler). Inventing a consent
// model inside the test target would test the copy,
// not the app, so it is deliberately NOT done here.
//
// Base API verified by grep (phase24 snapshot):
//   FluxoraURLRequest      FluxoraURL.swift:49
//   FluxoraURL.parse(_:)   FluxoraURL.swift:72,76
//
// MANUAL VERIFICATION THE PARENT MUST DO (computer use
// on the Mac, after the H5/H6 fix lands — none of this
// is covered by any automated test):
//   1. Open Fluxora, trigger fluxora://add for link A;
//      with the confirm sheet visible, trigger link B
//      (browser/Terminal `open`). B must NOT replace
//      A's sheet content; B is rejected or queued, and
//      pressing Return/Confirm enqueues A only.
//   2. Trigger link A, leave the sheet up past the
//      expiry (fix target ~60s-2min), then Confirm:
//      nothing is enqueued and the sheet explains the
//      request expired (or the sheet auto-dismisses).
//   3. Trigger link A while another sheet is open
//      (Add, Media, Torrent, Settings, About, Welcome,
//      Discover): exactly one sheet is ever visible,
//      the scheme request is not lost silently, and it
//      does not pop up unprompted much later.
//   4. Confirm is NOT the default button: Return with
//      the scheme sheet focused must not enqueue.
//   5. Cancel leaves no pending request: reopening /
//      refocusing the window shows no stale sheet.
//   6. Menu commands and drag-drop while a sheet is
//      open follow the same arbitration as (3).
// If the fix extracts a consent type into FluxoraBridge
// (recommended: request id + receivedAt + expiry +
// present/queue decision as pure logic), replace this
// file's precondition tests with direct state-machine
// tests: second-request-while-confirming, expiry at
// boundary, confirm-after-expiry, cancel-then-confirm.

private func phase32ConsentScheme(
    _ inner: String, media: Bool = false
) -> String {
    let encoded = inner.addingPercentEncoding(
        withAllowedCharacters: .alphanumerics
    ) ?? ""
    return "fluxora://add?url=\(encoded)"
        + (media ? "&media=1" : "")
}

@Suite("Phase 32 consent bridge preconditions")
struct Phase32ConsentPreconditionTests {
    @Test func distinctLinksAreDistinctRequests() {
        // The sheet's Confirm must be bound to one exact
        // request value; A and B never compare equal.
        let a = FluxoraURL.parse(
            phase32ConsentScheme(
                "https://example.com/a.zip"
            )
        )
        let b = FluxoraURL.parse(
            phase32ConsentScheme(
                "https://example.com/b.zip"
            )
        )
        #expect(a != nil)
        #expect(b != nil)
        #expect(a != b)
    }

    @Test func mediaHintIsPartOfRequestIdentity() {
        let plain = FluxoraURL.parse(
            phase32ConsentScheme(
                "https://example.com/watch"
            )
        )
        let media = FluxoraURL.parse(
            phase32ConsentScheme(
                "https://example.com/watch", media: true
            )
        )
        #expect(plain != nil)
        #expect(media != nil)
        #expect(plain != media)
        let mediaHint: Bool? = media?.mediaHint
        #expect(mediaHint == true)
    }

    @Test func magnetRoutesAsMagnetDespiteMediaHint() {
        // Routing precondition for the Torrent sheet: a
        // media hint must not disguise a magnet.
        let hash =
            "0123456789abcdef0123456789abcdef01234567"
        let request = FluxoraURL.parse(
            phase32ConsentScheme(
                "magnet:?xt=urn:btih:\(hash)", media: true
            )
        )
        let isMagnet: Bool? = request?.isMagnet
        #expect(isMagnet == true)
    }

    @Test func consentCannotBeBypassedByParameters() {
        // No autostart/destination/seed parameter may
        // ride along: unknown params reject the whole
        // request, so consent is the only path in.
        let base = phase32ConsentScheme(
            "https://example.com/a.zip"
        )
        for extra in [
            "&autostart=1", "&confirm=0", "&dest=/tmp",
            "&seed=1", "&silent=true",
        ] {
            let request = FluxoraURL.parse(base + extra)
            #expect(request == nil, "\(extra)")
        }
    }

    @Test func displayedURLIsFetchedURL() {
        // No decoding step between sheet and engine may
        // change the target: urlString is byte-identical
        // to the inner URL the link carried.
        let inner =
            "https://example.com/a%20b.zip?x=1%262"
        let request = FluxoraURL.parse(
            phase32ConsentScheme(inner)
        )
        let urlString: String? = request?.urlString
        #expect(urlString == inner)
    }
}
