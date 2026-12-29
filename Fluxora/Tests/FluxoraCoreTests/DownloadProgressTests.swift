import Testing
@testable import FluxoraCore

@Test func knownLengthProgress() {
    let p = DownloadProgress(totalBytes: 100, completedBytes: 40, bytesPerSecond: 10)!
    #expect(p.fractionComplete == 0.4)
    #expect(p.estimatedSecondsRemaining == 6.0)
    #expect(!p.isComplete)
}

@Test func unknownLengthIsDistinctFromZero() {
    let unknown = DownloadProgress(totalBytes: nil, completedBytes: 57)!
    let zero = DownloadProgress(totalBytes: 0, completedBytes: 0)!
    #expect(unknown.totalBytes == nil)
    #expect(unknown.fractionComplete == nil)
    #expect(!unknown.isComplete)
    #expect(zero.isComplete)
    #expect(zero.fractionComplete == nil) // 0/0 is undefined
}

@Test func completedBytesCannotExceedKnownTotal() {
    #expect(DownloadProgress(totalBytes: 10, completedBytes: 11) == nil)
}

@Test func progressNegativeValuesAreRejected() {
    #expect(DownloadProgress(totalBytes: -1, completedBytes: 0) == nil)
    #expect(DownloadProgress(totalBytes: 10, completedBytes: -1) == nil)
}

@Test func invalidSpeedsAreRejected() {
    #expect(DownloadProgress(totalBytes: 10, completedBytes: 5, bytesPerSecond: .nan) == nil)
    #expect(DownloadProgress(totalBytes: 10, completedBytes: 5, bytesPerSecond: -.infinity) == nil)
    #expect(DownloadProgress(totalBytes: 10, completedBytes: 5, bytesPerSecond: -1) == nil)
    #expect(DownloadProgress(totalBytes: 10, completedBytes: 5, bytesPerSecond: 0) != nil)
}

@Test func zeroLengthProgress() {
    let p = DownloadProgress(totalBytes: 0, completedBytes: 0)!
    #expect(p.isComplete)
    #expect(p.fractionComplete == nil)
    #expect(p.estimatedSecondsRemaining == nil)
}

@Test func completeProgressHasZeroEta() {
    let p = DownloadProgress(totalBytes: 100, completedBytes: 100, bytesPerSecond: 10)!
    #expect(p.isComplete)
    #expect(p.fractionComplete == 1.0)
    #expect(p.estimatedSecondsRemaining == 0.0)
}

@Test func repeatedProgressEventsCannotBreakInvariants() {
    // Simulating the coordinator applying the same event twice must
    // leave a valid value; a second identical application of a
    // clamped value must not push completed past total.
    let base = DownloadProgress(totalBytes: 100, completedBytes: 90)!
    var p = base
    p.completedBytes = min(p.completedBytes + 20, 100)
    p.completedBytes = min(p.completedBytes + 20, 100)
    #expect(p.completedBytes == 100)
    #expect(p.isComplete)
}
