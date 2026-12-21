/// A half-open byte interval `[start, end)` over a download's byte
/// space.
///
/// Half-open intervals are the single internal representation: they
/// tile a file without off-by-one ambiguity. The inclusive HTTP
/// `Range` header form is derived only at the networking boundary
/// via `httpRangeHeader`.
///
/// Offsets use `Int64` with checked arithmetic throughout; values
/// are valid up to `Int64.max` (about 9.2 exabytes), far beyond the
/// 4 GB boundary.
public struct DownloadByteRange: Sendable, Hashable, Codable, Comparable {
    public let start: Int64
    /// Exclusive upper bound. Always `end >= start`.
    public let end: Int64

    /// Creates a range, rejecting negative starts and reversed or
    /// negative ends.
    ///
    /// A zero-length range (`start == end`) is a valid value: it
    /// represents an empty interval, and `httpRangeHeader` is nil
    /// for it, so no invalid HTTP range is ever constructed for a
    /// zero-byte file.
    public init?(start: Int64, end: Int64) {
        guard start >= 0, end >= start else { return nil }
        self.start = start
        self.end = end
    }

    /// Number of bytes in the range. Safe: `end >= start` holds by
    /// construction.
    public var length: Int64 { end - start }

    public var isEmpty: Bool { end == start }

    /// The HTTP `Range` request value for this interval, or nil when
    /// the interval is empty (zero-byte files must never produce a
    /// range request).
    public var httpRangeHeader: String? {
        guard length > 0 else { return nil }
        guard let endInclusive = Self.checkedSubtract(end, 1) else { return nil }
        return "bytes=\(start)-\(endInclusive)"
    }

    /// Checked subtraction; nil on underflow.
    public static func checkedSubtract(_ a: Int64, _ b: Int64) -> Int64? {
        let (value, overflowed) = a.subtractingReportingOverflow(b)
        return overflowed ? nil : value
    }

    /// Checked addition; nil on overflow.
    public static func checkedAdd(_ a: Int64, _ b: Int64) -> Int64? {
        let (value, overflowed) = a.addingReportingOverflow(b)
        return overflowed ? nil : value
    }

    /// True when `other` lies entirely inside this range.
    public func contains(_ other: DownloadByteRange) -> Bool {
        start <= other.start && other.end <= end
    }

    /// True when the ranges share at least one byte. Empty ranges
    /// share no bytes with anything, including other empty ranges.
    public func overlaps(_ other: DownloadByteRange) -> Bool {
        guard !isEmpty, !other.isEmpty else { return false }
        return start < other.end && other.start < end
    }

    public static func < (lhs: DownloadByteRange, rhs: DownloadByteRange) -> Bool {
        if lhs.start != rhs.start { return lhs.start < rhs.start }
        return lhs.end < rhs.end
    }
}

/// Pure functions that plan segment layouts.
///
/// No allocation or I/O happens here; everything is unit-testable
/// without a network or a file system.
public enum ByteRangePlanning {
    /// Splits the interval `[0, totalBytes)` into exactly `count`
    /// half-open intervals that tile it without gaps or overlaps.
    ///
    /// The first `remainder` segments are one byte longer than the
    /// last ones, where
    /// `remainder = totalBytes % count`.
    ///
    /// Returns nil on invalid input: negative total, non-positive
    /// count, or a total of zero combined with a positive count
    /// (a zero-byte file has no segments — the caller downloads it
    /// with a single un-ranged request or skips it entirely).
    ///
    /// All arithmetic is overflow-checked.
    public static func split(totalBytes: Int64, count: Int) -> [DownloadByteRange]? {
        guard totalBytes >= 0 else { return nil }
        guard count > 0 else { return nil }
        guard totalBytes > 0 else { return nil }

        let segments = Int64(count)
        let base = totalBytes / segments
        let remainder = Int(totalBytes % segments)

        var result: [DownloadByteRange] = []
        result.reserveCapacity(count)
        var cursor: Int64 = 0
        for index in 0..<count {
            let extra: Int64 = index < remainder ? 1 : 0
            guard let segmentLength = DownloadByteRange.checkedAdd(base, extra),
                  let segmentEnd = DownloadByteRange.checkedAdd(cursor, segmentLength)
            else {
                return nil
            }
            guard let range = DownloadByteRange(start: cursor, end: segmentEnd) else {
                return nil
            }
            result.append(range)
            cursor = segmentEnd
        }
        guard cursor == totalBytes else { return nil }
        return result
    }
}
