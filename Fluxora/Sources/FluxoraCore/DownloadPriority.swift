/// Queue priority for a download. Higher priority downloads are
/// scheduled first when the coordinator enforces simultaneous
/// download limits.
public enum DownloadPriority: Sendable, Hashable, Codable, Comparable, CaseIterable {
    case low
    case normal
    case high

    public static let defaultPriority: DownloadPriority = .normal

    public static func < (lhs: DownloadPriority, rhs: DownloadPriority) -> Bool {
        lhs.rank < rhs.rank
    }

    private var rank: Int {
        switch self {
        case .low: 0
        case .normal: 1
        case .high: 2
        }
    }
}
