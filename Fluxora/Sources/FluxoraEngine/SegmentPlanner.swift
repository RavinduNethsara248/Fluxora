import Foundation

/// One planned segment of a segmented download: a contiguous
/// half-open byte range `[start, end)` of the representation.
///
/// Segments produced by `SegmentPlanner` tile `[0, total)` exactly:
/// no gaps, no overlaps, in ascending order.
public struct SegmentRange: Sendable, Equatable {
    /// Zero-based position in the plan.
    public let index: Int
    /// First byte offset (inclusive).
    public let start: Int64
    /// End byte offset (exclusive). Always `> start` in a plan.
    public let end: Int64

    public init(index: Int, start: Int64, end: Int64) {
        self.index = index
        self.start = start
        self.end = end
    }

    /// Exact byte count of this segment.
    public var length: Int64 { end - start }

    /// HTTP `Range` header value for this segment, e.g.
    /// `bytes=250-499` for `[250, 500)`. HTTP ranges are inclusive
    /// at both ends; the plan is half-open.
    public var httpRangeHeader: String {
        "bytes=\(start)-\(end - 1)"
    }
}

/// Pure segment planning: splits `[0, totalBytes)` into at most
/// `requestedSegments` contiguous segments. No network, no I/O —
/// unit-testable in isolation.
///
/// Scheme: segment sizes differ by at most one byte. With
/// `base = total / count` and `remainder = total % count`, the
/// first `remainder` segments get `base + 1` bytes and the rest get
/// `base` bytes. Example: 1000 bytes over 4 segments is
/// 250/250/250/250; 1001 over 4 is 251/250/250/250.
///
/// The segment count is reduced so no segment is smaller than
/// `minSegmentBytes` (except that a non-empty file always yields at
/// least one segment covering the whole file, even when the file is
/// smaller than `minSegmentBytes`). The requested count is clamped
/// to `1...maxSegments`.
public enum SegmentPlanner {
    /// Hard cap on parallel segments, whatever the caller asks for.
    public static let maxSegments = 16

    /// Adaptive segment count for a representation of
    /// `totalBytes` bytes (Phase 20), used when the caller does
    /// not request an explicit count:
    ///
    /// - `< 4 MiB`: 1 (one request; parallel setup costs more
    ///   than it saves, and the sequential/resumable single-part
    ///   path is the well-tested one)
    /// - `< 32 MiB`: 4
    /// - `< 256 MiB`: 8
    /// - otherwise: 16 (`maxSegments`)
    ///
    /// Pure and total: non-positive sizes yield 1. This is a
    /// request, not a guarantee — `plan` still caps the count so
    /// no segment is smaller than `minSegmentBytes`, so raising
    /// the minimum can only reduce the count, never produce
    /// undersized segments. At the default 1 MiB minimum every
    /// tier's average segment is at least 1 MiB (the smallest is
    /// exactly 4 MiB / 4), so the cap does not bite adaptively.
    public static func adaptiveSegmentCount(forSize totalBytes: Int64) -> Int {
        let mib: Int64 = 1_048_576
        switch totalBytes {
        case ..<(4 * mib):
            return 1
        case ..<(32 * mib):
            return 4
        case ..<(256 * mib):
            return 8
        default:
            return maxSegments
        }
    }

    /// Resolves a caller's segment request against a known size:
    /// an explicit request is clamped to `1...maxSegments`; `nil`
    /// means adaptive (`adaptiveSegmentCount(forSize:)`). The
    /// result is what gets handed to `plan` as
    /// `requestedSegments`, whose min-segment cap still applies.
    public static func resolvedSegmentCount(
        requested: Int?,
        totalBytes: Int64
    ) -> Int {
        guard let requested else {
            return adaptiveSegmentCount(forSize: totalBytes)
        }
        return min(max(requested, 1), maxSegments)
    }

    /// Plans segments for a representation of `totalBytes` bytes.
    ///
    /// - Returns: an empty array when `totalBytes <= 0` (nothing to
    ///   segment; zero-byte files take the sequential path),
    ///   otherwise 1...min(requested, maxSegments) segments tiling
    ///   `[0, totalBytes)` exactly.
    public static func plan(
        totalBytes: Int64,
        requestedSegments: Int,
        minSegmentBytes: Int64
    ) -> [SegmentRange] {
        guard totalBytes > 0 else { return [] }

        let requested = min(max(requestedSegments, 1), maxSegments)
        let minimum = max(minSegmentBytes, 1)

        // Largest count whose average segment still meets the
        // minimum size. Integer division; totalBytes and minimum
        // are both positive here, so this cannot overflow.
        let countBySize = totalBytes / minimum
        let count = max(1, min(Int64(requested), countBySize))

        let base = totalBytes / count
        let remainder = totalBytes % count

        var segments: [SegmentRange] = []
        segments.reserveCapacity(Int(count))
        var offset: Int64 = 0
        for index in 0..<count {
            let length = base + (index < remainder ? 1 : 0)
            segments.append(SegmentRange(
                index: Int(index),
                start: offset,
                end: offset + length
            ))
            offset += length
        }
        return segments
    }
}

/// Pure work-stealing decisions (Phase 14): whether an unfinished
/// part's remainder is worth splitting, where to split it, and
/// which part to steal from. No network, no I/O, no locking — the
/// stateful coordination lives in `WorkStealingCoordinator`.
public enum StealPlanner {
    /// Split point for stealing the tail of `[cursor, end)`, or
    /// nil when the remainder is too small to be worth a second
    /// request. A split requires `remaining >= 2 * minStealBytes`
    /// so both the victim's kept half and the stolen tail are at
    /// least `minStealBytes`; the split is the remainder's
    /// midpoint, so the tail is never smaller than the kept half.
    public static func splitPoint(
        cursor: Int64,
        end: Int64,
        minStealBytes: Int64
    ) -> Int64? {
        let minimum = max(minStealBytes, 1)
        let remaining = end - cursor
        guard remaining >= 2 * minimum else { return nil }
        return cursor + remaining / 2
    }

    /// Chooses the steal victim: the candidate with the largest
    /// remaining range that `splitPoint` would accept, breaking
    /// ties by lowest part ID for determinism. Returns the
    /// candidate's `index` (the coordinator's part ID), or nil
    /// when no candidate is worth stealing from.
    public static func victimPartID(
        candidates: [(index: Int, remaining: Int64)],
        minStealBytes: Int64
    ) -> Int? {
        let minimum = max(minStealBytes, 1)
        return candidates
            .filter { $0.remaining >= 2 * minimum }
            .max {
                if $0.remaining != $1.remaining {
                    return $0.remaining < $1.remaining
                }
                return $0.index > $1.index
            }?
            .index
    }
}
