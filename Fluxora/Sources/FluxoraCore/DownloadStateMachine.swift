/// Errors produced by the state machine. Value-type, log-safe.
public struct DownloadStateError: Sendable, Hashable, Equatable, Error, CustomStringConvertible {
    public let from: DownloadState
    public let to: DownloadState

    public init(from: DownloadState, to: DownloadState) {
        self.from = from
        self.to = to
    }

    public var description: String {
        "illegal transition from \(from) to \(to)"
    }
}

/// Deterministic download lifecycle state machine.
///
/// A value type with an explicit transition table. Applying an
/// illegal transition never mutates state and never crashes; it
/// returns `.failure(.invalidTransition(...))`.
///
/// The table (also documented in Docs/ARCHITECTURE.md):
///
/// ```text
/// created          -> inspecting, cancelled
/// inspecting       -> queued, failed, cancelled
/// queued           -> preparing, paused, cancelled
/// preparing        -> downloading, failed, cancelled
/// downloading      -> pausing, waitingForNetwork, waitingForSpace,
///                     retrying, verifying, failed, cancelled
/// pausing          -> paused, downloading, cancelled
/// paused           -> downloading, cancelled
/// waitingForNetwork-> downloading, failed, cancelled
/// waitingForSpace  -> downloading, failed, cancelled
/// retrying         -> downloading, failed, cancelled
/// verifying        -> finalizing, failed, cancelled
/// finalizing       -> completed, failed
/// failed           -> retrying          (authorized retry only)
/// completed        -> (none)
/// cancelled        -> (none)
/// ```
///
/// Notes:
/// - `pausing -> downloading` covers a pause request that is
///   superseded by the transfer finishing first.
/// - `finalizing` never goes to `cancelled`: finalization must run
///   to completion or fail. This is deliberate — a half-finished
///   rename is the corruption scenario the integrity contract
///   forbids.
/// - `failed -> retrying` is the only exit from `.failed` and
///   represents an authorized new generation, not a spontaneous
///   restart.
/// - `retrying -> retrying` is not allowed; bounded retry loops are
///   the coordinator's job, and each attempt returns to
///   `.downloading` or terminates at `.failed`.
public struct DownloadStateMachine: Sendable {
    public private(set) var state: DownloadState

    public init(state: DownloadState = .created) {
        self.state = state
    }

    /// The full allowed-transition table. Exposed as `public`
    /// constant so tests and the CLI self-check can enumerate it;
    /// the compiler enforces that every state has an entry.
    public static let transitions: [DownloadState: Set<DownloadState>] = [
        .created: [.inspecting, .cancelled],
        .inspecting: [.queued, .failed, .cancelled],
        .queued: [.preparing, .paused, .cancelled],
        .preparing: [.downloading, .failed, .cancelled],
        .downloading: [
            .pausing, .waitingForNetwork, .waitingForSpace,
            .retrying, .verifying, .failed, .cancelled,
        ],
        .pausing: [.paused, .downloading, .cancelled],
        .paused: [.downloading, .cancelled],
        .waitingForNetwork: [.downloading, .failed, .cancelled],
        .waitingForSpace: [.downloading, .failed, .cancelled],
        .retrying: [.downloading, .failed, .cancelled],
        .verifying: [.finalizing, .failed, .cancelled],
        .finalizing: [.completed, .failed],
        .failed: [.retrying],
        .completed: [],
        .cancelled: [],
    ]

    /// Whether `target` is reachable from the current state.
    public func canTransition(to target: DownloadState) -> Bool {
        Self.transitions[state]?.contains(target) ?? false
    }

    /// Attempts a transition. On an illegal target the machine is
    /// left unchanged and the error is returned. Marked `mutating`
    /// because a successful transition changes the machine's state.
    @discardableResult
    public mutating func transition(to target: DownloadState) -> Result<Void, DownloadStateError> {
        guard canTransition(to: target) else {
            return .failure(DownloadStateError(from: state, to: target))
        }
        state = target
        return .success(())
    }

    /// All states the machine could move to from its current state.
    public var possibleNextStates: Set<DownloadState> {
        Self.transitions[state] ?? []
    }
}
