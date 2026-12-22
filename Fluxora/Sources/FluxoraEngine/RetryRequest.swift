import FluxoraStore
import Foundation

/// BUG-02: parameters for manually retrying a terminal
/// download as a new record. Pure mapping from the stored
/// record so the app's Retry action cannot silently drop
/// integrity-relevant fields — it previously rebuilt the
/// request without `expectedSHA256`, so a CLI-created
/// checksummed download retried from the UI completed
/// unverified. Kept in FluxoraEngine (not the app target,
/// which has no test target) so the mapping is unit-tested.
public struct RetryRequest: Sendable, Equatable {
    public var urlString: String
    public var destinationDirectory: URL
    public var priority: Int
    /// Segment count to request; nil = adaptive. Mirrors
    /// the mirror-spawn precedent: a recorded plan size
    /// (> 0) is preserved, the 0 adaptive sentinel is not
    /// forwarded as a literal request.
    public var segments: Int?
    /// Caller-supplied expected SHA-256, preserved so the
    /// retry is verified exactly like the original.
    public var expectedSHA256: String?

    public init(record: DownloadRecord) {
        urlString = record.url
        destinationDirectory = URL(
            fileURLWithPath: record.destinationDirectory
        )
        priority = record.priority
        segments = record.segmentsUsed > 0
            ? record.segmentsUsed : nil
        expectedSHA256 = record.expectedSHA256
    }
}
