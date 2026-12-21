/// Categorized failure of a download attempt.
///
/// Values carry enough context to produce a useful user-facing
/// description without re-inspecting the network.
public enum DownloadFailure: Sendable, Hashable, Codable {
    /// HTTP response with a status code outside the retryable set.
    case http(statusCode: Int)
    /// Transient network-level failure (connection reset, DNS, TLS
    /// handshake failure, route change).
    case network
    /// Destination volume or file system error.
    case diskSpace
    /// The destination path no longer exists or is inaccessible
    /// (e.g. an external drive was removed).
    case destinationMissing
    /// A supplied expected checksum did not match the final file.
    case checksumMismatch
    /// The server refused or invalidated the requested byte range.
    case invalidRange
    /// The server is rate-limiting; honor the supplied delay.
    case serverThrottled(retryAfterSeconds: Int?)
    /// The link expired (common for CDN / signed URLs).
    case expired
    /// Any other failure that did not fit the categories above.
    case unknown(message: String)

    /// A stable, log-friendly code for each category.
    public var code: Int {
        switch self {
        case .http: 101
        case .network: 102
        case .diskSpace: 103
        case .destinationMissing: 104
        case .checksumMismatch: 105
        case .invalidRange: 106
        case .serverThrottled: 107
        case .expired: 108
        case .unknown: 109
        }
    }
}
