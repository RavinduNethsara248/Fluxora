import Testing
@testable import FluxoraCore

@Test func priorityOrdering() {
    #expect(DownloadPriority.low < DownloadPriority.normal)
    #expect(DownloadPriority.normal < DownloadPriority.high)
    #expect(DownloadPriority.defaultPriority == .normal)
}

@Test func failureCodesAreStableAndDistinct() {
    let failures: [DownloadFailure] = [
        .http(statusCode: 404),
        .network,
        .diskSpace,
        .destinationMissing,
        .checksumMismatch,
        .invalidRange,
        .serverThrottled(retryAfterSeconds: 5),
        .expired,
        .unknown(message: "test"),
    ]
    let codes = Set(failures.map(\.code))
    #expect(codes.count == failures.count)
    #expect(failures[4].code == 105)
}

@Test func integrityErrorEquality() {
    let a = DownloadIntegrityError.sizeMismatch(expected: 10, actual: 9)
    let b = DownloadIntegrityError.sizeMismatch(expected: 10, actual: 9)
    let c = DownloadIntegrityError.checksumMismatch
    #expect(a == b)
    #expect(a != c)
}

@Test func snapshotCarriesConsistentState() {
    let snapshot = DownloadSnapshot(
        id: DownloadID(),
        state: .downloading,
        progress: DownloadProgress(totalBytes: 100, completedBytes: 50),
        priority: .high
    )
    #expect(snapshot.state == .downloading)
    #expect(snapshot.progress?.fractionComplete == 0.5)
    #expect(snapshot.priority == .high)
    #expect(snapshot.lastFailure == nil)
}
