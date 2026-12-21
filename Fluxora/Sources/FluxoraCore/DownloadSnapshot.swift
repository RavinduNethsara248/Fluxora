/// An immutable, sendable view of one download at one moment.
///
/// The UI and persistence layers consume snapshots; they never
/// reach into live engine state. Snapshots are what the coordinator
/// publishes, so a consumer can safely hold one while the real
/// transfer continues.
public struct DownloadSnapshot: Sendable, Hashable, Codable {
    public let id: DownloadID
    public let generation: DownloadGeneration
    public let state: DownloadState
    public let progress: DownloadProgress?
    public let priority: DownloadPriority
    /// Present when the most recent attempt failed or when the
    /// download is currently in `.retrying`.
    public let lastFailure: DownloadFailure?

    public init(
        id: DownloadID,
        generation: DownloadGeneration = .initial,
        state: DownloadState,
        progress: DownloadProgress? = nil,
        priority: DownloadPriority = .defaultPriority,
        lastFailure: DownloadFailure? = nil
    ) {
        self.id = id
        self.generation = generation
        self.state = state
        self.progress = progress
        self.priority = priority
        self.lastFailure = lastFailure
    }
}
