/// A snapshot of transfer progress. Value type; safe to send to the
/// UI or to persist.
///
/// Distinction preserved by construction:
/// - `totalBytes == nil` means the total is unknown.
/// - `totalBytes == 0` means the resource is a known zero-byte file.
/// Those are different facts and are never conflated.
public struct DownloadProgress: Sendable, Hashable, Codable {
    /// Expected total size, or nil when the server did not supply
    /// one. Never negative.
    public let totalBytes: Int64?
    /// Unique, durable bytes received so far. Never negative and
    /// never greater than `totalBytes` when the total is known.
    public var completedBytes: Int64
    /// Measured throughput, or nil when not yet meaningful. Never
    /// negative, never NaN or infinite.
    public var bytesPerSecond: Double?

    /// Builds a progress value, rejecting any input that would
    /// violate the invariants above.
    public init?(totalBytes: Int64?, completedBytes: Int64, bytesPerSecond: Double? = nil) {
        guard completedBytes >= 0 else { return nil }
        guard totalBytes.map({ $0 >= 0 }) ?? true else { return nil }
        if let total = totalBytes, completedBytes > total { return nil }
        guard let speed = bytesPerSecond else {
            self.totalBytes = totalBytes
            self.completedBytes = completedBytes
            self.bytesPerSecond = nil
            return
        }
        guard speed.isFinite, speed >= 0 else { return nil }
        self.totalBytes = totalBytes
        self.completedBytes = completedBytes
        self.bytesPerSecond = speed
    }

    /// Completion fraction in `[0, 1]`, or nil when it is
    /// undefined: total unknown, or a zero-byte file (0/0).
    public var fractionComplete: Double? {
        guard let total = totalBytes, total > 0 else { return nil }
        return Double(completedBytes) / Double(total)
    }

    /// True only when a known total exists and is fully satisfied.
    /// A zero-byte file is complete; a file with an unknown total
    /// is never "complete" in this sense — completion for unknown
    /// totals is decided by the engine (end-of-stream), not by this
    /// value.
    public var isComplete: Bool {
        guard let total = totalBytes else { return false }
        return completedBytes == total
    }

    /// Estimated time to completion in seconds, or nil when the
    /// total is unknown or no positive speed is measured. Zero when
    /// the transfer is already complete and a positive speed was
    /// measured.
    public var estimatedSecondsRemaining: Double? {
        guard let total = totalBytes,
              let speed = bytesPerSecond, speed > 0
        else { return nil }
        let remaining = total - completedBytes
        guard remaining >= 0 else { return nil }
        return Double(remaining) / speed
    }
}
