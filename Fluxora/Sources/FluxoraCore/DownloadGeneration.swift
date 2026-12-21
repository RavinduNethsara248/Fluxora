/// A monotonically increasing transfer-generation counter.
///
/// Every retry or restart of a transfer increments the generation.
/// Workers capture the generation they started with and the
/// coordinator rejects results from any generation that is no
/// longer the current one. This is the mechanism that prevents a
/// stale response from overwriting newer download data and a
/// cancelled generation from writing bytes.
public struct DownloadGeneration: Sendable, Hashable, Codable, Comparable {
    public let value: Int64

    /// The first generation of a download.
    public static let initial = DownloadGeneration(value: 0)

    public init(value: Int64) {
        precondition(value >= 0, "generation values must be non-negative")
        self.value = value
    }

    /// The generation after the next transfer restart.
    ///
    /// Precondition: value is not Int64.max. In practice the counter
    /// would need to exceed 9.2 quintillion restarts; the
    /// precondition documents the bound instead of silently
    /// overflowing.
    public func next() -> DownloadGeneration {
        let (nextValue, overflowed) = value.addingReportingOverflow(1)
        precondition(!overflowed, "generation counter overflow")
        return DownloadGeneration(value: nextValue)
    }

    /// True when this generation is no longer the current one.
    public func isStale(relativeTo current: DownloadGeneration) -> Bool {
        value != current.value
    }

    public static func < (lhs: DownloadGeneration, rhs: DownloadGeneration) -> Bool {
        lhs.value < rhs.value
    }
}
