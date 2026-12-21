import Foundation

/// Stable identifier for a download record.
///
/// A `DownloadID` identifies one logical download across its whole
/// lifetime, including restarts and new generations. It is a
/// deterministic wrapper around a UUID with no clock or machine
/// state, so it is safe to persist and to fabricate in tests.
public struct DownloadID: Sendable, Hashable, Codable, CustomStringConvertible {
    public let raw: UUID

    /// Creates a new unique identifier.
    public init() {
        raw = UUID()
    }

    /// Wraps an existing UUID (e.g. one loaded from persistence).
    public init(raw: UUID) {
        self.raw = raw
    }

    /// Parses an identifier from its canonical string form.
    /// Returns nil for malformed input instead of crashing.
    public init?(rawString: String) {
        guard let uuid = UUID(uuidString: rawString) else { return nil }
        self.raw = uuid
    }

    public var description: String { raw.uuidString }
}
