/// The states of a download's lifecycle.
///
/// The authoritative transition table lives on
/// `DownloadStateMachine.transitions`; it is documented in
/// Docs/ARCHITECTURE.md and exhaustively tested.
///
/// Terminal semantics:
/// - `completed` and `cancelled` are absolute terminals: no
///   transition ever leaves them.
/// - `failed` is terminal for the current generation. The only
///   authorized exit is `failed -> retrying`, which represents a
///   user-authorized new generation, not a spontaneous restart.
public enum DownloadState: Sendable, Hashable, Codable, CaseIterable {
    case created
    case inspecting
    case queued
    case preparing
    case downloading
    case pausing
    case paused
    case waitingForNetwork
    case waitingForSpace
    case retrying
    case verifying
    case finalizing
    case completed
    case failed
    case cancelled

    /// States from which no transition is ever allowed.
    public var isAbsoluteTerminal: Bool {
        switch self {
        case .completed, .cancelled:
            true
        default:
            false
        }
    }

    /// States where the download holds data on disk that a user
    /// might expect to survive a cancel. Used for confirmation UX.
    public var hasPartialData: Bool {
        switch self {
        case .downloading, .pausing, .paused, .waitingForNetwork,
             .waitingForSpace, .retrying:
            true
        default:
            false
        }
    }
}
