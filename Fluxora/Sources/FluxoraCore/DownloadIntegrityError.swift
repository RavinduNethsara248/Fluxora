/// Violations of the integrity contract (Docs/ARCHITECTURE.md,
/// "Integrity contract"). The coordinator and persistence layers
/// must surface these as failures; they must never be silently
/// downgraded to a completed download.
public enum DownloadIntegrityError: Sendable, Hashable, Equatable {
    /// Recorded durable progress exceeds bytes actually written to
    /// disk.
    case durableExceedsWritten
    /// A completed byte range set has a gap.
    case rangeGap
    /// Two recorded ranges overlap.
    case rangeOverlap
    /// Final size does not match the expected content length.
    case sizeMismatch(expected: Int64, actual: Int64)
    /// An expected checksum was supplied and did not match.
    case checksumMismatch
    /// A finalization already happened; a second attempt was
    /// rejected.
    case duplicateFinalization
    /// An operation tried to replace an existing unrelated file.
    case overwriteAttempt
    /// A cancelled or superseded generation attempted to write.
    case staleGeneration
    /// Progress moved outside [0, total] for a known total.
    case progressOutOfRange
}
