import Foundation
import Testing

@testable import FluxoraMedia

// Phase 34 (specialist E): already-downloaded outcome
// tracking. With --no-overwrites a re-added title
// completes pointing at the old file; callers must be
// able to tell "nothing fetched" from a fresh fetch
// (surface it, skip quarantine/extract) and from a
// mixed playlist (quarantine fetched items only).

@Suite("Phase 34 media outcome")
struct Phase34MediaOutcomeTests {
    @Test func alreadyDownloadedOnlyIsNothingFetched() {
        var outcome = MediaDownloadOutcome()
        outcome.record(
            .alreadyDownloaded(path: "/dl/Song.mp4")
        )
        outcome.record(.finished(filePath: "/dl/Song.mp4"))
        #expect(outcome.sawAlreadyDownloaded)
        #expect(!outcome.sawFetch)
        #expect(outcome.nothingFetched)
        #expect(outcome.alreadyDownloadedPaths
            == ["/dl/Song.mp4"])
    }

    @Test func freshFetchIsNotNothingFetched() {
        var outcome = MediaDownloadOutcome()
        outcome.record(.destination(path: "/dl/Song.f1"))
        outcome.record(.progress(
            percent: 50, total: nil, speed: nil, eta: nil
        ))
        outcome.record(.merging(path: "/dl/Song.mp4"))
        outcome.record(.finished(filePath: "/dl/Song.mp4"))
        #expect(outcome.sawFetch)
        #expect(!outcome.nothingFetched)
    }

    @Test func mixedPlaylistFetchesAndSkips() {
        var outcome = MediaDownloadOutcome()
        outcome.record(
            .alreadyDownloaded(path: "/dl/Old.mp4")
        )
        outcome.record(.destination(path: "/dl/New.f1"))
        outcome.record(.finished(filePath: "/dl/New.mp4"))
        #expect(outcome.sawAlreadyDownloaded)
        #expect(outcome.sawFetch)
        #expect(!outcome.nothingFetched)
        #expect(outcome.alreadyDownloadedPaths
            == ["/dl/Old.mp4"])
    }

    @Test func duplicateAlreadyPathsRecordedOnce() {
        var outcome = MediaDownloadOutcome()
        outcome.record(
            .alreadyDownloaded(path: "/dl/Song.mp4")
        )
        outcome.record(
            .alreadyDownloaded(path: "/dl/Song.mp4")
        )
        outcome.record(.alreadyDownloaded(path: nil))
        #expect(outcome.alreadyDownloadedPaths.count == 1)
        #expect(outcome.nothingFetched)
    }

    @Test func errorAndTerminalDoNotCountAsFetch() {
        var outcome = MediaDownloadOutcome()
        outcome.record(.error(message: "boom"))
        outcome.record(.failed(message: "boom"))
        #expect(!outcome.sawFetch)
        #expect(!outcome.nothingFetched)
    }
}

// Phase 34 (specialist E7, integrator): punycode
// media hosts. url.host IDNA-decodes xn-- labels,
// which the ASCII host classifier then rejected as
// private; validation now classifies the raw
// authority host.
@Suite("Phase 34 media punycode host")
struct Phase34MediaPunycodeTests {
    @Test func publicPunycodeHostIsValid() throws {
        let url = try #require(URL(
            string: "https://xn--mnchen-3ya.example/v"
        ))
        #expect(MediaURLValidator.validationError(
            for: url, allowPrivateHost: false
        ) == nil)
    }

    @Test func ipv6LoopbackStillPrivate() throws {
        // Bracketed authority: rawHost strips the
        // brackets, classifier sees ::1.
        let url = try #require(URL(
            string: "https://[::1]/v"
        ))
        #expect(MediaURLValidator.validationError(
            for: url, allowPrivateHost: false
        ) == .privateHost)
    }

    @Test func loopbackLiteralStillPrivate() throws {
        let url = try #require(URL(
            string: "https://127.0.0.1/v"
        ))
        #expect(MediaURLValidator.validationError(
            for: url, allowPrivateHost: false
        ) == .privateHost)
    }
}
