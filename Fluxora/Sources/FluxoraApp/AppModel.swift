import AppKit
import Darwin
import FluxoraBridge
import FluxoraDiscover
import FluxoraEngine
import FluxoraMedia
import FluxoraOrganize
import FluxoraTorrent
import FluxoraStore
import Foundation
import UserNotifications

/// One row in the download list: the persisted record plus the
/// recorded downloaded-byte count (sum of segment progress).
/// `DownloadRecord` itself carries no downloaded count — progress
/// lives in segment rows — so the model pairs them for the view.
struct DownloadRow: Identifiable, Sendable {
    let record: DownloadRecord
    let downloadedBytes: Int64
    /// Smoothed transfer speed (Phase 8), only while downloading.
    var speedBytesPerSecond: Double?
    /// Estimated seconds remaining, when speed and total known.
    var etaSeconds: Double?
    /// Phase 12 heuristic: queued, no progress yet, created
    /// <30 s ago and already eligible — the engine is most
    /// likely probing the server (record stays .queued until
    /// the probe answers). Label only; state is unchanged.
    var isConnecting = false
    /// Phase 34 (#15): queueEligibleAt has passed.
    /// Stored (not computed from Date()) so row
    /// equality flips when a scheduled row comes due
    /// and the "Scheduled for …" line refreshes.
    var isScheduleDue = false

    var id: UUID { record.id }

    /// Fraction complete in [0, 1] when the total is known.
    var fractionComplete: Double? {
        guard let total = record.totalBytes, total > 0 else {
            return record.state == .completed ? 1 : nil
        }
        return min(max(Double(downloadedBytes) / Double(total), 0), 1)
    }
}


/// One media job (Phase 9; persisted Phase 24). Jobs are
/// saved to Application Support/Fluxora/jobs.json and
/// restored on launch: a job that was running when the
/// app quit comes back `.interrupted` with a Resume
/// button that re-runs the same request (yt-dlp keeps
/// its partial file and `--continue` resumes exactly).
/// Nothing restarts on its own..
struct MediaJob: Identifiable {
    enum State: Equatable {
        case running
        /// Was running when the app quit (Phase 24).
        case interrupted
        case completed
        case failed
        case cancelled
    }

    let id: UUID
    let urlString: String
    let format: MediaFormat
    /// Phase 24: retained so a restored job re-runs
    /// the same request (was previously start-only).
    var playlist = false
    let destinationDirectory: URL
    /// Phase 24: persistence ordering/cap.
    var createdAt = Date()
    var state: State = .running
    /// Display title: output filename once known, else the URL.
    var title: String
    var percent: Double?
    var speedText: String?
    var etaText: String?
    /// e.g. "Merging…", "Extracting audio…".
    var statusText: String?
    var filePath: String?
    var errorMessage: String?
    var completedAt: Date?
    /// Which yt-dlp stream is downloading (video formats
    /// fetch video then audio as separate streams, then
    /// merge — progress resets per stream, so the row
    /// labels the phase and shows overall progress).
    var streamIndex: Int = 0
    /// "12.4 MB of 18.2 MB" across both streams.
    var sizeText: String?
    var finishedStreamBytes: Double = 0
    var currentStreamTotalBytes: Double?
    var lastDestinationPath: String?
    /// Phase 34 (E1): already-downloaded tracking
    /// for this run only; never persisted.
    var outcome = MediaDownloadOutcome()

    var isRunning: Bool { state == .running }
}

/// One torrent job (Phase 11; persisted Phase 24, same
/// restore rule as media jobs: running at quit returns
/// `.interrupted`, Resume re-runs the same request and
/// aria2's `.aria2` control file resumes exactly).
/// Seeding is NEVER persisted or restored: a resumed
/// torrent always runs with seeding off (Phase 22
/// opt-in-per-download)..
struct TorrentJob: Identifiable {
    enum State: Equatable {
        case running
        /// Was running when the app quit (Phase 24).
        case interrupted
        case completed
        case failed
        case cancelled
    }

    let id: UUID
    let source: TorrentSource
    let destinationDirectory: URL
    let seedMinutes: Int
    /// Phase 24: persistence ordering/cap.
    var createdAt = Date()
    var state: State = .running
    /// Display title: torrent name once known, else the
    /// magnet display name / .torrent filename.
    var title: String
    var percent: Double?
    var downloadedText: String?
    var totalText: String?
    var peers: Int?
    var seeds: Int?
    var downloadSpeedText: String?
    var uploadSpeedText: String?
    var etaText: String?
    /// e.g. "Fetching metadata…", "Seeding…".
    var statusText: String? = "Fetching metadata…"
    var filePath: String?
    var errorMessage: String?
    var completedAt: Date?
    /// Phase 15 file-picker selection (aria2 1-based
    /// indices); nil = all files in the torrent.
    var selectedFileIndices: [Int]? = nil

    var isRunning: Bool { state == .running }
}

/// Presents completion notifications as banners even while
/// Fluxora is frontmost (Phase 14). Without a delegate,
/// macOS delivers foreground notifications silently to
/// Notification Center. Retained by AppModel; installed
/// lazily on the first notification, never at launch.
final class NotificationPresenter: NSObject,
    UNUserNotificationCenterDelegate {
    /// Set by AppModel; notification click brings the
    /// main window forward (Phase 32 — clicks used to
    /// do nothing).
    nonisolated(unsafe) var onOpen:
        (@MainActor @Sendable () -> Void)?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler:
            @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler:
            @escaping () -> Void
    ) {
        let handler = onOpen
        Task { @MainActor in handler?() }
        completionHandler()
    }
}

/// Sidebar filters (Phase 16 UI remake). View state
/// only; filtering lives in AppModel computed lists.
enum SidebarFilter: String, CaseIterable, Identifiable {
    case all
    case downloading
    case completed
    case failed
    case media
    case torrents

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return "All"
        case .downloading: return "Downloading"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .media: return "Media"
        case .torrents: return "Torrents"
        }
    }

    var systemImage: String {
        switch self {
        case .all: return "tray.full"
        case .downloading: return "arrow.down.circle"
        case .completed: return "checkmark.circle"
        case .failed: return "exclamationmark.circle"
        case .media: return "film"
        case .torrents: return "network"
        }
    }
}

/// App state and actions (Phase 7).
///
/// Owns the store, engine, and queue for the app's lifetime —
/// the queue must be retained while running (its detached tasks
/// hold it weakly). Refresh is by polling the store every
/// 500 ms: the engine already throttles recorded progress
/// (256 KiB / 250 ms), so polling shows near-live progress
/// without event plumbing, and it also picks up state written
/// by a CLI process sharing the database. Queue events are
/// deliberately not consumed in Phase 7 (reliability first).
///
/// `@Published`/`ObservableObject` rather than the `@Observable`
/// macro: macro support under Command Line Tools only (no
/// Xcode) is untested in this project, and the classic API is
/// sufficient for one list.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var rows: [DownloadRow] = []
    /// Phase 32: single displayed alert; further alerts
    /// queue instead of stomping it. Phase 34 fix: the
    /// Phase 32 version recursed infinitely — a helper
    /// called from didSet assigned alertMessage again,
    /// which (unlike assignment inside didSet itself)
    /// re-fires didSet, ping-ponging old/new values
    /// until stack overflow; and enqueueAlert compared
    /// the message against alertMessage, which already
    /// held that same message, so queued alerts were
    /// always dropped. Now: `presentAlert` is the
    /// explicit entry point, and direct assignments
    /// (dismissal from ContentView, legacy call sites)
    /// are reconciled under a reentrancy guard.
    @Published var alertMessage: String? {
        didSet { alertMessageChanged(oldValue) }
    }
    private var alertQueue: [String] = []
    /// True while alertMessageChanged itself writes
    /// alertMessage (restore/clear); the nested didSet
    /// must not reconcile its own write.
    private var isReconcilingAlert = false

    /// True while a root-level presentation owns the
    /// screen and the root alert cannot present
    /// reliably: an active/transitioning sheet, or
    /// either root confirm (clear-completed,
    /// clipboard-insecure). Phase 34: the confirms
    /// were in the sheet gate but missing from the
    /// alert gate, so an alert raised while one was
    /// up fought it for presentation. Sheet-local
    /// alerts (batch/discover/torrent-file) need no
    /// entry: their sheet already makes this true.
    private var alertPresentationBusy: Bool {
        activeSheet != nil
            || sheetTransitionTask != nil
            || showingClearCompletedConfirm
            || showingClipboardInsecureConfirm
            || showingNonResumablePauseConfirm
            || modalPanelOpen
    }

    /// Explicit alert entry point (Phase 34). Shows
    /// now when free, else queues FIFO behind the
    /// showing alert / open sheet / root confirm.
    /// Duplicates of the showing or a queued alert
    /// are dropped; queue is capped (see enqueue).
    func presentAlert(_ message: String) {
        guard message != alertMessage else { return }
        if alertMessage == nil, !alertPresentationBusy {
            isReconcilingAlert = true
            alertMessage = message
            isReconcilingAlert = false
        } else {
            enqueueAlert(message)
        }
    }
    /// Refresh-failure alert fires once per outage,
    /// not on every 500 ms poll.
    private var refreshErrorAlerted = false

    private func alertMessageChanged(_ oldValue: String?) {
        // Our own restore/clear below: not a new alert.
        guard !isReconcilingAlert else { return }
        guard let message = alertMessage else {
            // Dismissed: route through pumpSheetQueue()
            // so a queued scheme consent (which expires)
            // still presents before the next queued
            // alert; showing the alert directly here
            // bypassed scheme-first arbitration.
            pumpSheetQueue()
            return
        }
        if let oldValue {
            // An alert is already showing (oldValue is
            // it; alertMessage holds the newcomer).
            // Queue the newcomer, restore the showing
            // one under the guard so this write does
            // not re-enter reconciliation.
            if oldValue != message {
                enqueueAlert(message)
            }
            isReconcilingAlert = true
            alertMessage = oldValue
            isReconcilingAlert = false
            return
        }
        if alertPresentationBusy {
            enqueueAlert(message)
            isReconcilingAlert = true
            alertMessage = nil
            isReconcilingAlert = false
        }
    }

    /// Queue only: callers guarantee `message` is not
    /// the showing alert (presentAlert checks;
    /// alertMessageChanged's oldValue is the showing
    /// one). Phase 34: do NOT compare against
    /// alertMessage here — during didSet it already
    /// holds the incoming message, so that guard
    /// dropped every queued alert.
    private func enqueueAlert(_ message: String) {
        guard !alertQueue.contains(message),
              alertQueue.count < 10
        else { return }
        alertQueue.append(message)
    }

    // View state lives here, not in @State: in this SDK @State
    // is a SwiftUI macro whose plugin (SwiftUIMacros) ships with
    // Xcode, not Command Line Tools, so @State fails to compile
    // in the no-Xcode build (verified 2026-12-18). @Published on
    // the model gives the same bindings via $model.<property>.
    @Published var showingAddSheet = false {
        didSet { sheetFlagChanged(.add, showingAddSheet) }
    }
    @Published var showingSettings = false {
        didSet { sheetFlagChanged(.settings, showingSettings) }
    }
    /// Phase 24: Cmd+/ keyboard-shortcuts overlay.
    @Published var showingShortcuts = false {
        didSet { sheetFlagChanged(.shortcuts, showingShortcuts) }
    }
    /// Phase 25: custom About sheet (replaces the
    /// default About panel via .appInfo command group).
    @Published var showingAbout = false {
        didSet { sheetFlagChanged(.about, showingAbout) }
    }
    /// Phase 25: first-launch welcome, shown once
    /// until "Get Started" sets fluxora.welcomed.
    @Published var showingWelcome =
        !UserDefaults.standard.bool(
            forKey: "fluxora.welcomed"
        ) {
        didSet { sheetFlagChanged(.welcome, showingWelcome) }
    }

    func finishWelcome() {
        UserDefaults.standard.set(
            true, forKey: "fluxora.welcomed"
        )
        showingWelcome = false
    }

    // MARK: Sheet arbitration (Phase 32, audit H5)
    //
    // Ten .sheet modifiers share one view; SwiftUI
    // presents at most one and silently drops (or
    // later pops) a second flag set while one is up,
    // so consent state could diverge from what is on
    // screen. Every presentation now goes through
    // presentSheet: one active sheet, the rest queue
    // FIFO (scheme consent jumps the queue), and the
    // next presents 400 ms after dismissal — the
    // delay SwiftUI needs, cancellable and guarded
    // here instead of in scattered Task.sleep calls.
    // Direct flag writes (menu commands, bindings,
    // dismiss()) are reconciled in sheetFlagChanged:
    // a flag raised while another sheet is active is
    // reverted and queued, never dropped.
    enum SheetKind: Equatable {
        case add, media, torrent, discover, settings
        case shortcuts, detail, about, welcome
        case schemeConfirm
    }

    private var activeSheet: SheetKind?
    private var sheetQueue:
        [(kind: SheetKind, prepare: () -> Void)] = []
    private var sheetTransitionTask: Task<Void, Never>?

    /// Presents `kind` now if the gate is free, else
    /// queues it. `prepare` runs at presentation time
    /// (not queue time), so prefills/drafts are fresh
    /// and a queued sheet never mutates the open one.
    /// Re-presenting the active sheet runs `prepare`
    /// (e.g. a new prefill); re-presenting a queued
    /// sheet replaces its prepare.
    func presentSheet(
        _ kind: SheetKind,
        front: Bool = false,
        prepare: @escaping () -> Void = {}
    ) {
        if activeSheet == kind {
            prepare()
            return
        }
        if let index = sheetQueue.firstIndex(
            where: { $0.kind == kind }
        ) {
            sheetQueue[index].prepare = prepare
            if front, index > 0 {
                let entry = sheetQueue.remove(at: index)
                sheetQueue.insert(entry, at: 0)
            }
            return
        }
        if !alertPresentationBusy, alertMessage == nil {
            activateSheet(kind, prepare: prepare)
        } else if front {
            sheetQueue.insert(
                (kind: kind, prepare: prepare), at: 0
            )
        } else {
            sheetQueue.append(
                (kind: kind, prepare: prepare)
            )
        }
    }

    private func activateSheet(
        _ kind: SheetKind, prepare: () -> Void
    ) {
        prepare()
        activeSheet = kind
        setSheetFlag(kind, true)
    }

    /// Removes a queued (not yet presented) sheet,
    /// e.g. Discover closed before it ever showed.
    func cancelQueuedSheet(_ kind: SheetKind) {
        sheetQueue.removeAll { $0.kind == kind }
    }

    private func setSheetFlag(
        _ kind: SheetKind, _ presented: Bool
    ) {
        switch kind {
        case .add: showingAddSheet = presented
        case .media: showingMediaSheet = presented
        case .torrent: showingTorrentSheet = presented
        case .discover: showingDiscoverSheet = presented
        case .settings: showingSettings = presented
        case .shortcuts: showingShortcuts = presented
        case .detail: showingDetail = presented
        case .about: showingAbout = presented
        case .welcome: showingWelcome = presented
        case .schemeConfirm:
            showingSchemeConfirm = presented
        }
    }

    private func sheetFlagChanged(
        _ kind: SheetKind, _ presented: Bool
    ) {
        if presented {
            if activeSheet == kind {
                return // gate's own activation
            }
            if !alertPresentationBusy,
               alertMessage == nil {
                activeSheet = kind // adopt direct write
            } else {
                // Revert + queue: the flag must never
                // claim a sheet is up when it is not.
                setSheetFlag(kind, false)
                presentSheet(kind)
            }
        } else {
            cancelQueuedSheet(kind)
            if activeSheet == kind {
                activeSheet = nil
                scheduleSheetPump()
            }
        }
    }

    private func scheduleSheetPump() {
        sheetTransitionTask?.cancel()
        sheetTransitionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else {
                return
            }
            self.sheetTransitionTask = nil
            self.pumpSheetQueue()
        }
    }

    /// Presents whatever is next: scheme consent
    /// first (it expires), then a queued alert, then
    /// the next queued sheet.
    private func pumpSheetQueue() {
        guard !alertPresentationBusy,
              alertMessage == nil
        else { return }
        if sheetQueue.first?.kind == .schemeConfirm {
            presentNextQueuedSheet()
        } else if let confirm = pendingConfirm {
            // Phase 34 (#11): queued root confirm,
            // after scheme consent (which expires),
            // before queued alerts (direct user action).
            pendingConfirm = nil
            presentConfirm(confirm)
        } else if !alertQueue.isEmpty {
            isReconcilingAlert = true
            alertMessage = alertQueue.removeFirst()
            isReconcilingAlert = false
        } else {
            presentNextQueuedSheet()
        }
    }

    private func presentNextQueuedSheet() {
        guard activeSheet == nil,
              !sheetQueue.isEmpty
        else { return }
        let entry = sheetQueue.removeFirst()
        if entry.kind == .schemeConfirm,
           !schemeRequestStillValid() {
            pumpSheetQueue()
            return
        }
        activateSheet(entry.kind, prepare: entry.prepare)
    }

    func openSettings() {
        presentSheet(.settings) { [weak self] in
            // Tools may have been installed/upgraded
            // since launch; Settings must not show
            // stale versions (Phase 32 low).
            self?.mediaTools = ToolDiscovery.discover()
            self?.torrentTools =
                TorrentToolDiscovery.discover()
            self?.checkToolVersions()
        }
    }

    func openAbout() {
        presentSheet(.about)
    }

    func openShortcuts() {
        presentSheet(.shortcuts)
    }

    /// Settings -> About without the old uncancellable
    /// DispatchQueue delay: queue About, close
    /// Settings, the gate presents after dismissal.
    func presentAboutFromSettings() {
        presentSheet(.about)
        showingSettings = false
    }
    /// Phase 24: download detail sheet. The row is
    /// looked up live by id so speed/ETA keep updating
    /// while the sheet is open; segment count is
    /// snapshotted on open from the record.
    @Published var showingDetail = false {
        didSet { sheetFlagChanged(.detail, showingDetail) }
    }
    @Published private(set) var detailRowID: UUID?
    @Published private(set) var detailSegmentCount: Int?
    /// Phase 24 mirror URL (Add sheet, single regular
    /// download only; ignored for batch/media/torrent
    /// routing — the sheet says so).
    @Published var addMirrorURLString = ""
    @Published var isDropTargeted = false
    @Published var addURLString = ""
    @Published var addDestination = AppModel.defaultDestination
    @Published var addPriority = 0
    @Published var addSegments = 0 // 0 = Auto (adaptive)
    // Phase 14 scheduler: optional delayed start for
    // regular downloads (batch: same time for all).
    // Media/torrent jobs always start immediately.
    @Published var addStartLater = false
    @Published var addScheduledDate =
        Date().addingTimeInterval(3600)

    // MARK: Media (Phase 9)

    @Published var showingMediaSheet = false {
        didSet { sheetFlagChanged(.media, showingMediaSheet) }
    }
    @Published var mediaURLString = ""
    @Published var mediaFormat: MediaFormat = .bestVideo
    @Published var mediaPlaylist = false
    @Published var mediaDestination = AppModel.defaultDestination
    /// Phase 32 (integrator, MM4): true while the Media
    /// sheet draft came from the fluxora:// bridge
    /// (extension), where a website chose the URL.
    /// Such requests run with
    /// `MediaRequest.allowPrivateHost = false` (no
    /// private/LAN/loopback media hosts). A manually
    /// typed/pasted/dragged link keeps the default
    /// (local media servers stay legitimate). Cleared
    /// on successful start and when a fresh empty
    /// sheet opens; editing the URL text does not
    /// clear it (safe direction — close and reopen
    /// the sheet to type a LAN link manually).
    @Published private(set) var mediaBridgeOriginated =
        false
    @Published private(set) var mediaJobs: [MediaJob] = []
    @Published private(set) var mediaTools = MediaTools()
    @Published private(set) var mediaToolVersion: String?

    /// Cap on simultaneous yt-dlp processes.
    static let maxConcurrentMediaJobs = 2
    private var mediaDownloaders: [UUID: MediaDownloader] = [:]
    private var mediaTasks: [UUID: Task<Void, Never>] = [:]
    // Phase 32 perf: progress events coalesce to
    // ~4 Hz per job (latest event wins, flushed by
    // timer); terminal/non-progress events apply
    // immediately. Each applied event publishes the
    // jobs array once (mutate a copy, assign once).
    private var lastMediaProgressAt: [UUID: Date] = [:]
    private var pendingMediaProgress: [UUID: MediaEvent] = [:]
    private var mediaProgressFlush: [UUID: Task<Void, Never>] = [:]
    private var lastTorrentProgressAt: [UUID: Date] = [:]
    private var pendingTorrentProgress:
        [UUID: TorrentEvent] = [:]
    private var torrentProgressFlush:
        [UUID: Task<Void, Never>] = [:]
    /// Jobs whose cancel is in flight (row button
    /// disables; watchdog frees a stuck slot).
    @Published private(set) var cancellingJobIDs:
        Set<UUID> = []

    // MARK: Torrents (Phase 11)

    @Published var showingTorrentSheet = false {
        didSet { sheetFlagChanged(.torrent, showingTorrentSheet) }
    }
    /// Magnet link or .torrent file path, as typed/picked.
    /// Changing it invalidates any fetched file list /
    /// selection (Phase 15): indices belong to one
    /// specific torrent, never carry them across inputs.
    @Published var torrentInputString = "" {
        didSet {
            let old = oldValue.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            let new = torrentInputString
                .trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
            if old != new {
                clearTorrentFileSelection()
            }
        }
    }
    @Published var torrentDestination =
        AppModel.defaultDestination
    /// Seed for 30 minutes after completion (default off:
    /// seeding uses upload data and exposes the user's IP
    /// to peers — see README).
    @Published var torrentSeedAfterComplete = false
    @Published private(set) var torrentJobs: [TorrentJob] = []
    @Published private(set) var torrentTools = TorrentTools()
    @Published private(set) var torrentToolVersion: String?

    // Phase 15 file picker state (sheet only; batch add
    // always downloads all files).
    @Published private(set) var torrentFileList:
        [TorrentFileEntry] = []
    @Published private(set) var torrentSelectedFileIndices:
        Set<Int> = []
    @Published private(set) var torrentFileListLoading = false
    @Published private(set) var torrentFileListError: String?
    /// Phase 23: picker/size-cap alert shown inside the
    /// Torrent sheet (the root alert cannot present
    /// reliably over a sheet).
    @Published var torrentFileAlertMessage: String?

    /// Phase 23: a real .torrent metainfo file is
    /// kilobytes to a few MB; anything past 10 MiB is
    /// not a torrent file (or is abusive) and is
    /// rejected before aria2 ever sees it.
    static let maxTorrentFileBytes: Int64 = 10 * 1024 * 1024

    /// Size-cap verdict for a local .torrent file:
    /// nil = acceptable, else the user-facing reason.
    /// Unreadable size also rejects (the picker path
    /// just verified the file exists, so this means
    /// something is genuinely wrong).
    static func torrentFileSizeProblem(
        at url: URL
    ) -> String? {
        let size = (try? url.resourceValues(
            forKeys: [.fileSizeKey]
        ))?.fileSize
        guard let size else {
            return "Could not read the size of "
                + "\(url.lastPathComponent). "
                + "Choose a different .torrent file."
        }
        guard Int64(size) > maxTorrentFileBytes else {
            return nil
        }
        return "\(url.lastPathComponent) is "
            + ByteCountFormatter.string(
                fromByteCount: Int64(size),
                countStyle: .file
            )
            + " — too large for a .torrent file "
            + "(limit 10 MB). It was not added."
    }

    /// Torrent-sheet file picker entry point: reject
    /// oversize files with an alert before the path
    /// ever reaches the input (and thus aria2).
    func acceptPickedTorrentFile(at url: URL) {
        if let problem = Self.torrentFileSizeProblem(
            at: url
        ) {
            torrentFileAlertMessage = problem
            return
        }
        torrentInputString = url.path
    }
    /// Trimmed input the current list/selection belongs
    /// to; a selection is applied only while it matches.
    private var torrentFileListInput: String?
    private var torrentFileListTask: Task<Void, Never>?
    /// Incremented on every load/clear so a stale fetch
    /// finishing late cannot overwrite newer state.
    private var torrentFileListGeneration = 0

    /// Cap on simultaneous aria2c processes.
    static let maxConcurrentTorrentJobs = 2
    /// Seeding duration when the sheet toggle is on.
    static let torrentSeedMinutes = 30
    private var torrentDownloaders:
        [UUID: TorrentDownloader] = [:]
    private var torrentTasks: [UUID: Task<Void, Never>] = [:]

    // MARK: Discover (Phase 13)

    @Published var showingDiscoverSheet = false {
        didSet { sheetFlagChanged(.discover, showingDiscoverSheet) }
    }
    @Published var discoverQuery = ""
    @Published var discoverSource: DiscoverSource =
        .internetArchive
    @Published private(set) var discoverResults:
        [DiscoverResult] = []
    @Published private(set) var discoverSearching = false
    @Published private(set) var discoverError: String?
    /// Result id whose Archive metadata is being fetched.
    @Published private(set) var discoverResolvingID: String?
    private let discoverClient = DiscoverClient()

    /// Phase 23: a resolved Discover file awaiting the
    /// user's explicit confirmation. Selecting a result
    /// never enqueues directly any more: the file is
    /// resolved first, then filename/size/destination are
    /// shown and only the confirmation's Download button
    /// enqueues. View state lives here (no SwiftUI
    /// macros in the CLT build).
    struct DiscoverPendingDownload {
        let result: DiscoverResult
        let url: URL
        let fileName: String
        /// Nil when the source does not report a size
        /// (Gutenberg); shown as "Unknown size".
        let sizeBytes: Int64?
        /// Base folder handed to add() (auto-categorize
        /// applies inside add, as before).
        let destinationBase: URL
        /// Folder shown in the confirmation: base after
        /// the categorize decision snapshotted now, so
        /// what is shown is where add() will file it
        /// unless the setting changes in between.
        let displayDestination: URL

        var sizeText: String {
            guard let sizeBytes, sizeBytes >= 0 else {
                return "Unknown size"
            }
            return ByteCountFormatter.string(
                fromByteCount: sizeBytes, countStyle: .file
            )
        }

        /// Phase 23: extra warning past 4 GiB — a single
        /// click must not silently start a huge download.
        var isVeryLarge: Bool {
            (sizeBytes ?? 0) > 4 * 1024 * 1024 * 1024
        }

        var confirmationMessage: String {
            // Phase 32 (MM7): license is shown when the
            // source declares one; absence is unknown,
            // never implied free.
            let licenseLine: String
            if let license = result.license,
               !license.isEmpty {
                licenseLine = "License: " + license
            } else {
                licenseLine = "License unknown — check "
                    + "this item's rights before use."
            }
            var lines = [
                fileName,
                "Size: " + sizeText,
                licenseLine,
                "Save to: " + displayDestination.path,
            ]
            if isVeryLarge {
                lines.append(
                    "This file is larger than 4 GB. "
                        + "Check you have the disk space "
                        + "and data allowance before "
                        + "downloading."
                )
            }
            return lines.joined(separator: "\n")
        }
    }

    @Published private(set) var discoverPending:
        DiscoverPendingDownload?
    /// Alert presentation flags, deliberately separate
    /// from the optionals above: deriving isPresented
    /// from `discoverPending != nil` risks the binding
    /// setter clearing the pending download before the
    /// Download button's action reads it.
    @Published var showingDiscoverConfirm = false
    @Published var showingDiscoverFailure = false
    /// Phase 23: resolution failure awaiting dismissal.
    /// Carries the details-page URL so the error alert
    /// can offer "Open details page" as an explicit
    /// button — the page is never opened automatically.
    struct DiscoverFailure {
        let message: String
        let detailURL: URL
    }
    @Published private(set) var discoverFailure:
        DiscoverFailure?
    /// Incremented whenever a resolution becomes stale
    /// (sheet closed, new search, new selection) so a
    /// late metadata response cannot present a
    /// confirmation for a result the user moved on from.
    private var discoverResolveGeneration = 0
    /// Phase 32: search generation guard — a slow
    /// search must not overwrite a newer search's
    /// results (or resurrect results after close).
    private var discoverSearchGeneration = 0

    func openDiscoverSheet() {
        presentSheet(.discover) { [weak self] in
            guard let self else { return }
            self.discoverError = nil
            self.discoverPending = nil
            self.discoverFailure = nil
            self.showingDiscoverConfirm = false
            self.showingDiscoverFailure = false
        }
    }

    func closeDiscoverSheet() {
        discoverSheetCleanup()
        cancelQueuedSheet(.discover)
        showingDiscoverSheet = false
    }

    /// Esc / swipe dismissal bypassed closeDiscoverSheet
    /// entirely (audit): the sheet's onDismiss calls
    /// this so generation guards and pending state are
    /// cleaned up however the sheet went away. Query
    /// and results are kept as a draft.
    func discoverSheetDismissed() {
        discoverSheetCleanup()
    }

    private func discoverSheetCleanup() {
        discoverResolveGeneration += 1
        discoverSearchGeneration += 1
        discoverSearching = false
        discoverResolvingID = nil
        discoverPending = nil
        discoverFailure = nil
        showingDiscoverConfirm = false
        showingDiscoverFailure = false
    }

    func runDiscoverSearch() {
        let query = discoverQuery.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !query.isEmpty else {
            discoverError = DiscoverError.emptyQuery
                .errorDescription
            return
        }
        discoverSearchGeneration += 1
        let searchGeneration = discoverSearchGeneration
        discoverSearching = true
        discoverError = nil
        // A new search invalidates any pending
        // confirmation/failure and in-flight resolution
        // for the previous result set.
        discoverResolveGeneration += 1
        discoverResolvingID = nil
        discoverPending = nil
        discoverFailure = nil
        showingDiscoverConfirm = false
        showingDiscoverFailure = false
        let source = discoverSource
        Task { [weak self] in
            do {
                let results = try await self?.discoverClient
                    .search(source: source, query: query)
                guard let self,
                      self.discoverSearchGeneration
                          == searchGeneration
                else { return }
                self.discoverResults = results ?? []
                if results?.isEmpty == true {
                    self.discoverError =
                        "No results for \"\(query)\" on "
                        + source.label + "."
                }
            } catch {
                guard let self,
                      self.discoverSearchGeneration
                          == searchGeneration
                else { return }
                self.discoverResults = []
                self.discoverError =
                    (error as? LocalizedError)?
                        .errorDescription
                    ?? "Search failed: \(error)"
            }
            if self?.discoverSearchGeneration
                == searchGeneration {
                self?.discoverSearching = false
            }
        }
    }

    /// Phase 23 confirm flow: selecting a result
    /// resolves its file first (Gutenberg URLs are known
    /// up front; Archive items fetch metadata), then a
    /// confirmation shows filename, size, and
    /// destination. Nothing enqueues until
    /// confirmDiscoverDownload(). Resolution failure
    /// shows an error with an explicit "Open details
    /// page" button — the browser is never opened
    /// automatically (previous behavior).
    func downloadDiscovered(_ result: DiscoverResult) {
        guard discoverResolvingID == nil,
              discoverPending == nil
        else { return }
        discoverFailure = nil
        if let url = result.downloadURL {
            discoverPending = makeDiscoverPending(
                result: result, url: url,
                fileName: url.lastPathComponent.isEmpty
                    ? result.title
                    : url.lastPathComponent,
                sizeBytes: nil
            )
            showingDiscoverConfirm = true
            return
        }
        discoverResolvingID = result.id
        discoverResolveGeneration += 1
        let generation = discoverResolveGeneration
        Task { [weak self] in
            do {
                let picked = try await self?.discoverClient
                    .primaryArchiveFile(
                        identifier: result.id
                    )
                guard let self,
                      self.discoverResolveGeneration
                          == generation
                else { return }
                self.discoverResolvingID = nil
                guard let picked else { return }
                self.discoverPending =
                    self.makeDiscoverPending(
                        result: result, url: picked.url,
                        fileName: picked.fileName,
                        sizeBytes: picked.size
                    )
                self.showingDiscoverConfirm = true
            } catch {
                guard let self,
                      self.discoverResolveGeneration
                          == generation
                else { return }
                self.discoverResolvingID = nil
                self.discoverFailure = DiscoverFailure(
                    message: (error as? LocalizedError)?
                        .errorDescription
                        ?? "Could not resolve a file: "
                            + "\(error)",
                    detailURL: result.detailURL
                )
                self.showingDiscoverFailure = true
            }
        }
    }

    private func makeDiscoverPending(
        result: DiscoverResult, url: URL,
        fileName: String, sizeBytes: Int64?
    ) -> DiscoverPendingDownload {
        let base = settingsDefaultDestination
        return DiscoverPendingDownload(
            result: result, url: url,
            fileName: fileName, sizeBytes: sizeBytes,
            destinationBase: base,
            displayDestination: DownloadCategorizer
                .destination(
                    base: base, url: url,
                    categorize: settingsCategorize
                )
        )
    }

    /// Confirmation's Download button: enqueue through
    /// the regular queue (categorize setting applies in
    /// add(), matching the displayed destination) and
    /// close the sheet.
    func confirmDiscoverDownload() {
        guard let pending = discoverPending else { return }
        discoverPending = nil
        showingDiscoverConfirm = false
        showingDiscoverSheet = false
        add(
            urlString: pending.url.absoluteString,
            destinationDirectory: pending.destinationBase,
            priority: 0,
            segments: nil
        )
    }

    func cancelDiscoverDownload() {
        discoverPending = nil
        showingDiscoverConfirm = false
    }

    /// Explicit user action from the failure alert —
    /// the only path that opens the details page.
    func openDiscoverDetailsPage() {
        guard let failure = discoverFailure else { return }
        discoverFailure = nil
        showingDiscoverFailure = false
        NSWorkspace.shared.open(failure.detailURL)
    }

    func dismissDiscoverFailure() {
        discoverFailure = nil
        showingDiscoverFailure = false
    }

    // MARK: Settings (Phase 8, persisted in UserDefaults)

    /// Folder prefilled in the Add sheet.
    @Published var settingsDefaultDestination: URL =
        AppModel.defaultDestination
    {
        didSet {
            UserDefaults.standard.set(
                settingsDefaultDestination.path,
                forKey: Self.defaultDestinationKey
            )
            // Phase 32: do not stomp an Add-sheet
            // draft's chosen folder; a fresh Add sheet
            // picks up the new default on open.
        }
    }

    /// Queue concurrency cap (1...8). DownloadQueue takes this
    /// only at init (maxConcurrent is a let, no setter), so a
    /// change applies on next launch — the Settings sheet says
    /// so explicitly.
    @Published var settingsMaxConcurrent: Int = 3 {
        didSet {
            let clamped = min(max(settingsMaxConcurrent, 1), 8)
            if clamped != settingsMaxConcurrent {
                settingsMaxConcurrent = clamped
                return
            }
            UserDefaults.standard.set(
                settingsMaxConcurrent,
                forKey: Self.maxConcurrentKey
            )
        }
    }

    /// Global speed limit (Phase 12; regular downloads
    /// since Phase 15). Media/torrent jobs take it as a
    /// per-job cap on the next job started; regular
    /// downloads share it as one aggregate cap via
    /// `rateLimiter`, applied live to running downloads.
    @Published var settingsSpeedLimit: SpeedLimit = .off {
        didSet {
            UserDefaults.standard.set(
                settingsSpeedLimit.rawValue,
                forKey: Self.speedLimitKey
            )
            // Phase 24: the live cap is the lower of
            // this limit and any active schedule cap.
            applyBandwidthSchedule()
        }
    }

    // MARK: Bandwidth schedule (Phase 24)

    /// "Cap speed between these hours" (pure logic in
    /// FluxoraOrganize `BandwidthSchedule`: overnight
    /// windows wrap, start == end is empty, and the
    /// schedule only ever tightens the global limit).
    /// Applied live to regular downloads via
    /// `rateLimiter`; media/torrent jobs take the
    /// effective cap when they start (existing rule).
    @Published var scheduleEnabled = false {
        didSet {
            UserDefaults.standard.set(
                scheduleEnabled,
                forKey: Self.scheduleEnabledKey
            )
            applyBandwidthSchedule()
        }
    }
    @Published var scheduleStartHour = 22 {
        didSet {
            let clamped = min(max(scheduleStartHour, 0), 23)
            if clamped != scheduleStartHour {
                scheduleStartHour = clamped
                return
            }
            UserDefaults.standard.set(
                scheduleStartHour,
                forKey: Self.scheduleStartHourKey
            )
            applyBandwidthSchedule()
        }
    }
    @Published var scheduleEndHour = 6 {
        didSet {
            let clamped = min(max(scheduleEndHour, 0), 23)
            if clamped != scheduleEndHour {
                scheduleEndHour = clamped
                return
            }
            UserDefaults.standard.set(
                scheduleEndHour,
                forKey: Self.scheduleEndHourKey
            )
            applyBandwidthSchedule()
        }
    }
    @Published var scheduleCap: SpeedLimit = .kb512 {
        didSet {
            UserDefaults.standard.set(
                scheduleCap.rawValue,
                forKey: Self.scheduleCapKey
            )
            applyBandwidthSchedule()
        }
    }
    /// True while the schedule window is in effect
    /// (drives the Settings status line). Updated by
    /// applyBandwidthSchedule(), which the schedule
    /// timer re-runs every 30 s.
    @Published private(set) var scheduleCapActiveNow =
        false

    var bandwidthSchedule: BandwidthSchedule {
        BandwidthSchedule(
            enabled: scheduleEnabled,
            startHour: scheduleStartHour,
            endHour: scheduleEndHour,
            cap: scheduleCap
        )
    }

    /// Effective cap for a media/torrent job starting
    /// now (Phase 24: schedule-aware).
    var effectiveSpeedLimitBytesPerSecond: Int? {
        bandwidthSchedule
            .effectiveLimitBytesPerSecond(
                hour: Calendar.current.component(
                    .hour, from: Date()
                ),
                base: settingsSpeedLimit
            )
    }

    /// Pushes the effective cap into the shared rate
    /// limiter. Called from every relevant didSet,
    /// at launch, and on the 30 s schedule timer (so
    /// crossing a window boundary applies without any
    /// user action). Cheap and idempotent.
    func applyBandwidthSchedule() {
        let hour = Calendar.current.component(
            .hour, from: Date()
        )
        let schedule = bandwidthSchedule
        scheduleCapActiveNow = schedule
            .isCapActive(hour: hour)
        rateLimiter.setLimit(
            bytesPerSecond: schedule
                .effectiveLimitBytesPerSecond(
                    hour: hour, base: settingsSpeedLimit
                )
        )
    }

    private var scheduleTimer: Timer?

    private func startBandwidthScheduleTimer() {
        guard scheduleTimer == nil else { return }
        applyBandwidthSchedule()
        let timer = Timer(
            timeInterval: 30, repeats: true
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.applyBandwidthSchedule()
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        scheduleTimer = timer
    }

    // MARK: Tool version check (Phase 24)

    /// Stale-tool warnings from the launch probe
    /// (advisory only; see ToolVersionCheck floors).
    /// Empty when tools are current, missing (install
    /// UI covers that), or unprobeable.
    @Published private(set) var toolVersionWarnings:
        [ToolVersionWarning] = []
    /// Banner dismissal is per-launch: a stale tool
    /// is worth one reminder per session, not nagging.
    @Published var toolWarningDismissed = false
    /// First line of `ffmpeg --version` from the
    /// launch probe (Settings Tools section).
    @Published private(set) var ffmpegToolVersion:
        String?

    /// App-visible version (Phase 24: 1.11.0). The
    /// bundle version in Scripts/build-app.sh is the
    /// coordinator's to bump to match.
    static let appVersion = "1.16.0"

    /// Auto-categorization (Phase 12, default off): file
    /// downloads into Documents/Archives/Media/Images/
    /// Torrents/Other subfolders of the chosen destination.
    @Published var settingsCategorize = false {
        didSet {
            UserDefaults.standard.set(
                settingsCategorize,
                forKey: Self.categorizeKey
            )
        }
    }

    /// Completion notifications (Phase 14, default on).
    /// Authorization is requested on the first
    /// completion/failure, not at launch; if the user
    /// declines, notifications silently no-op.
    @Published var settingsNotifyOnFinish = true {
        didSet {
            UserDefaults.standard.set(
                settingsNotifyOnFinish,
                forKey: Self.notifyOnFinishKey
            )
        }
    }

    /// Archive auto-extract (Phase 15, default off):
    /// completed .zip/.tar-family downloads (and .7z/.rar
    /// when a 7z binary is installed) are extracted into a
    /// new sibling folder; the archive itself is kept.
    @Published var settingsExtractArchives = false {
        didSet {
            UserDefaults.standard.set(
                settingsExtractArchives,
                forKey: Self.extractArchivesKey
            )
        }
    }

    /// Clipboard link watch (Phase 20, default on): when
    /// a download/media/magnet link is copied while
    /// Fluxora is the active app, a banner offers to add
    /// it. Nothing ever downloads without the Add click.
    /// Turning it off clears any showing banner and syncs
    /// the pasteboard change count, so turning it back on
    /// does not banner whatever was copied meanwhile.
    @Published var clipboardWatchEnabled = true {
        didSet {
            UserDefaults.standard.set(
                clipboardWatchEnabled,
                forKey: Self.clipboardWatchKey
            )
            if !clipboardWatchEnabled {
                clipboardLink = nil
            }
            lastPasteboardChangeCount =
                NSPasteboard.general.changeCount
        }
    }

    /// Fast media downloads (Phase 20, default on):
    /// passed to MediaRequest as `fastDownload`, which
    /// the media layer implements with aria2
    /// multi-connection downloads. A speed limit
    /// disables it for that download (see Settings
    /// copy); that decision lives in the media layer,
    /// which receives both values.
    @Published var fastMediaEnabled = true {
        didSet {
            UserDefaults.standard.set(
                fastMediaEnabled,
                forKey: Self.fastMediaKey
            )
        }
    }

    // MARK: Clipboard banner (Phase 20)

    /// Link currently offered by the clipboard banner,
    /// nil when no banner shows. Set only by
    /// checkClipboard(); cleared by Add/Dismiss, by
    /// turning the watch off, or by copying something
    /// that is not a new offerable link.
    @Published private(set) var clipboardLink: String? {
        didSet {
            clipboardLinkSince = clipboardLink == nil
                ? nil : Date()
        }
    }
    private var clipboardLinkSince: Date?

    /// Phase 23: clipboard Add for an insecure
    /// (plain-http executable) link needs a second,
    /// explicit confirmation; this drives that alert.
    @Published var showingClipboardInsecureConfirm = false {
        didSet {
            if !showingClipboardInsecureConfirm {
                pumpSheetQueue()
            }
        }
    }

    /// True when the banner link is an http link to an
    /// executable-type file (FluxoraOrganize
    /// classifier): anyone on the network path could
    /// substitute the file, so the banner warns and Add
    /// asks first. Warning only — never a block.
    var clipboardLinkNeedsInsecureWarning: Bool {
        guard let clipboardLink,
              let url = URL(string: clipboardLink)
        else { return false }
        return InsecureDownloadWarning.needsWarning(url: url)
    }

    /// Host shown in the banner ("Link copied: <host>");
    /// magnets have no host.
    var clipboardLinkHost: String {
        guard let clipboardLink else { return "" }
        if let host = URL(string: clipboardLink)?.host,
           !host.isEmpty {
            return host
        }
        return "magnet link"
    }

    /// Banner detail line (Phase 22): host + path only.
    /// The query/fragment are never shown — copied links
    /// routinely carry tokens in the query, and the banner
    /// may be visible to anyone looking at the screen.
    /// Magnets show no parameters at all (xt/tr/dn hidden).
    var clipboardLinkDisplay: String {
        guard let clipboardLink else { return "" }
        guard let url = URL(string: clipboardLink),
              let host = url.host, !host.isEmpty
        else { return "magnet link" }
        var display = host
        if let port = url.port {
            display += ":\(port)"
        }
        if !url.path.isEmpty, url.path != "/" {
            display += url.path
        }
        return display
    }

    /// Phase 32: feedback when a just-added download
    /// is hidden by the current filter/search, with a
    /// Show action. Auto-expires; never blocks.
    @Published private(set) var addedFeedback: String?
    private var addedFeedbackTask: Task<Void, Never>?

    func showAddedFeedbackIfHidden(
        kind: SidebarFilter, label: String
    ) {
        // Phase 34 (#12): label is a URL path
        // component / torrent title (untrusted).
        let label = Self.displayClean(label)
        let searching = !normalizedSearch.isEmpty
        let visible: Bool
        switch sidebarFilter {
        case .all, .downloading:
            visible = true
        case .media, .torrents:
            visible = sidebarFilter == kind
                || kind == .all
        case .completed, .failed:
            visible = false
        }
        guard searching || !visible else { return }
        addedFeedback = searching
            ? "\(label) added — hidden by your search."
            : "\(label) added — hidden by the "
                + "\(sidebarFilter.label) filter."
        addedFeedbackTask?.cancel()
        addedFeedbackTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.addedFeedback = nil
        }
    }

    func showAddedDownload() {
        searchText = ""
        sidebarFilter = .all
        addedFeedback = nil
        addedFeedbackTask?.cancel()
    }

    func dismissAddedFeedback() {
        addedFeedback = nil
        addedFeedbackTask?.cancel()
    }

    @Published var showingClearCompletedConfirm = false {
        didSet {
            if !showingClearCompletedConfirm {
                pumpSheetQueue()
            }
        }
    }

    /// Phase 34 (#11): a confirm requested while a
    /// sheet/alert/another confirm is up is queued
    /// here and presented by pumpSheetQueue, instead
    /// of setting the flag directly — an unpresented
    /// flag wedged the gate (pump blocked forever).
    private enum PendingConfirm {
        case clearCompleted, clipboardInsecure
        case nonResumablePause
    }

    /// BUG-03: pausing a sequential download discards
    /// its downloaded portion; confirm first.
    @Published var showingNonResumablePauseConfirm = false {
        didSet {
            if !showingNonResumablePauseConfirm {
                pumpSheetQueue()
            }
        }
    }
    /// Download awaiting pause confirmation; nil means
    /// Pause All was requested.
    private var pendingNonResumablePauseID: UUID?
    private var pendingNonResumablePauseAll = false
    private var pendingConfirm: PendingConfirm?
    /// True while a modal AppKit panel (export save
    /// panel) is up: counts as a sheet for the gate
    /// (via alertPresentationBusy) and clipboard watch.
    private var modalPanelOpen = false

    func requestClearCompletedConfirm() {
        requestConfirm(.clearCompleted)
    }

    func requestClipboardInsecureConfirm() {
        requestConfirm(.clipboardInsecure)
    }

    private func requestConfirm(_ confirm: PendingConfirm) {
        if alertMessage == nil, !alertPresentationBusy {
            presentConfirm(confirm)
        } else {
            pendingConfirm = confirm
        }
    }

    private func presentConfirm(_ confirm: PendingConfirm) {
        switch confirm {
        case .clearCompleted:
            showingClearCompletedConfirm = true
        case .clipboardInsecure:
            showingClipboardInsecureConfirm = true
        case .nonResumablePause:
            showingNonResumablePauseConfirm = true
        }
    }

    // MARK: fluxora:// scheme requests (Phase 24)

    /// A `fluxora://add?url=…[&media=1]` request
    /// awaiting the user's explicit confirmation.
    /// FluxoraApp's onOpenURL calls
    /// `handleSchemeURL(_:)` below (chunk A contract):
    /// parse via FluxoraBridge, then this sheet is
    /// the consent step — nothing enqueues or opens
    /// another sheet until Confirm. See NOTES-C.md.
    struct PendingSchemeRequest: Identifiable {
        let id = UUID()
        /// Inner URL verbatim (http/https/magnet,
        /// already validated by the bridge parser).
        let urlString: String
        /// `media=1` hint: Confirm opens the Media
        /// sheet instead of enqueueing directly.
        let mediaHint: Bool
        let receivedAt = Date()

        var isMagnet: Bool {
            urlString.lowercased().hasPrefix("magnet:?")
        }

        /// Host + path only for display — the query
        /// routinely carries tokens and is never shown
        /// (same rule as the clipboard banner, Phase
        /// 22). Magnets show no parameters at all.
        var displayText: String {
            guard !isMagnet,
                  let url = URL(string: urlString),
                  let host = url.host, !host.isEmpty
            else { return "magnet link" }
            var display = host
            if let port = url.port {
                display += ":\(port)"
            }
            if !url.path.isEmpty, url.path != "/" {
                display += url.path
            }
            return display
        }

        var needsInsecureWarning: Bool {
            guard !isMagnet,
                  let url = URL(string: urlString)
            else { return false }
            return InsecureDownloadWarning
                .needsWarning(url: url)
        }
    }

    @Published private(set) var pendingSchemeRequest:
        PendingSchemeRequest?
    /// Id of the request actually on screen. Confirm
    /// and sheet-dismissal act only on this id, so a
    /// request arriving during the dismissal
    /// transition can never be confirmed/cancelled
    /// by the previous sheet's buttons/onDismiss.
    private var schemePresentedID: UUID?
    private var schemeExpiryTask: Task<Void, Never>?
    /// Phase 32 (audit H6): consent requests expire.
    /// A stashed link must not surface (and be
    /// confirmed) long after the click that sent it.
    static let schemeRequestLifetime: TimeInterval = 90
    /// Separate presentation flag (same reason as
    /// Discover's: a binding setter must not clear
    /// the request before Confirm reads it).
    @Published var showingSchemeConfirm = false {
        didSet { sheetFlagChanged(.schemeConfirm, showingSchemeConfirm) }
    }

    /// Entry point called by FluxoraApp's onOpenURL
    /// (chunk A contract). Parses via FluxoraBridge;
    /// an invalid link gets a generic alert that never
    /// echoes the rejected URL (bidi/spoofing), a
    /// valid one only ever opens the confirmation
    /// sheet — never auto-starts.
    func handleSchemeURL(_ url: URL) {
        guard let request = FluxoraURL.parse(url)
        else {
            alertMessage = "That Fluxora link was not "
                + "valid and was ignored."
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        presentSchemeRequest(
            urlString: request.urlString,
            mediaHint: request.mediaHint
        )
    }

    /// Stashes the request for confirmation. Phase 32
    /// (audit H6): a second request while one is
    /// pending/confirming is REJECTED with an alert,
    /// never silently swapped under the user's click
    /// (the old code overwrote pendingSchemeRequest
    /// unconditionally, so Confirm aimed at link A
    /// could enqueue link B). If another sheet is
    /// open the request queues through the sheet gate
    /// and expires after 90 s.
    func presentSchemeRequest(
        urlString: String, mediaHint: Bool
    ) {
        let trimmed = urlString.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 8192
        else { return }
        guard pendingSchemeRequest == nil else {
            alertMessage = "Another Fluxora link is "
                + "already waiting for confirmation, so "
                + "the new link was ignored. Confirm or "
                + "cancel the first one, then try again."
            return
        }
        let request = PendingSchemeRequest(
            urlString: trimmed, mediaHint: mediaHint
        )
        pendingSchemeRequest = request
        schemeExpiryTask?.cancel()
        schemeExpiryTask = Task { [weak self] in
            try? await Task.sleep(
                for: .seconds(Self.schemeRequestLifetime)
            )
            guard !Task.isCancelled, let self,
                  self.pendingSchemeRequest?.id
                      == request.id
            else { return }
            self.expireSchemeRequest()
        }
        presentPendingSchemeIfPossible()
    }

    private func schemeRequestStillValid() -> Bool {
        guard let request = pendingSchemeRequest
        else { return false }
        if Date().timeIntervalSince(request.receivedAt)
            > Self.schemeRequestLifetime {
            expireSchemeRequest()
            return false
        }
        return true
    }

    private func expireSchemeRequest() {
        let wasPresented = schemePresentedID != nil
            && schemePresentedID
                == pendingSchemeRequest?.id
        pendingSchemeRequest = nil
        schemePresentedID = nil
        schemeExpiryTask?.cancel()
        schemeExpiryTask = nil
        cancelQueuedSheet(.schemeConfirm)
        if wasPresented {
            showingSchemeConfirm = false
        }
        alertMessage = "A Fluxora link request expired "
            + "before it was confirmed and was ignored. "
            + "Send it again if you still want it."
    }

    /// Queues the consent sheet through the gate
    /// (front of queue; typed input in the open sheet
    /// is never discarded). Polled from
    /// checkClipboard (1 s) and refresh() as a
    /// backstop; the gate normally presents it on
    /// dismissal of the current sheet.
    func presentPendingSchemeIfPossible() {
        guard pendingSchemeRequest != nil,
              schemeRequestStillValid()
        else { return }
        presentSheet(.schemeConfirm, front: true) {
            [weak self] in
            self?.schemePresentedID =
                self?.pendingSchemeRequest?.id
        }
    }

    /// Confirmation sheet's Add button. Acts only on
    /// the request on screen, only within its
    /// lifetime. Regular links enqueue to the default
    /// folder through add() (which re-validates);
    /// media-hinted and magnet links queue their
    /// sheets through the gate (format choice / seed
    /// toggle stay explicit — seeding off by
    /// default).
    func confirmSchemeRequest() {
        guard let request = pendingSchemeRequest,
              schemePresentedID == request.id
        else { return }
        guard schemeRequestStillValid() else { return }
        pendingSchemeRequest = nil
        schemePresentedID = nil
        schemeExpiryTask?.cancel()
        schemeExpiryTask = nil
        if request.isMagnet {
            openTorrentSheet(prefill: request.urlString)
        } else if request.mediaHint {
            openMediaSheet(
                prefillURL: request.urlString,
                allowPrivateHost: false
            )
        } else {
            add(
                urlString: request.urlString,
                destinationDirectory:
                    settingsDefaultDestination,
                priority: 0,
                segments: nil
            )
        }
        showingSchemeConfirm = false
    }

    func cancelSchemeRequest() {
        guard pendingSchemeRequest != nil else { return }
        pendingSchemeRequest = nil
        schemePresentedID = nil
        schemeExpiryTask?.cancel()
        schemeExpiryTask = nil
        cancelQueuedSheet(.schemeConfirm)
        showingSchemeConfirm = false
    }

    /// Sheet onDismiss (Esc / swipe / programmatic).
    /// Cancels only if the dismissed sheet was still
    /// the presented request; after Confirm the
    /// presented id is already cleared, so a newer
    /// request that arrived during dismissal is
    /// untouched.
    func schemeSheetDismissed() {
        guard let presented = schemePresentedID,
              pendingSchemeRequest?.id == presented
        else { return }
        cancelSchemeRequest()
    }

    // MARK: Sidebar / search / hover (Phase 16 UI)

    /// Sidebar filter selection (view state only).
    @Published var sidebarFilter: SidebarFilter = .all
    /// Search text filtering rows by filename/title.
    @Published var searchText = ""
    /// Row currently under the pointer (hover actions).
    /// Written by .onHover; read for opacity only, so
    /// churn here never changes row identity/order.

    private var normalizedSearch: String {
        searchText.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).lowercased()
    }

    /// Query is hoisted by callers: normalizing per
    /// element made filtering O(n) string trims per
    /// body pass (Phase 32 perf).
    private func matchesSearch(
        _ text: String, query: String
    ) -> Bool {
        query.isEmpty
            || text.lowercased().contains(query)
    }

    /// Regular rows visible under the current filter +
    /// search. Media/torrent rows live in their own
    /// lists and show only in All + their filter.
    var filteredRows: [DownloadRow] {
        let query = normalizedSearch
        return rows.filter { row in
            let inFilter: Bool
            switch sidebarFilter {
            case .all:
                inFilter = true
            case .downloading:
                inFilter = row.record.state == .downloading
                    || row.record.state == .verifying
                    || row.record.state == .queued
                    || row.record.state == .paused
            case .completed:
                inFilter = row.record.state == .completed
            case .failed:
                inFilter = row.record.state == .failed
                    || row.record.state == .cancelled
            case .media, .torrents:
                inFilter = false
            }
            return inFilter
                && matchesSearch(row.record.filename, query: query)
        }
    }

    var filteredMediaJobs: [MediaJob] {
        let query = normalizedSearch
        return mediaJobs.filter {
            jobVisible(
                running: $0.isRunning,
                completed: $0.state == .completed,
                // Phase 24: interrupted jobs sit with
                // Failed (they need attention: Resume).
                failed: $0.state == .failed
                    || $0.state == .cancelled
                    || $0.state == .interrupted,
                ownFilter: .media
            ) && matchesSearch($0.title, query: query)
        }
    }

    var filteredTorrentJobs: [TorrentJob] {
        let query = normalizedSearch
        return torrentJobs.filter {
            jobVisible(
                running: $0.isRunning,
                completed: $0.state == .completed,
                failed: $0.state == .failed
                    || $0.state == .cancelled
                    || $0.state == .interrupted,
                ownFilter: .torrents
            ) && matchesSearch($0.title, query: query)
        }
    }

    /// Media/torrent jobs appear in All, their own
    /// filter, and the state filters (Downloading /
    /// Completed / Failed) matching their state — the
    /// same rule the sidebar counts use.
    private func jobVisible(
        running: Bool,
        completed: Bool,
        failed: Bool,
        ownFilter: SidebarFilter
    ) -> Bool {
        switch sidebarFilter {
        case .all:
            return true
        case .media, .torrents:
            return sidebarFilter == ownFilter
        case .downloading:
            return running
        case .completed:
            return completed
        case .failed:
            return failed
        }
    }

    /// Live counts for sidebar badges (ignore search:
    /// badges describe the library, not the query).
    /// One pass over each list; the sidebar used to
    /// call count(for:) per filter per body pass,
    /// rescanning everything six times.
    var sidebarCounts: [SidebarFilter: Int] {
        var downloading = 0, completed = 0, failed = 0
        for row in rows {
            switch row.record.state {
            case .downloading, .verifying, .queued,
                 .paused:
                downloading += 1
            case .completed:
                completed += 1
            case .failed, .cancelled:
                failed += 1
            }
        }
        for job in mediaJobs {
            if job.isRunning { downloading += 1 }
            else if job.state == .completed {
                completed += 1
            } else if job.state == .failed
                || job.state == .cancelled
                || job.state == .interrupted {
                failed += 1
            }
        }
        for job in torrentJobs {
            if job.isRunning { downloading += 1 }
            else if job.state == .completed {
                completed += 1
            } else if job.state == .failed
                || job.state == .cancelled
                || job.state == .interrupted {
                failed += 1
            }
        }
        return [
            .all: rows.count + mediaJobs.count
                + torrentJobs.count,
            .downloading: downloading,
            .completed: completed,
            .failed: failed,
            .media: mediaJobs.count,
            .torrents: torrentJobs.count,
        ]
    }

    func count(for filter: SidebarFilter) -> Int {
        sidebarCounts[filter] ?? 0
    }

    /// Active = transferring now (regular + media +
    /// torrent), same definition as the dock badge.
    var activeCount: Int {
        rows.filter {
            $0.record.state == .downloading
                || $0.record.state == .verifying
        }.count
            + mediaJobs.filter(\.isRunning).count
            + torrentJobs.filter(\.isRunning).count
    }

    var queuedCount: Int {
        rows.filter { $0.record.state == .queued }.count
    }

    // Phase 32 (audit M-PauseAll): there is no pause
    // primitive for media/torrent subprocesses in the
    // app layer (downloader APIs expose cancel only;
    // SIGSTOP-ing a process group we do not own the
    // PIDs for would be unsafe/unresumable), so the
    // control is honestly scoped to regular
    // downloads and never maps pause to cancel. A
    // seeding torrent is stopped from its own row
    // ("Stop seeding").
    var regularPausableCount: Int {
        rows.filter {
            $0.record.state == .downloading
                || $0.record.state == .verifying
                || $0.record.state == .queued
        }.count
    }

    var regularPausedCount: Int {
        rows.filter { $0.record.state == .paused }.count
    }

    var mediaTorrentRunningCount: Int {
        mediaJobs.filter(\.isRunning).count
            + torrentJobs.filter(\.isRunning).count
    }

    var canPauseDownloads: Bool {
        regularPausableCount > 0 && !databaseReadOnly
    }

    var canResumeDownloads: Bool {
        regularPausedCount > 0 && !databaseReadOnly
    }

    var pauseDownloadsHelp: String {
        if regularPausableCount == 0,
           mediaTorrentRunningCount > 0 {
            return "Media and torrent downloads cannot "
                + "be paused — cancel them from their "
                + "rows (a seeding torrent has Stop "
                + "seeding there)."
        }
        return "Pause regular downloads. Media and "
            + "torrent downloads keep running; cancel "
            + "them from their rows."
    }

    var resumeDownloadsHelp: String {
        regularPausedCount == 0
            ? "No paused regular downloads to resume."
            : "Resume paused regular downloads."
    }

    /// Combined regular-download speed (media/torrent
    /// speeds are display strings, not summed — same
    /// rule as the menu-bar item).
    var combinedSpeedBytesPerSecond: Double {
        rows.compactMap(\.speedBytesPerSecond)
            .reduce(0, +)
    }

    private static let speedLimitKey =
        "fluxora.speedLimitBytesPerSecond"
    private static let categorizeKey =
        "fluxora.autoCategorize"
    private static let notifyOnFinishKey =
        "fluxora.notifyOnFinish"
    private static let extractArchivesKey =
        "fluxora.extractArchivesAfterDownload"
    private static let defaultDestinationKey =
        "fluxora.defaultDestinationPath"
    private static let maxConcurrentKey =
        "fluxora.maxConcurrentDownloads"
    private static let clipboardWatchKey =
        "fluxora.clipboardWatchEnabled"
    private static let fastMediaKey =
        "fluxora.fastMediaEnabled"
    private static let scheduleEnabledKey =
        "fluxora.bandwidthScheduleEnabled"
    private static let scheduleStartHourKey =
        "fluxora.bandwidthScheduleStartHour"
    private static let scheduleEndHourKey =
        "fluxora.bandwidthScheduleEndHour"
    private static let scheduleCapKey =
        "fluxora.bandwidthScheduleCapBytesPerSecond"

    /// Per-download speed samples across polls (Phase 8).
    private struct SpeedSample {
        var bytes: Int64
        var date: Date
        var speed: Double
    }
    private var speedSamples: [UUID: SpeedSample] = [:]

    /// Phase 34 (#13): refresh query runs off the
    /// main actor; overlapping requests coalesce
    /// into one rerun so a mutation's refresh()
    /// always observes post-mutation state.
    private var refreshInFlight = false
    private var refreshPending = false
    /// Terminal progress queried once per record per
    /// session (failed/cancelled bytes used to zero
    /// on relaunch); pruned to live ids each apply.
    private var terminalBytesCache: [UUID: Int64] = [:]

    private struct RefreshFailure: Error, Sendable {
        let message: String
    }

    private struct RefreshSnapshot: Sendable {
        let records: [DownloadRecord]
        let progress: [UUID: Int64]
    }

    // Phase 14 notification bookkeeping. Keys are
    // "<kind>-<uuid>-<completed|failed>" so a download
    // that fails and later completes notifies for both,
    // but never twice for the same outcome. Regular
    // downloads are seeded silently on the first refresh
    // so pre-existing terminal records (finished in an
    // earlier session or via the CLI) do not notify.
    private var notifiedKeys: Set<String> = []
    // Phase 23 notification coalescing: timestamps of
    // completion notifications delivered individually
    // in the current burst window, plus the count of
    // completions suppressed into a pending summary.
    private var recentCompletionNotifyTimes: [Date] = []
    private var coalescedCompletionCount = 0
    private var coalesceFlushTask: Task<Void, Never>?
    private var didSeedNotifiedKeys = false

    // Phase 15 archive auto-extract bookkeeping, same
    // seeding rule as notifications: terminal records
    // already present at the first refresh are marked
    // seen silently, so downloads finished in an earlier
    // session (or via the CLI) never extract. A record is
    // marked seen at its completion transition whether or
    // not the setting was on then, so turning the setting
    // on later does not retro-extract old downloads.
    private var extractionSeenKeys: Set<String> = []
    /// Phase 34: regular-download terminal quarantine
    /// runs once per (record, terminal state). The
    /// poll loop re-sees terminal rows every 500 ms;
    /// without this it re-walked the destination
    /// folder forever (and failed/cancelled rows were
    /// never quarantined at all).
    private var terminalQuarantineKeys: Set<String> = []
    /// Output folders reserved by extractions still
    /// running, so two archives with the same base name
    /// finishing together cannot plan the same folder.
    private var extractionReservedPaths: Set<String> = []
    /// Phase 34 (E2): old-7z refusal alerted once
    /// per session, not per archive.
    private var sevenZipOldAlerted = false
    /// Phase 34 (E5): quarantine-cap alerted once
    /// per session, not per job.
    private var quarantineCapAlerted = false
    /// Phase 22 (M10): at most 2 extractors run at once;
    /// further completions queue here (FIFO) instead of
    /// spawning unbounded ditto/tar/7z processes.
    static let maxConcurrentExtractions = 2
    private var extractionRunningCount = 0
    private var extractionQueue:
        [(plan: ArchiveExtractionPlan, key: String)] = []
    /// willTerminate observer terminating extractors.
    private var terminationObserver: NSObjectProtocol?
    /// BUG-06: queue storage-error alert observer.
    private var queueStorageObserver: NSObjectProtocol?
    nonisolated static let queueStorageErrorNotification =
        Notification.Name("FluxoraQueueStorageError")
    /// Phase 24: willTerminate observer saving jobs.
    private var jobsTerminationObserver:
        NSObjectProtocol?

    /// Phase 22 (M4): database ownership. The lock is
    /// retained for the app's lifetime (flock is held
    /// until release/deinit). When another Fluxora
    /// process (CLI `run`/`download`, a second app copy)
    /// already owns the database, this instance is
    /// read-only: it shows the list but runs no queue,
    /// no crash recovery, and no regular-download
    /// mutations. Media/torrent jobs do not use the
    /// database and still work.
    private let databaseLock: DatabaseLock?
    @Published private(set) var databaseReadOnly = false
    /// BUG-08: why this instance is read-only; names a
    /// storage problem when locking failed on the
    /// filesystem instead of blaming another process.
    private let databaseReadOnlyMessage: String
    /// BUG-08: short form for batch skip reasons.
    private let databaseReadOnlyReason: String
    static let databaseLockedMessage =
        "Another Fluxora process is using the download "
        + "database, so this window is read-only: "
        + "downloads will not start, resume, or change "
        + "here. Quit the other Fluxora (app or CLI) "
        + "and relaunch to take over. Media and torrent "
        + "downloads still work."

    // Phase 15 menu-bar status item. Installed lazily on
    // the first refresh (never in init: AppModel is
    // created as a @StateObject before NSApp has finished
    // launching, and NSStatusBar wants a running app).
    private let statusItemController =
        StatusItemController()
    private let notificationPresenter =
        NotificationPresenter()

    /// Shared global speed limiter for regular downloads
    /// (Phase 15): one instance injected into the engine,
    /// so the Settings cap applies to the aggregate rate
    /// of all concurrent regular downloads. Updated live
    /// in `settingsSpeedLimit`'s didSet.
    private let rateLimiter: RateLimiter
    private let store: DownloadStore?
    private let engine: ResumableDownloadEngine?
    private let queue: DownloadQueue?
    private var pollTask: Task<Void, Never>?
    /// Phase 32 (L1): mirror warnings already alerted
    /// this session (id + warning text), so refresh()
    /// surfaces each pending insecure mirror once,
    /// before it can run, without re-alerting per poll.
    private var mirrorWarningsAlerted: Set<String> = []
    /// One mirror-warning lookup at a time: refresh()
    /// polls far faster than the actor round-trip needs
    /// to run, and the next poll picks up anything the
    /// in-flight lookup missed.
    private var mirrorWarningLookupInFlight = false

    // Phase 20 clipboard watch state. The timer runs
    // for the app's lifetime (AppModel is never
    // released); checkClipboard() itself gates on the
    // toggle and on NSApp.isActive, and only reads
    // pasteboard contents after changeCount moves.
    private var clipboardTimer: Timer?
    /// Last pasteboard changeCount seen. Seeded in
    /// init so a link copied before launch does not
    /// banner; deliberately NOT advanced while Fluxora
    /// is inactive, so copying a link in the browser
    /// and switching to Fluxora does offer it.
    private var lastPasteboardChangeCount = 0
    /// Normalized keys (see clipboardKey) of links the
    /// user already added or dismissed from the banner
    /// this session; they are never offered again.
    private var handledClipboardLinks: Set<String> = []

    /// Phase 34 (#15): AppModel normally lives for
    /// the app's lifetime, but timers/observers must
    /// not outlive it if it is ever recreated —
    /// run-loop timers retain themselves and would
    /// fire no-op closures forever.
    deinit {
        pollTask?.cancel()
        sheetTransitionTask?.cancel()
        schemeExpiryTask?.cancel()
        addedFeedbackTask?.cancel()
        coalesceFlushTask?.cancel()
        for task in mediaProgressFlush.values {
            task.cancel()
        }
        for task in torrentProgressFlush.values {
            task.cancel()
        }
        // Timers/observers: AppModel lives for the
        // app lifetime; nonisolated deinit cannot
        // touch MainActor-isolated Timer/observer
        // properties under Swift 6.
    }

    init() {
        // Load settings before creating the queue: maxConcurrent
        // is init-only on DownloadQueue. Assignments in init do
        // not fire didSet, so nothing is re-persisted here.
        let defaults = UserDefaults.standard
        if let path = defaults.string(
            forKey: Self.defaultDestinationKey
        ), !path.isEmpty {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            self.settingsDefaultDestination = url
            self.addDestination = url
        }
        let savedMax = defaults.integer(
            forKey: Self.maxConcurrentKey
        )
        let maxConcurrent = savedMax == 0
            ? 3 : min(max(savedMax, 1), 8)
        self.settingsMaxConcurrent = maxConcurrent
        let speedLimit = SpeedLimit.fromPersisted(
            defaults.integer(forKey: Self.speedLimitKey)
        )
        self.settingsSpeedLimit = speedLimit
        // Phase 24 bandwidth schedule (assignments in
        // init do not fire didSet). Hours default to
        // the 22 -> 6 overnight window; cap defaults
        // to 512 KB/s. Disabled unless turned on.
        self.scheduleEnabled = defaults.bool(
            forKey: Self.scheduleEnabledKey
        )
        let savedStart = defaults.object(
            forKey: Self.scheduleStartHourKey
        ) as? Int
        self.scheduleStartHour = min(
            max(savedStart ?? 22, 0), 23
        )
        let savedEnd = defaults.object(
            forKey: Self.scheduleEndHourKey
        ) as? Int
        self.scheduleEndHour = min(
            max(savedEnd ?? 6, 0), 23
        )
        let savedCap = defaults.object(
            forKey: Self.scheduleCapKey
        ) as? Int
        self.scheduleCap = savedCap.map(
            SpeedLimit.fromPersisted
        ) ?? .kb512
        // Initial limiter state already respects an
        // active schedule window (launch inside it
        // must not start uncapped).
        let initialSchedule = BandwidthSchedule(
            enabled: defaults.bool(
                forKey: Self.scheduleEnabledKey
            ),
            startHour: min(max(savedStart ?? 22, 0), 23),
            endHour: min(max(savedEnd ?? 6, 0), 23),
            cap: savedCap.map(
                SpeedLimit.fromPersisted
            ) ?? .kb512
        )
        let rateLimiter = RateLimiter(
            bytesPerSecond: initialSchedule
                .effectiveLimitBytesPerSecond(
                    hour: Calendar.current.component(
                        .hour, from: Date()
                    ),
                    base: speedLimit
                )
        )
        self.rateLimiter = rateLimiter
        self.settingsCategorize = defaults.bool(
            forKey: Self.categorizeKey
        )
        // Default on: bool(forKey:) cannot distinguish
        // "never set" from "set to false".
        self.settingsNotifyOnFinish =
            defaults.object(forKey: Self.notifyOnFinishKey)
                as? Bool ?? true
        self.settingsExtractArchives = defaults.bool(
            forKey: Self.extractArchivesKey
        )
        // Both Phase 20 toggles default on: same
        // object(forKey:) pattern as notify-on-finish.
        self.clipboardWatchEnabled =
            defaults.object(forKey: Self.clipboardWatchKey)
                as? Bool ?? true
        self.fastMediaEnabled =
            defaults.object(forKey: Self.fastMediaKey)
                as? Bool ?? true
        // Seed before start(): only copies made after
        // launch can banner. Reading changeCount does
        // not read pasteboard contents.
        self.lastPasteboardChangeCount =
            NSPasteboard.general.changeCount
        // Phase 22 (M4): claim database ownership BEFORE
        // opening the store, so a second owner never runs
        // recovery/queue against the first owner's rows.
        let databaseURL = DownloadStore.defaultURL()
        let lock = DatabaseLock(databaseURL: databaseURL)
        // BUG-08: held-by-other and filesystem failure
        // both mean read-only (M4, fail-closed), but
        // the alert must name the real cause.
        let ownsDatabase: Bool
        switch lock.acquireOutcome() {
        case .acquired:
            ownsDatabase = true
            self.databaseReadOnlyMessage =
                Self.databaseLockedMessage
            self.databaseReadOnlyReason =
                "database in use by another Fluxora "
                + "process (read-only)"
        case .heldByOther:
            ownsDatabase = false
            self.databaseReadOnlyMessage =
                Self.databaseLockedMessage
            self.databaseReadOnlyReason =
                "database in use by another Fluxora "
                + "process (read-only)"
        case .filesystemError(let detail):
            ownsDatabase = false
            self.databaseReadOnlyMessage =
                "Fluxora could not lock its download "
                + "database (\(detail)), so this window "
                + "is read-only: downloads will not "
                + "start, resume, or change here. Check "
                + "the storage problem and relaunch. "
                + "Media and torrent downloads still work."
            self.databaseReadOnlyReason =
                "database could not be locked "
                + "(storage problem, read-only)"
        }
        self.databaseLock = lock
        self.databaseReadOnly = !ownsDatabase
        do {
            // Same default database as the CLI:
            // ~/Library/Application Support/Fluxora/fluxora.sqlite3
            // (the store creates the directory).
            let store = try DownloadStore(url: databaseURL)
            let engine = ResumableDownloadEngine(
                store: store,
                rateLimiter: rateLimiter,
                probeCache: ProbeCache()
            )
            self.store = store
            self.engine = engine
            self.queue = DownloadQueue(
                engine: engine,
                maxConcurrent: maxConcurrent
            )
        } catch {
            self.store = nil
            self.engine = nil
            self.queue = nil
            self.alertMessage =
                "Could not open the download database: \(error)"
        }
        if databaseReadOnly, store != nil {
            alertMessage = databaseReadOnlyMessage
        }
        // Phase 22 (M10): extractors must not outlive the
        // app. Registered once; the closure captures no
        // model state, only the process registry.
        terminationObserver = NotificationCenter.default
            .addObserver(
                forName: NSApplication
                    .willTerminateNotification,
                object: nil, queue: .main
            ) { _ in
                ExtractionProcessRegistry.shared
                    .terminateAll()
            }
        self.mediaTools = ToolDiscovery.discover()
        self.torrentTools = TorrentToolDiscovery.discover()
        // Phase 24: restore persisted media/torrent
        // jobs (running-at-quit returns interrupted;
        // nothing auto-starts, seeding never restored).
        restorePersistedJobs()
        // Phase 24: save jobs on quit as well as on
        // every change, so a job started and quit
        // within one run-loop turn still persists.
        // Synchronous on the main queue: willTerminate
        // does not wait for async work.
        jobsTerminationObserver = NotificationCenter
            .default.addObserver(
                forName: NSApplication
                    .willTerminateNotification,
                object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.savePersistedJobs()
                }
            }
        // Phase 32: the welcome sheet starts presented
        // (flag initial value, no didSet in init), so
        // seed the gate; a launch alert queues behind
        // it instead of fighting the sheet.
        if showingWelcome {
            activeSheet = .welcome
            if let message = alertMessage {
                alertQueue.append(message)
                alertMessage = nil
            }
        }
        // Quit confirmation + notification-click
        // navigation hooks (delegate/presenter are
        // outside the model; see FluxoraApp.swift).
        FluxoraAppDelegate.activeDownloadCount = {
            [weak self] in
            self?.activeCount ?? 0
        }
        notificationPresenter.onOpen = { [weak self] in
            self?.openMainWindow()
        }
        start()
    }

    // MARK: Lifecycle

    private func start() {
        // Phase 15: install the menu-bar status item
        // shortly after launch (init is too early for
        // NSStatusBar), even if the store failed to open
        // and the queue/poll below never start.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self else { return }
            self.statusItemController
                .installIfNeeded(model: self)
        }
        // Phase 20: clipboard watch runs even if the
        // store failed to open (media/torrent adds from
        // the banner do not need the queue).
        startClipboardWatch()
        // Phase 24: bandwidth-schedule boundary timer
        // and the launch tool-version probe; both run
        // regardless of database state.
        startBandwidthScheduleTimer()
        checkToolVersions()
        if let queue, !databaseReadOnly {
            // BUG-06: surface queue storage failures instead
            // of a silently stalled queue.
            if queueStorageObserver == nil {
                queueStorageObserver = NotificationCenter.default
                    .addObserver(
                        forName: Self.queueStorageErrorNotification,
                        object: nil, queue: .main
                    ) { [weak self] notification in
                        let reason = notification.object as? String
                            ?? "unknown storage error"
                        Task { @MainActor [weak self] in
                            self?.presentAlert(
                                "Download queue storage error: "
                                    + "\(reason). Queued downloads "
                                    + "will retry automatically."
                            )
                        }
                    }
            }
            Task { [weak self] in
                await queue.setEventHandler { event in
                    guard case .storageError(let reason) = event
                    else { return }
                    NotificationCenter.default.post(
                        name: AppModel.queueStorageErrorNotification,
                        object: reason
                    )
                }
                do {
                    // Crash-interrupted downloads requeue; user-paused
                    // ones stay paused (Phase 6 semantics).
                    _ = try await queue.recoverAndRequeue()
                } catch {
                    self?.alertMessage =
                        "Crash recovery failed: \(error)"
                }
                await queue.start()
                self?.refresh()
            }
            // Phase 32 (L16): sweep orphaned partials
            // once at launch, owner instance only.
            // The helper deletes only Fluxora-owned
            // hidden `.fluxora-partial-` regular files
            // (lstat, symlinks never followed) that no
            // store record references and that are
            // over 7 days old, top level of each known
            // download directory — resumable progress
            // and young/in-flight partials are kept.
            if let engine, let store {
                let destinations = Set(
                    ((try? store.allDownloads()) ?? [])
                        .map(\.destinationDirectory)
                ).union([settingsDefaultDestination.path])
                Task.detached(priority: .utility) {
                    for path in destinations {
                        _ = try? engine
                            .sweepOrphanPartials(
                                in: URL(
                                    fileURLWithPath: path,
                                    isDirectory: true
                                )
                            )
                    }
                }
            }
        }
        // Polling runs even read-only (Phase 22 M4): the
        // list stays live while the owning process works.
        // No store = nothing to poll.
        guard store != nil else { return }
        refresh()
        pollTask = Task { [weak self] in
            var idleTicks = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard let self else { return }
                // No-op after the first install attempt.
                self.statusItemController
                    .installIfNeeded(model: self)
                // Phase 25 idle optimization: with
                // nothing active/queued and Fluxora
                // not the active app, refresh only
                // every 4th tick (2 s) instead of
                // 500 ms. Any activity (or the app
                // becoming active) restores 500 ms
                // on the next tick.
                let busy = self.activeCount > 0
                    || self.queuedCount > 0
                    || !self.mediaJobs.filter(\.isRunning)
                        .isEmpty
                    || !self.torrentJobs.filter(\.isRunning)
                        .isEmpty
                // Phase 32: idle refresh is 2 s even
                // in the foreground (was 500 ms
                // whenever the app was active); any
                // activity restores 500 ms next tick.
                // Scheme/clipboard checks run on their
                // own 1 s timer regardless.
                if busy {
                    idleTicks = 0
                    self.refresh()
                } else {
                    idleTicks += 1
                    if idleTicks % 4 == 0 {
                        self.refresh()
                    }
                }
            }
        }
    }

    private static func rowsVisuallyEqual(
        _ a: [DownloadRow], _ b: [DownloadRow]
    ) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            if x.id != y.id
                || x.record.state != y.record.state
                || x.record.filename != y.record.filename
                || x.downloadedBytes != y.downloadedBytes
                || x.record.totalBytes != y.record.totalBytes
                || x.record.errorDescription
                    != y.record.errorDescription
                || x.record.priority != y.record.priority
                || x.record.finalPath != y.record.finalPath
                || x.record.url != y.record.url
                || x.record.finalURL != y.record.finalURL
                || x.record.destinationDirectory
                    != y.record.destinationDirectory
                || x.record.queueEligibleAt
                    != y.record.queueEligibleAt
                || x.record.nextRetryAt
                    != y.record.nextRetryAt
                || x.record.retryCount
                    != y.record.retryCount
                || x.record.segmentsUsed
                    != y.record.segmentsUsed
                || x.isConnecting != y.isConnecting
                || x.isScheduleDue != y.isScheduleDue
                || Int64((x.speedBytesPerSecond ?? -1024)
                    / 1024)
                    != Int64((y.speedBytesPerSecond ?? -1024)
                        / 1024)
                || Int64(x.etaSeconds ?? -1)
                    != Int64(y.etaSeconds ?? -1) {
                return false
            }
        }
        return true
    }

    /// Reloads rows from the store. Phase 34 (#13):
    /// the SQLite work (allDownloads + per-active
    /// recordedProgress; no batch API in the store)
    /// runs detached — the store is lock-serialized —
    /// and only row building/publishing happens on
    /// the main actor. Requests during a flight
    /// coalesce into one rerun, so a refresh() after
    /// a mutation always observes post-mutation
    /// state (callers reading `rows` immediately see
    /// the previous rows until apply, next poll at
    /// latest).
    func refresh() {
        guard let store else { return }
        if refreshInFlight {
            refreshPending = true
            return
        }
        refreshInFlight = true
        let cachedTerminalIDs = Set(terminalBytesCache.keys)
        Task { [weak self] in
            let result: Result<RefreshSnapshot, RefreshFailure> =
                await Task.detached(priority: .utility) {
                    do {
                        let records = try store.allDownloads()
                        var progress: [UUID: Int64] = [:]
                        for record in records {
                            switch record.state {
                            case .queued, .downloading,
                                 .paused, .verifying:
                                progress[record.id] = try store
                                    .recordedProgress(
                                        downloadID: record.id
                                    )
                            case .failed, .cancelled:
                                if !cachedTerminalIDs
                                    .contains(record.id) {
                                    progress[record.id] =
                                        try store
                                            .recordedProgress(
                                                downloadID:
                                                    record.id
                                            )
                                }
                            case .completed:
                                if record.totalBytes == nil,
                                   !cachedTerminalIDs
                                       .contains(record.id) {
                                    progress[record.id] =
                                        try store
                                            .recordedProgress(
                                                downloadID:
                                                    record.id
                                            )
                                }
                            }
                        }
                        return .success(RefreshSnapshot(
                            records: records,
                            progress: progress
                        ))
                    } catch {
                        return .failure(RefreshFailure(message: "\(error)"))
                    }
                }.value
            self?.applyRefresh(result)
        }
    }

    private func applyRefresh(
        _ result: Result<RefreshSnapshot, RefreshFailure>
    ) {
        refreshInFlight = false
        defer {
            if refreshPending {
                refreshPending = false
                refresh()
            }
        }
        switch result {
        case .failure(let failure):
            let message = failure.message
            // Once per outage, not every poll.
            if !refreshErrorAlerted {
                refreshErrorAlerted = true
                presentAlert("Could not read "
                    + "downloads: " + message)
            }
        case .success(let snapshot):
            let records = snapshot.records
            // Stable order (newest first) so rows do
            // not jump while progress updates rewrite
            // `updatedAt`.
            let sorted = records.sorted {
                $0.createdAt > $1.createdAt
            }
            let now = Date()
            var seen: Set<UUID> = []
            let previousBytes = Dictionary(
                uniqueKeysWithValues: rows.map {
                    ($0.id, $0.downloadedBytes)
                }
            )
            let newRows = sorted.map { record in
                let recorded: Int64
                switch record.state {
                case .completed:
                    recorded = record.totalBytes
                        ?? snapshot.progress[record.id]
                        ?? terminalBytesCache[record.id]
                        ?? previousBytes[record.id] ?? 0
                case .failed, .cancelled:
                    recorded = snapshot.progress[record.id]
                        ?? terminalBytesCache[record.id]
                        ?? previousBytes[record.id] ?? 0
                case .queued, .downloading, .paused,
                     .verifying:
                    recorded = snapshot.progress[record.id]
                        ?? previousBytes[record.id] ?? 0
                }
                let downloaded = record.state == .completed
                    ? (record.totalBytes ?? recorded)
                    : recorded
                var row = DownloadRow(
                    record: record,
                    downloadedBytes: downloaded
                )
                row.isConnecting = record.state == .queued
                    && downloaded == 0
                    && now.timeIntervalSince(record.createdAt)
                        < 30
                    && (record.queueEligibleAt.map {
                        $0 <= now
                    } ?? true)
                row.isScheduleDue = record.queueEligibleAt
                    .map { $0 <= now } ?? false
                if record.state == .downloading {
                    seen.insert(record.id)
                    if let prev = speedSamples[record.id] {
                        let dt = now.timeIntervalSince(prev.date)
                        let delta = downloaded - prev.bytes
                        if dt > 0, delta >= 0 {
                            let instant = Double(delta) / dt
                            // EMA smoothing (alpha 0.4).
                            let smoothed = prev.speed > 0
                                ? 0.4 * instant + 0.6 * prev.speed
                                : instant
                            speedSamples[record.id] = SpeedSample(
                                bytes: downloaded,
                                date: now,
                                speed: smoothed
                            )
                            // Phase 22 (M7): never surface
                            // a non-finite/absurd speed/ETA.
                            if smoothed.isFinite, smoothed > 0,
                               smoothed <= 1_000_000_000_000 {
                                row.speedBytesPerSecond = smoothed
                                if let total = record.totalBytes,
                                   total > downloaded {
                                    let eta = Double(
                                        total - downloaded
                                    ) / smoothed
                                    if eta.isFinite, eta >= 0,
                                       eta <= 604_800 {
                                        row.etaSeconds = eta
                                    }
                                }
                            }
                        }
                    } else {
                        speedSamples[record.id] = SpeedSample(
                            bytes: downloaded, date: now, speed: 0
                        )
                    }
                }
                return row
            }
            // Terminal bytes cache: update outside the
            // map closure, prune to live ids.
            for row in newRows
            where row.record.state == .failed
                || row.record.state == .cancelled
                || (row.record.state == .completed
                    && row.record.totalBytes == nil) {
                terminalBytesCache[row.id] =
                    row.downloadedBytes
            }
            terminalBytesCache = terminalBytesCache.filter {
                entry in records.contains { $0.id == entry.key }
            }
            // Phase 29: publish only on visible change.
            if !Self.rowsVisuallyEqual(rows, newRows) {
                rows = newRows
            }
            speedSamples = speedSamples.filter {
                seen.contains($0.key)
            }
            refreshErrorAlerted = false
            surfacePendingMirrorWarnings(records)
            notifyRegularTransitions()
            updateDockBadge()
            presentPendingSchemeIfPossible()
        }
    }

    /// Phase 32 (L1, integrator): surface B's
    /// `DownloadQueue.pendingMirrorWarning(for:)` —
    /// a pending mirror that downgrades https->http
    /// or fetches an executable type over http.
    /// Checked on every refresh for non-terminal
    /// records (the mirror is registered at enqueue,
    /// so this warns long before it could run; the
    /// user can cancel/remove instead), alerted once
    /// per record+warning per session through the
    /// coalescing alert queue (queues behind sheets).
    private func surfacePendingMirrorWarnings(
        _ records: [DownloadRecord]
    ) {
        guard let queue,
              !mirrorWarningLookupInFlight
        else { return }
        let liveIDs = Set(records.map { $0.id.uuidString })
        mirrorWarningsAlerted = mirrorWarningsAlerted
            .filter { key in
                liveIDs.contains(
                    String(key.prefix(36))
                )
            }
        let candidates: [(id: UUID, filename: String)] =
            records.compactMap { record in
                guard record.state != .completed,
                      record.state != .cancelled
                else { return nil }
                return (id: record.id,
                        filename: record.filename)
            }
        guard !candidates.isEmpty else { return }
        // DownloadQueue is an actor, so the warning
        // lookup must be awaited, never called
        // synchronously from refresh(). This Task
        // inherits AppModel's MainActor isolation, so
        // the dedup set and alert assignment below stay
        // on the main actor after each await.
        mirrorWarningLookupInFlight = true
        Task { [weak self] in
            defer {
                self?.mirrorWarningLookupInFlight = false
            }
            for candidate in candidates {
                guard let warning = await queue
                    .pendingMirrorWarning(
                        for: candidate.id
                    )
                else { continue }
                guard let self else { return }
                let key = candidate.id.uuidString
                    + "|" + warning
                guard !mirrorWarningsAlerted
                    .contains(key)
                else { continue }
                mirrorWarningsAlerted.insert(key)
                alertMessage = "Mirror warning for "
                    + Self.displayClean(candidate.filename)
                    + ": " + warning
                    + " The mirror is only used if the "
                    + "primary download fails; cancel or "
                    + "remove this download if that is not "
                    + "acceptable."
            }
        }
    }

    /// Dock badge = active (downloading/verifying) count.
    /// Complements the Phase 14 completion notifications.
    /// Phase 15: also drives the menu-bar status item, so
    /// every existing caller (500 ms poll via refresh,
    /// media/torrent start and terminal events) keeps
    /// both in step.
    private func updateDockBadge() {
        let active = rows.filter {
            $0.record.state == .downloading
                || $0.record.state == .verifying
        }.count + mediaJobs.filter(\.isRunning).count
            + torrentJobs.filter(\.isRunning).count
        // Phase 34 (#14): assign only on change.
        let badge = active > 0 ? String(active) : nil
        if NSApp.dockTile.badgeLabel != badge {
            NSApp.dockTile.badgeLabel = badge
        }
        updateStatusItem(activeCount: active)
    }

    /// Menu-bar mini mode (Phase 15): download icon plus
    /// active count and, when regular downloads report
    /// one, their combined speed. Media/torrent speeds
    /// are display strings from yt-dlp/aria2, not numbers,
    /// so they are not summed in.
    private func updateStatusItem(activeCount: Int) {
        statusItemController.installIfNeeded(model: self)
        let speed = rows.compactMap(
            \.speedBytesPerSecond
        ).reduce(0, +)
        let speedText = speed.isFinite && speed > 0
            ? ByteCountFormatter.string(
                fromByteCount: Int64(
                    min(speed, 1_000_000_000_000)
                ),
                countStyle: .file
            ) + "/s"
            : nil
        statusItemController.update(
            activeCount: activeCount,
            speedText: speedText,
            activeLines: statusMenuActiveLines
        )
    }

    /// Phase 24: per-download lines for the menu-bar
    /// menu (top 5 active, regular + media + torrent).
    /// Titles are truncated; no URLs (query tokens).
    var statusMenuActiveLines: [String] {
        var lines: [String] = []
        for row in rows where row.record.state
            == .downloading
            || row.record.state == .verifying {
            var line = Self.displayClean(row.record.filename)
            if let fraction = row.fractionComplete {
                line += " — "
                    + "\(Int((fraction * 100).rounded()))%"
            }
            if let speed = row.speedBytesPerSecond,
               speed.isFinite, speed > 0 {
                line += " · " + ByteCountFormatter
                    .string(
                        fromByteCount: Int64(
                            min(speed, 1_000_000_000_000)
                        ),
                        countStyle: .file
                    ) + "/s"
            }
            lines.append(line)
        }
        for job in mediaJobs where job.isRunning {
            var line = Self.displayClean(job.title)
            if let percent = job.percent {
                line += " — \(Int(percent.rounded()))%"
            }
            lines.append(line)
        }
        for job in torrentJobs where job.isRunning {
            var line = Self.displayClean(job.title)
            if let percent = job.percent {
                line += " — \(Int(percent.rounded()))%"
            }
            lines.append(line)
        }
        return lines.prefix(5).map {
            $0.count <= 56
                ? $0 : String($0.prefix(55)) + "…"
        }
    }

    /// Brings the main window forward from the status
    /// item menu, recreating it if it was closed.
    func openMainWindow() {
        NSApp.activate()
        // The main window is the titled, non-sheet window;
        // sheets and panels are excluded. A closed
        // SwiftUI WindowGroup window usually still exists
        // in NSApp.windows and can be re-ordered front.
        let window = NSApp.windows.first {
            $0.isVisible && $0.sheetParent == nil
                && $0.styleMask.contains(.titled)
                && !($0 is NSPanel)
        } ?? NSApp.windows.first {
            $0.sheetParent == nil
                && $0.styleMask.contains(.titled)
                && !($0 is NSPanel)
        }
        if let window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.makeKeyAndOrderFront(nil)
            return
        }
        // Phase 34 (#15): SwiftUI openWindow action
        // captured by ContentView.onAppear — works
        // unbundled (`swift run`) too, where the
        // bundle reopen below is a no-op.
        if let open = FluxoraAppDelegate.openMainWindow {
            open()
            return
        }
        // No window object left at all: reopening the app
        // bundle sends the reopen event SwiftUI uses to
        // recreate the WindowGroup scene (same as clicking
        // the Dock icon).
        if Bundle.main.bundleURL.pathExtension == "app" {
            NSWorkspace.shared.open(Bundle.main.bundleURL)
        }
    }

    /// Opens the Add sheet, optionally prefilled
    /// (drag-and-drop). Media page links route to the
    /// Media sheet, magnets/.torrent to Torrent.
    /// Phase 32 draft rule (all sheets): a plain open
    /// preserves an existing draft exactly; a prefill
    /// replaces the link and resets per-link fields;
    /// a successful submit clears the link. Fresh
    /// sheets take the current default destination.
    func openAddSheet(prefillURL: String? = nil) {
        if let prefillURL,
           (try? TorrentSource.parse(prefillURL)) != nil {
            openTorrentSheet(prefill: prefillURL)
            return
        }
        if let prefillURL,
           let url = URL(string: prefillURL),
           MediaLinkDetector.isMediaPage(url) {
            openMediaSheet(prefillURL: prefillURL)
            return
        }
        presentSheet(.add) { [weak self] in
            guard let self else { return }
            self.addSheetError = nil
            if let prefillURL {
                self.addURLString = prefillURL
                // Never carry a stale mirror/schedule
                // into a new link.
                self.addMirrorURLString = ""
                self.addDestination =
                    self.settingsDefaultDestination
                self.addStartLater = false
                self.addScheduledDate =
                    Date().addingTimeInterval(3600)
            } else if self.addURLString
                .trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty {
                self.addDestination =
                    self.settingsDefaultDestination
            }
        }
    }

    /// Inline Add-sheet error (Phase 32): failed
    /// starts keep the sheet open with the reason in
    /// the sheet instead of dismissing + root alert.
    @Published var addSheetError: String?
    @Published var mediaSheetError: String?
    @Published var torrentSheetError: String?

    // MARK: Clipboard watch (Phase 20)

    /// 1 s pasteboard poll. changeCount is compared
    /// first, so pasteboard contents are read only
    /// after an actual copy, and only while Fluxora is
    /// the active app (checkClipboard gates on both).
    /// .common run-loop mode so the banner can still
    /// appear while a menu is being tracked.
    private func startClipboardWatch() {
        guard clipboardTimer == nil else { return }
        let timer = Timer(
            timeInterval: 1, repeats: true
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.checkClipboard()
            }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        clipboardTimer = timer
    }

    /// True while any sheet/alert is up: a link copied
    /// then (typically to paste into that sheet) is
    /// consumed silently, never bannered afterwards.
    /// Phase 32: ALL ten sheets (About/Welcome were
    /// missing — audit H5) plus every alert that can
    /// be up. The gate's activeSheet is the sheet
    /// truth; flags are kept in the check so a
    /// just-raised flag counts immediately.
    private var anySheetOpen: Bool {
        activeSheet != nil
            || showingAddSheet || showingMediaSheet
            || showingTorrentSheet
            || showingDiscoverSheet || showingSettings
            || showingShortcuts || showingDetail
            || showingAbout || showingWelcome
            || showingSchemeConfirm
            || showingClearCompletedConfirm
            || showingClipboardInsecureConfirm
            || showingNonResumablePauseConfirm
            || modalPanelOpen
            || showingBatchInsecureConfirm
            || showingDiscoverConfirm
            || showingDiscoverFailure
            || torrentFileAlertMessage != nil
            || alertMessage != nil
    }

    private func checkClipboard() {
        // Phase 24: a scheme request stashed behind
        // another sheet presents once it closes.
        presentPendingSchemeIfPossible()
        // Phase 32: a showing banner goes stale the
        // moment the clipboard moves on — even while
        // a sheet is open or Fluxora inactive (the
        // old code only cleared it on the active,
        // no-sheet path, so it could offer a link
        // copied long ago). changeCount comparison
        // does not read pasteboard contents.
        if clipboardLink != nil,
           NSPasteboard.general.changeCount
               != lastPasteboardChangeCount {
            clipboardLink = nil
        }
        if let since = clipboardLinkSince,
           Date().timeIntervalSince(since) > 120 {
            clipboardLink = nil
            clipboardLinkSince = nil
        }
        // Inactive: do not even look, and do not advance
        // lastPasteboardChangeCount — the copy is
        // evaluated when Fluxora becomes active again,
        // which is the copy-in-browser flow this exists
        // for.
        guard NSApp.isActive else { return }
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount
            != lastPasteboardChangeCount else { return }
        // Consume the change whatever happens next, so
        // the same clipboard is never re-evaluated (and
        // a copy made while the watch is off or a sheet
        // is open does not banner later).
        lastPasteboardChangeCount = pasteboard.changeCount
        guard clipboardWatchEnabled, !anySheetOpen else {
            return
        }
        // Phase 22: never read concealed/transient
        // pasteboard content (password managers mark
        // secrets org.nspasteboard.ConcealedType;
        // TransientType is not meant to be recorded).
        // Any showing banner is stale once the clipboard
        // moves on, concealed or not.
        let pasteboardTypes = pasteboard.types ?? []
        if pasteboardTypes.contains(
            NSPasteboard.PasteboardType(
                "org.nspasteboard.ConcealedType"
            )
        ) || pasteboardTypes.contains(
            NSPasteboard.PasteboardType(
                "org.nspasteboard.TransientType"
            )
        ) {
            clipboardLink = nil
            return
        }
        guard let text = pasteboard.string(forType: .string),
              // Phase 22: cap input before link extraction
              // so a huge copy cannot stall the 1 s poll.
              text.utf8.count <= 65_536,
              let link = LinkExtractor
                .extractLinks(from: text).first
        else {
            // Clipboard moved on to non-link content:
            // any showing offer is stale.
            clipboardLink = nil
            return
        }
        let key = Self.clipboardKey(for: link.value)
        guard !handledClipboardLinks.contains(key),
              !isAlreadyTracked(key)
        else {
            clipboardLink = nil
            return
        }
        clipboardLink = link.value
    }

    /// Banner Add: remember as handled, clear, and
    /// route through the same single-link path as the
    /// Add sheet — magnet/torrent-file links open the
    /// Torrent sheet, media pages the Media sheet (both
    /// still need their own confirmation), regular
    /// links enqueue to the default folder. This click
    /// is the only consent; the watch itself never
    /// downloads.
    func addClipboardLink() {
        guard clipboardLink != nil else { return }
        // Phase 23: insecure http executable — warn and
        // confirm first. The banner/link stay put until
        // the user decides; Cancel keeps the offer.
        if clipboardLinkNeedsInsecureWarning {
            // Phase 34 (#11): through the gate — a
            // direct flag set behind a sheet/alert
            // wedged presentation.
            requestClipboardInsecureConfirm()
            return
        }
        performAddClipboardLink()
    }

    /// Confirmation alert's Add button for an insecure
    /// clipboard link.
    func confirmAddClipboardLink() {
        showingClipboardInsecureConfirm = false
        performAddClipboardLink()
    }

    private func performAddClipboardLink() {
        guard let link = clipboardLink else { return }
        handledClipboardLinks.insert(
            Self.clipboardKey(for: link)
        )
        clipboardLink = nil
        add(
            urlString: link,
            destinationDirectory: settingsDefaultDestination,
            priority: 0,
            segments: addSegments == 0 ? nil : addSegments
        )
    }

    /// Banner Dismiss: remember as handled so the same
    /// link is not offered again this session.
    func dismissClipboardLink() {
        guard let link = clipboardLink else { return }
        handledClipboardLinks.insert(
            Self.clipboardKey(for: link)
        )
        clipboardLink = nil
    }

    /// True when a normalized link key matches an
    /// existing regular row, media job, or torrent job
    /// (any state: re-offering a completed download is
    /// noise; the user can still paste it manually).
    private func isAlreadyTracked(_ key: String) -> Bool {
        rows.contains {
            Self.clipboardKey(for: $0.record.url) == key
                || $0.record.finalURL.map {
                    Self.clipboardKey(for: $0) == key
                } ?? false
        } || mediaJobs.contains {
            Self.clipboardKey(for: $0.urlString) == key
        } || torrentJobs.contains {
            Self.clipboardKey(
                for: $0.source.aria2Argument
            ) == key
        }
    }

    /// Comparison key mirroring LinkExtractor's dedupe
    /// rules (that key is private to FluxoraOrganize):
    /// web links by scheme/host lowercased plus port,
    /// path and query verbatim (fragment dropped);
    /// magnets by their xt value lowercased, so the
    /// same torrent with a different display name or
    /// trackers still matches.
    private static func clipboardKey(
        for value: String
    ) -> String {
        let trimmed = value.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if trimmed.lowercased().hasPrefix("magnet:?") {
            for parameter in trimmed
                .dropFirst("magnet:?".count)
                .split(separator: "&") {
                let pair = parameter.split(
                    separator: "=", maxSplits: 1
                )
                if pair.count == 2,
                   pair[0].lowercased() == "xt" {
                    return "magnet:"
                        + pair[1].lowercased()
                }
            }
            return "magnet:" + trimmed.lowercased()
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme,
              let host = url.host
        else { return trimmed }
        var key = "web:" + scheme.lowercased()
            + "://" + host.lowercased()
        if let port = url.port {
            key += ":\(port)"
        }
        key += url.path
        if let query = url.query {
            key += "?" + query
        }
        return key
    }

    // MARK: Drag and drop (Phase 8)

    /// Phase 34 (#15): every dropped provider is
    /// loaded, in order — the old code took the
    /// first URL/text provider and silently dropped
    /// the rest. One link routes as before; several
    /// open the Add sheet as a batch. Dropped
    /// .torrent files cannot batch (the batch path
    /// extracts links from text): the first opens
    /// the Torrent sheet and the rest are reported,
    /// never silently ignored.
    func handleDrop(providers: [NSItemProvider]) -> Bool {
        let loadable = providers.filter {
            $0.canLoadObject(ofClass: URL.self)
                || $0.canLoadObject(ofClass: NSString.self)
        }
        guard !loadable.isEmpty else { return false }
        Task { [weak self] in
            var strings: [String] = []
            for provider in loadable {
                if provider.canLoadObject(ofClass: URL.self),
                   let url = await Self.loadURL(provider) {
                    strings.append(url.absoluteString)
                } else if let text = await Self.loadText(
                    provider
                ) {
                    strings.append(text)
                }
            }
            self?.acceptDroppedStrings(strings)
        }
        return true
    }

    private static func loadURL(
        _ provider: NSItemProvider
    ) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) {
                url, _ in
                continuation.resume(returning: url)
            }
        }
    }

    private static func loadText(
        _ provider: NSItemProvider
    ) async -> String? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(
                ofClass: NSString.self
            ) { text, _ in
                continuation.resume(
                    returning: (text as? NSString)
                        .map(String.init)
                )
            }
        }
    }

    private func acceptDroppedStrings(_ strings: [String]) {
        guard !strings.isEmpty else { return }
        if strings.count == 1 {
            // Single text may still hold several links
            // (batch) or one token; URL strings are
            // single links. acceptDroppedText handles
            // both shapes except file URLs.
            if let url = URL(string: strings[0]),
               url.isFileURL {
                acceptDropped(urlString: strings[0])
            } else {
                acceptDroppedText(strings[0])
            }
            return
        }
        var torrentFiles: [String] = []
        var links: [String] = []
        for string in strings {
            if let url = URL(string: string),
               url.isFileURL,
               url.pathExtension.lowercased() == "torrent" {
                torrentFiles.append(url.path)
            } else if let url = URL(string: string),
                      url.isFileURL {
                // Non-torrent local file: not a link.
                continue
            } else {
                links.append(string)
            }
        }
        if !links.isEmpty {
            acceptDroppedText(
                links.joined(separator: "\n")
            )
        } else if let first = torrentFiles.first {
            openTorrentSheet(prefill: first)
        }
        let unadded = links.isEmpty
            ? torrentFiles.count - 1
            : torrentFiles.count
        if unadded > 0 {
            presentAlert("\(unadded) dropped .torrent "
                + "file(s) were not added — add them "
                + "one at a time from the Torrent sheet.")
        }
    }

    private func acceptDroppedText(_ text: String) {
        // Phase 14: several links dropped at once open
        // the Add sheet as a batch instead of taking
        // only the first.
        if LinkExtractor.extractLinks(from: text).count > 1 {
            presentSheet(.add) { [weak self] in
                guard let self else { return }
                self.addSheetError = nil
                self.addURLString = text
                self.addMirrorURLString = ""
                self.addDestination =
                    self.settingsDefaultDestination
                self.addStartLater = false
                self.addScheduledDate =
                    Date().addingTimeInterval(3600)
            }
            return
        }
        // First whitespace-separated token that validates as a
        // magnet link or a download URL wins (same rules as
        // the Add sheet: http/https, host, no embedded
        // credentials).
        for token in text.split(
            whereSeparator: { $0.isWhitespace }
        ) {
            let candidate = String(token)
            if (try? MagnetLinkParser.parse(candidate)) != nil
                || (try? SequentialDownloadEngine.validate(
                    urlString: candidate
                )) != nil {
                acceptDropped(urlString: candidate)
                return
            }
        }
        alertMessage = "Dropped text contains no valid "
            + "http(s) download URL or magnet link."
    }

    private func acceptDropped(urlString: String) {
        // Magnet link or dropped .torrent file (file URL).
        if (try? MagnetLinkParser.parse(urlString)) != nil {
            openTorrentSheet(prefill: urlString)
            return
        }
        if let url = URL(string: urlString), url.isFileURL,
           url.pathExtension.lowercased() == "torrent" {
            openTorrentSheet(prefill: url.path)
            return
        }
        do {
            _ = try SequentialDownloadEngine.validate(
                urlString: urlString
            )
        } catch {
            alertMessage = "\(error)"
            return
        }
        openAddSheet(prefillURL: urlString)
    }

    // MARK: Actions

    /// Adds one link, routing magnets/torrent-file
    /// links to the Torrent sheet and media pages to
    /// the Media sheet (destination preserved across
    /// routing — Phase 32; it used to reset to the
    /// default folder). Returns true when the add or
    /// routing went ahead; false on a validation/
    /// state failure, reported inline in the Add
    /// sheet when it is open (sheet stays open) and
    /// as a queued alert otherwise. `categorize: nil`
    /// uses the setting; Retry passes false because
    /// the record's destination is already categorized
    /// (no Documents/Documents).
    @discardableResult
    func add(
        urlString: String,
        destinationDirectory: URL,
        priority: Int,
        segments: Int?,
        scheduledStartAt: Date? = nil,
        mirrorURLString: String? = nil,
        categorize: Bool? = nil,
        expectedSHA256: String? = nil
    ) -> Bool {
        func fail(_ message: String) -> Bool {
            if showingAddSheet {
                addSheetError = message
            } else {
                alertMessage = message
            }
            return false
        }
        let trimmedInput = urlString.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        // BUG-02: a checksummed request (manual Retry of a
        // stored record) was by construction a regular
        // download; never divert it to the media/torrent
        // sheets, which have no checksum verification.
        if expectedSHA256 == nil,
           MagnetLinkParser.looksLikeMagnetLink(trimmedInput) {
            do {
                _ = try MagnetLinkParser.parse(trimmedInput)
            } catch {
                return fail("\(error)")
            }
            openTorrentSheet(
                prefill: trimmedInput,
                destination: destinationDirectory
            )
            showingAddSheet = false
            return true
        }
        let url: URL
        do {
            url = try SequentialDownloadEngine.validate(
                urlString: trimmedInput
            )
        } catch {
            return fail("\(error)")
        }
        if expectedSHA256 == nil,
           TorrentFileLinkDetector.isTorrentFileLink(url) {
            openTorrentSheet(
                prefill: url.absoluteString,
                destination: destinationDirectory
            )
            showingAddSheet = false
            return true
        }
        if expectedSHA256 == nil,
           MediaLinkDetector.isMediaPage(url) {
            openMediaSheet(
                prefillURL: url.absoluteString,
                destination: destinationDirectory
            )
            showingAddSheet = false
            return true
        }
        // Phase 34 (#9): media/torrent routing above
        // is DB-independent; only queueing a regular
        // download needs the database (and read-only
        // queueing is not allowed, Phase 22 M4).
        guard let queue else {
            return fail(
                "The download database is unavailable, "
                    + "so regular downloads cannot start."
            )
        }
        guard !databaseReadOnly else {
            return fail(databaseReadOnlyMessage)
        }
        let effectiveDestination = DownloadCategorizer
            .destination(
                base: destinationDirectory, url: url,
                categorize: categorize ?? settingsCategorize
            )
        var mirrorURL: URL?
        if let mirrorURLString,
           !mirrorURLString.trimmingCharacters(
               in: .whitespacesAndNewlines
           ).isEmpty {
            do {
                mirrorURL = try SequentialDownloadEngine
                    .validate(
                        urlString: mirrorURLString
                            .trimmingCharacters(
                                in: .whitespacesAndNewlines
                            )
                    )
            } catch {
                return fail("Mirror URL: \(error)")
            }
            if mirrorURL == url {
                return fail(
                    "Mirror URL is the same as the "
                        + "download URL."
                )
            }
        }
        addSheetError = nil
        ensureDirectory(effectiveDestination)
        Task { [weak self] in
            do {
                _ = try await queue.enqueue(
                    url: url,
                    toDirectory: effectiveDestination,
                    segments: segments,
                    expectedSHA256: expectedSHA256,
                    priority: priority,
                    scheduledStartAt: scheduledStartAt,
                    mirrorURL: mirrorURL
                )
                // Phase 34 (#15): banner only once the
                // enqueue actually succeeded.
                self?.showAddedFeedbackIfHidden(
                    kind: .downloading,
                    label: url.lastPathComponent.isEmpty
                        ? (url.host ?? "Download")
                        : url.lastPathComponent
                )
            } catch {
                self?.alertMessage = "\(error)"
            }
            self?.refresh()
        }
        return true
    }

    // MARK: Batch add (Phase 14)

    /// Links currently in the Add sheet text, deduplicated.
    var addSheetLinks: [ExtractedLink] {
        LinkExtractor.extractLinks(from: addURLString)
    }

    /// True when the Add sheet holds a batch: more than
    /// one link, or one link embedded in other text. A
    /// single exact link keeps the Phase 9/11 behavior
    /// (media/magnet links route to their sheets).
    var addSheetIsBatch: Bool {
        let links = addSheetLinks
        if links.count > 1 { return true }
        guard links.count == 1 else { return false }
        let trimmed = addURLString.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return trimmed != links[0].value
    }

    /// Phase 23: how many links in the Add sheet are
    /// insecure http executables (classifier in
    /// FluxoraOrganize). Drives the sheet's warning
    /// banner (single + batch) and the batch
    /// confirmation count. Magnets never count.
    var addSheetInsecureCount: Int {
        addSheetLinks.filter { link in
            guard link.kind == .web,
                  let url = URL(string: link.value)
            else { return false }
            return InsecureDownloadWarning
                .needsWarning(url: url)
        }.count
    }

    /// Phase 23 batch confirmation state. The batch is
    /// snapshotted at submit so editing the sheet text
    /// while the alert is up cannot change what was
    /// confirmed.
    @Published var showingBatchInsecureConfirm = false
    @Published private(set) var batchInsecureCount = 0
    private struct PendingBatchAdd {
        let links: [ExtractedLink]
        let destination: URL
        let priority: Int
        let segments: Int?
        let scheduledStartAt: Date?
        let categorize: Bool
    }
    private var pendingBatchAdd: PendingBatchAdd?

    /// Add-sheet submit. Single link: exactly the old
    /// path (plus the optional schedule for regular
    /// downloads). Batch: every link is started through
    /// the same paths single add uses — regular links
    /// queue (categorize/priority/segments/schedule
    /// apply), media pages start media jobs with the
    /// default format, magnets and torrent-file links
    /// start torrent jobs (no seeding) — and a summary
    /// alert reports added/skipped with reasons.
    /// Returns true when the submit went ahead (the
    /// sheet dismisses); false when a Phase 23 batch
    /// insecure-link confirmation is showing instead
    /// (the sheet stays open behind the alert).
    @discardableResult
    func submitAddSheet() -> Bool {
        // Phase 24: explicit user action — the one
        // moment DNS pre-warm is allowed (see
        // prewarmAddSheetLinks).
        prewarmAddSheetLinks()
        let scheduledStartAt = addStartLater
            ? addScheduledDate : nil
        guard addSheetIsBatch else {
            // Single link: Add itself is the consent
            // (Phase 23 confirms only clipboard + batch).
            // Phase 32: a failed start keeps the sheet
            // open with addSheetError inline; success
            // clears the link so reopening cannot
            // re-add it by accident.
            let started = add(
                urlString: addURLString,
                destinationDirectory: addDestination,
                priority: addPriority,
                segments: addSegments == 0 ? nil : addSegments,
                scheduledStartAt: scheduledStartAt,
                mirrorURLString: addMirrorURLString
            )
            if started {
                addURLString = ""
                addMirrorURLString = ""
            }
            return started
        }
        let links = addSheetLinks
        let destination = addDestination
        let priority = addPriority
        let segments: Int? = addSegments == 0 ? nil : addSegments
        // Snapshot categorize BEFORE the async task
        // (Phase 15 bug: batch read settingsCategorize
        // inside the task, so its filing could differ
        // from single add / the sheet preview).
        let categorize = settingsCategorize
        // Phase 23: a batch containing insecure http
        // executables asks once, listing the count,
        // before anything starts. Snapshot the batch so
        // the confirmation applies to exactly what was
        // submitted.
        let insecureCount = addSheetInsecureCount
        if insecureCount > 0 {
            pendingBatchAdd = PendingBatchAdd(
                links: links, destination: destination,
                priority: priority, segments: segments,
                scheduledStartAt: scheduledStartAt,
                categorize: categorize
            )
            batchInsecureCount = insecureCount
            showingBatchInsecureConfirm = true
            return false
        }
        performBatchAdd(
            links: links, destination: destination,
            priority: priority, segments: segments,
            scheduledStartAt: scheduledStartAt,
            categorize: categorize
        )
        addURLString = ""
        addMirrorURLString = ""
        return true
    }

    /// Batch confirmation alert's Add button: run the
    /// snapshotted batch and dismiss the sheet.
    func confirmBatchAdd() {
        showingBatchInsecureConfirm = false
        guard let pending = pendingBatchAdd else { return }
        pendingBatchAdd = nil
        showingAddSheet = false
        addURLString = ""
        addMirrorURLString = ""
        performBatchAdd(
            links: pending.links,
            destination: pending.destination,
            priority: pending.priority,
            segments: pending.segments,
            scheduledStartAt: pending.scheduledStartAt,
            categorize: pending.categorize
        )
    }

    func cancelBatchAdd() {
        showingBatchInsecureConfirm = false
        pendingBatchAdd = nil
    }

    private func performBatchAdd(
        links: [ExtractedLink], destination: URL,
        priority: Int, segments: Int?,
        scheduledStartAt: Date?, categorize: Bool
    ) {
        // Tools may have been installed since launch;
        // the single-link sheets re-discover on open.
        mediaTools = ToolDiscovery.discover()
        torrentTools = TorrentToolDiscovery.discover()
        Task { [weak self] in
            guard let self else { return }
            var regular = 0
            var media = 0
            var torrents = 0
            var skipped: [String] = []
            for link in links {
                switch link.kind {
                case .magnet:
                    do {
                        let source = try TorrentSource
                            .parse(link.value)
                        if let reason = self.startTorrent(
                            source: source,
                            destinationBase: destination,
                            seedMinutes: 0,
                            categorize: categorize
                        ) {
                            skipped.append(
                                Self.skipLine(link, reason)
                            )
                        } else {
                            torrents += 1
                        }
                    } catch {
                        skipped.append(
                            Self.skipLine(link, "\(error)")
                        )
                    }
                case .web:
                    let url: URL
                    do {
                        url = try SequentialDownloadEngine
                            .validate(urlString: link.value)
                    } catch {
                        skipped.append(
                            Self.skipLine(link, "\(error)")
                        )
                        continue
                    }
                    if TorrentFileLinkDetector
                        .isTorrentFileLink(url) {
                        do {
                            let source = try TorrentSource
                                .parse(url.absoluteString)
                            if let reason = self
                                .startTorrent(
                                    source: source,
                                    destinationBase:
                                        destination,
                                    seedMinutes: 0,
                                    categorize: categorize
                                ) {
                                skipped.append(
                                    Self.skipLine(
                                        link, reason
                                    )
                                )
                            } else {
                                torrents += 1
                            }
                        } catch {
                            skipped.append(
                                Self.skipLine(
                                    link, "\(error)"
                                )
                            )
                        }
                    } else if MediaLinkDetector
                        .isMediaPage(url) {
                        if let reason = self.startMedia(
                            url: url,
                            destinationBase: destination,
                            format: .bestVideo,
                            playlist: false,
                            categorize: categorize
                        ) {
                            skipped.append(
                                Self.skipLine(link, reason)
                            )
                        } else {
                            media += 1
                        }
                    } else if self.databaseReadOnly {
                        skipped.append(Self.skipLine(
                            link,
                            self.databaseReadOnlyReason
                        ))
                    } else if let queue = self.queue {
                        let effective = DownloadCategorizer
                            .destination(
                                base: destination, url: url,
                                categorize: categorize
                            )
                        self.ensureDirectory(effective)
                        do {
                            _ = try await queue.enqueue(
                                url: url,
                                toDirectory: effective,
                                segments: segments,
                                priority: priority,
                                scheduledStartAt:
                                    scheduledStartAt
                            )
                            regular += 1
                        } catch {
                            skipped.append(
                                Self.skipLine(
                                    link, "\(error)"
                                )
                            )
                        }
                    } else {
                        skipped.append(Self.skipLine(
                            link,
                            "download database unavailable"
                        ))
                    }
                }
            }
            self.refresh()
            self.alertMessage = Self.batchSummary(
                regular: regular, media: media,
                torrents: torrents, skipped: skipped,
                scheduledStartAt: scheduledStartAt
            )
        }
    }

    private static func skipLine(
        _ link: ExtractedLink, _ reason: String
    ) -> String {
        // Phase 34 (#12): host+path only — the batch
        // summary alert leaked query tokens.
        let value = displayRedactedURL(link.value)
        let shown = value.count > 60
            ? String(value.prefix(60)) + "…"
            : value
        return "\(shown) — \(reason)"
    }

    private static func batchSummary(
        regular: Int, media: Int, torrents: Int,
        skipped: [String], scheduledStartAt: Date?
    ) -> String {
        let added = regular + media + torrents
        var lines: [String] = []
        if added == 0 {
            lines.append("No downloads added.")
        } else {
            var breakdown: [String] = []
            if regular > 0 {
                breakdown.append("\(regular) regular")
            }
            if media > 0 {
                breakdown.append("\(media) media")
            }
            if torrents > 0 {
                breakdown.append(
                    torrents == 1
                        ? "1 torrent" : "\(torrents) torrents"
                )
            }
            lines.append(
                "Added \(added) download"
                    + (added == 1 ? "" : "s")
                    + " (" + breakdown.joined(separator: ", ")
                    + ")."
            )
        }
        if let scheduledStartAt, regular > 0 {
            let when = scheduledStartAt.formatted(
                date: .abbreviated, time: .shortened
            )
            lines.append(
                "Regular downloads are scheduled for "
                    + "\(when)."
                    + (media + torrents > 0
                        ? " Media and torrent downloads "
                            + "start immediately."
                        : "")
            )
        }
        if !skipped.isEmpty {
            lines.append(
                "Skipped \(skipped.count):\n"
                    + skipped.prefix(5)
                        .joined(separator: "\n")
                    + (skipped.count > 5
                        ? "\n…and \(skipped.count - 5) more"
                        : "")
            )
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Completion notifications (Phase 14)

    /// Regular-download transitions, detected in refresh()
    /// polling. The first refresh seeds silently (both
    /// notifications and Phase 15 archive extraction, so
    /// downloads finished before this launch do neither).
    private func notifyRegularTransitions() {
        // Phase 34: cancelled rows are terminal too —
        // their partial files are untrusted content
        // and must be quarantined (Pass 1), even
        // though they never notify or extract.
        let terminal = rows.filter {
            $0.record.state == .completed
                || $0.record.state == .failed
                || $0.record.state == .cancelled
        }
        guard didSeedNotifiedKeys else {
            for row in terminal {
                notifiedKeys.insert(Self.notifyKey(
                    kind: "download", id: row.record.id,
                    completed: row.record.state == .completed
                ))
                extractionSeenKeys.insert(Self.notifyKey(
                    kind: "download", id: row.record.id,
                    completed: row.record.state == .completed
                ))
                terminalQuarantineKeys.insert(
                    Self.terminalQuarantineKey(row.record)
                )
            }
            didSeedNotifiedKeys = true
            return
        }
        for row in terminal {
            let completed = row.record.state == .completed
            let key = Self.notifyKey(
                kind: "download", id: row.record.id,
                completed: completed
            )
            // Decide notification synchronously (dedupe
            // must not wait for the async quarantine
            // walk, or the next poll re-decides), but
            // deliver it from the quarantine completion
            // so the banner never races ahead of the
            // marks. Extraction likewise runs after
            // quarantine; it consumes its own seen-key
            // and is independent of the notify setting.
            let shouldNotify =
                row.record.state != .cancelled
                && notifiedKeys.insert(key).inserted
            let destination = URL(
                fileURLWithPath: row.record
                    .destinationDirectory,
                isDirectory: true
            )
            let finalPath = row.record.finalPath.flatMap {
                Self.containedToolPath($0, in: destination)
            }
            let notifyTitle = row.record.filename
            let notifyBody = completed
                ? "Completed"
                : "Failed"
                    + (row.record.errorDescription.map {
                        ": \($0)"
                    } ?? "")
            let deliver: @MainActor @Sendable () -> Void = {
                [weak self] in
                guard let self else { return }
                if completed, let finalPath {
                    self.extractArchiveIfEnabled(
                        fileURL: URL(
                            fileURLWithPath: finalPath
                        ),
                        in: destination,
                        key: key
                    )
                }
                if shouldNotify {
                    self.notify(
                        title: notifyTitle,
                        body: notifyBody,
                        identifier: key,
                        isCompletion: completed
                    )
                }
            }
            if terminalQuarantineKeys.insert(
                Self.terminalQuarantineKey(row.record)
            ).inserted {
                // Every terminal state, filePath or not:
                // walk the destination for files this
                // download created/touched (creation-or-
                // mtime filter), primary marked always.
                // A read-only instance does not mark
                // another owner's downloads (same rule
                // as extraction, Phase 22 M4).
                if databaseReadOnly {
                    deliver()
                } else {
                    quarantineDownloadedFiles(
                        in: destination,
                        since: row.record.createdAt,
                        primary: finalPath,
                        completion: deliver
                    )
                }
            } else if shouldNotify || completed {
                // Quarantine already ran for this state
                // (e.g. failed, then the same record
                // completed after a retry is a different
                // key and takes the branch above; this
                // covers notify/extract decisions that
                // arrive after quarantine finished).
                deliver()
            }
        }
    }

    private static func terminalQuarantineKey(
        _ record: DownloadRecord
    ) -> String {
        "download-\(record.id.uuidString.lowercased())"
            + "-\(record.state)"
    }

    // MARK: Archive auto-extract (Phase 15)

    /// Extracts a just-completed file when the setting is
    /// on and the file is an archive. Shared by regular
    /// downloads (transition detection above) and
    /// media/torrent jobs (terminal events; jobs exist
    /// only in-session, so no seeding is needed there).
    /// Non-archives, .7z/.rar without a 7z binary, and a
    /// missing/directory path all skip silently. The
    /// download itself is never marked failed by anything
    /// that happens here.
    /// Phase 34: `directory` is the job's destination
    /// and containment is re-checked here, at the
    /// point of use — previously the regular path
    /// passed record.finalPath unchecked, so a
    /// finalPath outside the destination (corrupt/
    /// hostile store row) would be extracted from
    /// wherever it pointed.
    private func extractArchiveIfEnabled(
        fileURL: URL, in directory: URL, key: String
    ) {
        // Consume the key first, whatever happens below:
        // one extraction decision per completion, made
        // with the setting as it stands right now.
        guard extractionSeenKeys.insert(key).inserted
        else { return }
        // Phase 22 (M4): a read-only instance must not
        // extract regular downloads the owning process
        // completed (it extracts its own); media/torrent
        // jobs are this instance's own and still extract.
        if databaseReadOnly, key.hasPrefix("download-") {
            return
        }
        guard settingsExtractArchives else { return }
        guard Self.containedToolPath(
            fileURL.path, in: directory
        ) != nil else { return }
        let filename = fileURL.lastPathComponent
        guard ArchiveExtractor.isArchive(filename: filename)
        else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: fileURL.path, isDirectory: &isDirectory
        ), !isDirectory.boolValue else { return }
        let parent = fileURL.deletingLastPathComponent()
        var existing = Set(
            (try? FileManager.default.contentsOfDirectory(
                atPath: parent.path
            )) ?? []
        )
        // Folders reserved by extractions still running
        // count as taken even before they appear in a
        // directory listing race.
        for reserved in extractionReservedPaths
        where URL(fileURLWithPath: reserved)
            .deletingLastPathComponent().path == parent.path {
            existing.insert(
                URL(fileURLWithPath: reserved)
                    .lastPathComponent
            )
        }
        let sevenZip = Self.discoverSevenZip()
        guard let plan = ArchiveExtractor.plan(
            archiveURL: fileURL,
            existingNames: existing,
            sevenZipPath: sevenZip?.path,
            sevenZipBanner: sevenZip?.banner
        ) else {
            // Phase 34 (E2): a .7z/.rar refused only
            // because the installed 7z is older than
            // 25.00 (CVE-2025-11001) must not skip
            // silently like a missing 7z does.
            if ArchiveExtractor.kind(
                forFilename: filename
            ) == .sevenZip,
               let sevenZip,
               !ArchiveExtractor.isSevenZipBannerSupported(
                   sevenZip.banner
               ),
               !sevenZipOldAlerted {
                sevenZipOldAlerted = true
                presentAlert(
                    "Fluxora did not extract "
                        + Self.displayClean(filename)
                        + ": the installed 7z is older "
                        + "than 25.00 (CVE-2025-11001). "
                        + "Update it with: "
                        + "brew upgrade sevenzip"
                )
            }
            return
        }
        extractionReservedPaths.insert(
            plan.outputDirectory.path
        )
        // Phase 22 (M10): queue beyond the concurrency
        // cap instead of spawning unbounded extractors.
        extractionQueue.append((plan: plan, key: key))
        pumpExtractionQueue()
    }

    private func pumpExtractionQueue() {
        while extractionRunningCount
                < Self.maxConcurrentExtractions,
              !extractionQueue.isEmpty {
            let next = extractionQueue.removeFirst()
            extractionRunningCount += 1
            let plan = next.plan
            let key = next.key
            Task.detached(priority: .utility) { [weak self] in
                let failure = Self.runExtraction(plan)
                // Phase 34: quarantine synchronously
                // here, off the main actor and BEFORE
                // extractionFinished can notify — the
                // old detached-from-main-actor mark
                // raced the "Extracted" banner, so a
                // fast click opened unmarked output.
                // Partial output on failure is marked
                // too (kept for inspection).
                if FileManager.default.fileExists(
                    atPath: plan.outputDirectory.path
                ) {
                    Self.quarantineDownloadedFilesSync(
                        in: plan.outputDirectory,
                        since: nil, primary: nil
                    )
                }
                guard let self else { return }
                await self.extractionFinished(
                    plan: plan, key: key, failure: failure
                )
            }
        }
    }

    private func extractionFinished(
        plan: ArchiveExtractionPlan,
        key: String,
        failure: String?
    ) {
        extractionReservedPaths.remove(
            plan.outputDirectory.path
        )
        extractionRunningCount = max(
            extractionRunningCount - 1, 0
        )
        // Extracted output was already quarantined
        // synchronously in pumpExtractionQueue's
        // detached task, before this notify/alert.
        defer { pumpExtractionQueue() }
        if let failure {
            // Alert only (never a failed download). An
            // empty output folder we created is removed;
            // partial output is kept for inspection.
            let contents = try? FileManager.default
                .contentsOfDirectory(
                    atPath: plan.outputDirectory.path
                )
            if contents?.isEmpty == true {
                try? FileManager.default.removeItem(
                    at: plan.outputDirectory
                )
            }
            presentAlert("Could not extract "
                + Self.displayClean(
                    plan.archiveURL.lastPathComponent
                )
                + ": " + failure
                + " The archive itself is unchanged.")
        } else {
            notify(
                title: Self.displayClean(
                    plan.archiveURL.lastPathComponent
                ),
                body: "Extracted to "
                    + Self.displayClean(
                        plan.outputDirectory
                            .lastPathComponent
                    ),
                identifier: "extract-" + key
            )
        }
    }

    /// First installed 7z/7zz in the known Homebrew
    /// locations, with its version banner probed
    /// once and cached (Phase 34 E2: `.7z`/`.rar`
    /// plans refuse unless the banner proves
    /// >= 25.00, CVE-2025-11001). Nil when no 7z is
    /// installed (.7z/.rar then skip silently; the
    /// Settings caption says why). MainActor-isolated
    /// like the rest of AppModel; the probe is a
    /// one-time `7z i` whose banner prints first.
    private static var sevenZipProbeCache:
        (path: String, banner: String?)?

    private static func discoverSevenZip()
        -> (path: String, banner: String?)?
    {
        if let sevenZipProbeCache {
            return sevenZipProbeCache
        }
        guard let path = ArchiveExtractor
            .sevenZipCandidatePaths.first(where: {
                FileManager.default
                    .isExecutableFile(atPath: $0)
            })
        else { return nil }
        // Probe once: `7z i` prints the banner first.
        // Bounded, allowlisted env, output capped by
        // reading only the first chunk.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["i"]
        process.environment =
            ArchiveExtractor.extractionEnvironment()
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        var banner: String?
        if (try? process.run()) != nil {
            let data = pipe.fileHandleForReading
                .readData(ofLength: 4096)
            process.terminate()
            banner = String(data: data, encoding: .utf8)
        }
        let probe = (path: path, banner: banner)
        sevenZipProbeCache = probe
        return probe
    }

    /// Phase 22 (M10) extraction bounds.
    nonisolated static let extractionTimeout: TimeInterval = 600
    nonisolated static let extractionStderrCap = 65_536

    /// Runs the extractor off the main actor. Returns nil
    /// on success or a short failure description.
    ///
    /// Phase 22 (M10) hardening, against decompression
    /// bombs and hung extractors:
    /// - output quota: abort + kill once extracted bytes
    ///   exceed max(4x archive size, archive + 2 GB),
    ///   checked while running and again at exit;
    /// - free-space precheck: refuse to start when the
    ///   volume cannot hold even 1x the archive;
    /// - 10-minute timeout, then SIGTERM with SIGKILL
    ///   escalation (children included where findable);
    /// - stderr drained continuously but stored capped
    ///   at 64 KB, so a chatty extractor cannot deadlock
    ///   on a full pipe or exhaust memory;
    /// - registered so app termination kills it.
    /// Concurrency (max 2) is enforced by the caller.
    nonisolated private static func runExtraction(
        _ plan: ArchiveExtractionPlan
    ) -> String? {
        let fileManager = FileManager.default
        let archiveSize = (
            try? fileManager.attributesOfItem(
                atPath: plan.archiveURL.path
            )
        )?[.size] as? NSNumber
        guard let archiveBytes = archiveSize?.int64Value,
              archiveBytes >= 0
        else {
            return "could not read the archive size."
        }
        // Overflow-safe quota: 4x capped, archive + 2 GB.
        let quadrupled = archiveBytes > Int64.max / 4
            ? Int64.max : archiveBytes * 4
        let plusTwoGB = archiveBytes
            > Int64.max - 2_147_483_648
            ? Int64.max : archiveBytes + 2_147_483_648
        let quota = max(quadrupled, plusTwoGB)
        // Free-space precheck on the destination volume.
        let parent = plan.outputDirectory
            .deletingLastPathComponent()
        if let free = try? parent.resourceValues(
            forKeys: [
                .volumeAvailableCapacityForImportantUsageKey
            ]
        ).volumeAvailableCapacityForImportantUsage,
           free < archiveBytes {
            return "not enough free disk space to extract "
                + "(need at least the archive size, "
                + "\(archiveBytes) bytes, free)."
        }
        // Phase 23 zip-slip preflight: list entries and
        // validate BEFORE creating/writing anything.
        // Fail closed on missing/unparseable listing.
        var effectivePlan = plan
        var safeCopyURL: URL?
        defer {
            if let safeCopyURL {
                try? fileManager.removeItem(at: safeCopyURL)
            }
        }
        if plan.requiresSafeArchiveCopy {
            let copyURL = ArchiveExtractor
                .safeArchiveCopyURL(
                    in: fileManager.temporaryDirectory
                )
            do {
                try fileManager.copyItem(
                    at: plan.archiveURL, to: copyURL
                )
            } catch {
                return "could not stage the archive "
                    + "safely (\(error.localizedDescription))."
            }
            safeCopyURL = copyURL
            effectivePlan = ArchiveExtractionPlan(
                archiveURL: plan.archiveURL,
                outputDirectory: plan.outputDirectory,
                kind: plan.kind,
                toolPath: plan.toolPath,
                arguments: Array(plan.arguments.dropLast())
                    + [copyURL.path],
                listingToolPath: plan.listingToolPath,
                listingArguments: Array(
                    plan.listingArguments.dropLast()
                ) + [copyURL.path],
                requiresSafeArchiveCopy: false,
                environment: plan.environment
            )
        }
        if let rejection = Self.archivePreflightRejection(
            effectivePlan
        ) {
            return rejection
        }
        do {
            try fileManager.createDirectory(
                at: plan.outputDirectory,
                withIntermediateDirectories: false
            )
        } catch {
            return "could not create the output folder "
                + "(\(error.localizedDescription))."
        }
        let process = Process()
        process.executableURL = URL(
            fileURLWithPath: plan.toolPath
        )
        process.arguments = effectivePlan.arguments
        // Phase 32 (MM6): allowlisted environment, never
        // the inherited GUI environment (DYLD_*, tokens,
        // user-writable PATH).
        process.environment = effectivePlan.environment
        // Phase 34 (#7): never inherit stdin (under
        // `swift run` that is the terminal; an
        // extractor reading it hangs to timeout).
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errorPipe = Pipe()
        process.standardError = errorPipe
        let stderrBox = CappedDataBox(
            cap: extractionStderrCap
        )
        errorPipe.fileHandleForReading
            .readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    stderrBox.append(chunk)
                }
            }
        // Phase 34 (E6): register BEFORE launch, so
        // app termination during launch cannot orphan
        // the extractor.
        let registration = ExtractionProcessRegistry.shared
            .register(process)
        do {
            try process.run()
        } catch {
            ExtractionProcessRegistry.shared
                .unregister(registration)
            errorPipe.fileHandleForReading
                .readabilityHandler = nil
            return "could not launch "
                + (plan.toolPath as NSString)
                    .lastPathComponent
                + " (\(error.localizedDescription))."
        }
        defer {
            ExtractionProcessRegistry.shared
                .unregister(registration)
            errorPipe.fileHandleForReading
                .readabilityHandler = nil
        }
        let started = Date()
        var abortReason: String?
        var lastSizeCheck = Date.distantPast
        while process.isRunning {
            if Date().timeIntervalSince(started)
                > extractionTimeout {
                abortReason = "extraction timed out after "
                    + "10 minutes and was stopped."
                break
            }
            if Date().timeIntervalSince(lastSizeCheck)
                >= 1 {
                lastSizeCheck = Date()
                if directorySize(
                    of: plan.outputDirectory, cap: quota
                ) > quota {
                    abortReason = "extracted output exceeded "
                        + "the safety limit ("
                        + "\(quota) bytes) and extraction "
                        + "was stopped. Partial output was "
                        + "kept for inspection."
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        if abortReason != nil {
            terminateProcessTree(process)
        }
        process.waitUntilExit()
        // Phase 23 post-extract cleanup: remove escaping
        // symlinks/special files, strip setuid bits.
        let cleanup = ArchiveExtractor
            .cleanupExtractedOutput(
                at: plan.outputDirectory
            )
        if !cleanup.failures.isEmpty {
            return "extracted output contained unsafe "
                + "entries that could not be removed; "
                + "inspect the folder before opening "
                + "anything in it."
        }
        if let abortReason {
            return abortReason
        }
        // Final quota check: a bomb can finish between
        // polls; success is not reported over quota.
        if directorySize(
            of: plan.outputDirectory, cap: quota
        ) > quota {
            return "extracted output exceeded the safety "
                + "limit (\(quota) bytes). Partial output "
                + "was kept for inspection."
        }
        guard process.terminationStatus == 0 else {
            let detail = String(
                data: stderrBox.data, encoding: .utf8
            )?.trimmingCharacters(
                in: .whitespacesAndNewlines
            ) ?? ""
            let shown = detail.count > 300
                ? String(detail.prefix(300)) + "\u{2026}"
                : detail
            return (plan.toolPath as NSString)
                .lastPathComponent
                + " exited with status "
                + "\(process.terminationStatus)"
                + (shown.isEmpty ? "." : ": " + shown)
        }
        return nil
    }

    /// Phase 23: run the listing tool (bounded output
    /// and time), parse, and validate. Returns a refusal
    /// message, or nil when extraction may proceed.
    ///
    /// Phase 34 hardening. The old loop read with
    /// blocking `availableData` on this thread: a
    /// listing tool that hung without output blocked
    /// forever and the 120 s deadline was never
    /// re-checked; `readDataToEndOfFile` after exit
    /// blocked unbounded if a grandchild held the
    /// pipe; and output past the 32 MiB cap was
    /// silently truncated by CappedDataBox (the cap
    /// check only ran on in-loop chunks), so entries
    /// past the cap were never validated — a zip-slip
    /// bypass. Now: async drain via readabilityHandler,
    /// overflow (total received > cap) fails closed,
    /// the process is registered for app termination,
    /// and terminationStatus is read only after
    /// waitUntilExit.
    nonisolated private static func
        archivePreflightRejection(
            _ plan: ArchiveExtractionPlan
        ) -> String? {
        guard !plan.listingToolPath.isEmpty,
              !plan.listingArguments.isEmpty
        else {
            return "archive contents could not be "
                + "verified safely; extraction refused."
        }
        let process = Process()
        process.executableURL = URL(
            fileURLWithPath: plan.listingToolPath
        )
        process.arguments = plan.listingArguments
        process.environment = plan.environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let box = CappedDataBox(cap: 33_554_432)
        let handle = pipe.fileHandleForReading
        // Drain asynchronously from before launch so a
        // fast tool cannot fill the pipe and deadlock,
        // and a silent hung tool cannot block us.
        handle.readabilityHandler = { reader in
            let chunk = reader.availableData
            if chunk.isEmpty {
                reader.readabilityHandler = nil
                box.markEOF()
            } else {
                box.append(chunk)
            }
        }
        do {
            try process.run()
        } catch {
            handle.readabilityHandler = nil
            return "archive listing could not run; "
                + "extraction refused."
        }
        // Registered like the extractor itself: app
        // termination must not orphan a listing tool.
        let registration = ExtractionProcessRegistry.shared
            .register(process)
        defer {
            ExtractionProcessRegistry.shared
                .unregister(registration)
            handle.readabilityHandler = nil
        }
        let deadline = Date().addingTimeInterval(120)
        var refusal: String?
        while process.isRunning {
            if box.overflowed {
                refusal = "archive listing too large; "
                    + "extraction refused."
                break
            }
            if Date() > deadline {
                refusal = "archive listing timed out; "
                    + "extraction refused."
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if refusal != nil {
            terminateProcessTree(process)
        }
        process.waitUntilExit()
        if let refusal {
            return refusal
        }
        // The tool exited; the listing is complete only
        // at pipe EOF. Wait boundedly for the drain to
        // deliver it — a grandchild inheriting stdout
        // must not block us (old readDataToEndOfFile
        // did) nor let a partial listing validate.
        let eofDeadline = max(
            deadline, Date().addingTimeInterval(2)
        )
        while !box.isEOF, Date() < eofDeadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard box.isEOF else {
            return "archive contents could not be "
                + "verified safely; extraction refused."
        }
        guard !box.overflowed else {
            return "archive listing too large; "
                + "extraction refused."
        }
        guard process.terminationStatus == 0,
              let text = String(
                  data: box.data, encoding: .utf8
              ),
              let entries = ArchiveListingParser.parse(
                  text, kind: plan.kind
              ),
              !entries.isEmpty
        else {
            return "archive contents could not be "
                + "verified safely; extraction refused."
        }
        if let rejection = ArchiveEntryValidator
            .rejection(entries: entries) {
            return "archive contains unsafe entries "
                + "(\(rejection)); extraction refused."
        }
        return nil
    }

    /// Total regular-file bytes under `url`, stopping
    /// early once past `cap` (the caller only compares
    /// against the cap). Symlinks are not followed, so
    /// a link to a huge file elsewhere cannot inflate
    /// or hide the count; hard links count per name,
    /// which errs on the safe side.
    nonisolated private static func directorySize(
        of url: URL, cap: Int64
    ) -> Int64 {
        guard let enumerator = FileManager.default
            .enumerator(
                at: url,
                includingPropertiesForKeys: [
                    .fileSizeKey, .isRegularFileKey,
                    .isSymbolicLinkKey,
                ],
                options: []
            )
        else { return 0 }
        var total: Int64 = 0
        var entries = 0
        for case let fileURL as URL in enumerator {
            entries += 1
            if entries > 500_000 {
                // Absurd entry count is itself over any
                // sane quota for this check's purpose.
                return cap + 1
            }
            guard let values = try? fileURL.resourceValues(
                forKeys: [
                    .fileSizeKey, .isRegularFileKey,
                    .isSymbolicLinkKey,
                ]
            ), values.isRegularFile == true,
               values.isSymbolicLink != true,
               let size = values.fileSize, size > 0
            else { continue }
            total += Int64(size)
            if total > cap { return total }
        }
        return total
    }

    /// SIGTERM the extractor and its descendants, wait
    /// briefly, then SIGKILL whatever is left. Foundation
    /// `Process` cannot put the child in its own process
    /// group, so descendants are found via pgrep -P
    /// (bounded) instead of killpg.
    nonisolated static func terminateProcessTree(
        _ process: Process
    ) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        var descendants = descendantPIDs(of: pid)
        for child in descendants {
            kill(child, SIGTERM)
        }
        process.terminate()
        let deadline = Date().addingTimeInterval(2)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            // Catch children spawned after the snapshot.
            descendants = Array(Set(descendants)
                .union(descendantPIDs(of: pid)))
        }
        // Phase 34 (E6): unconditional — a descendant
        // that ignored SIGTERM must not survive just
        // because its parent exited inside the grace
        // period (the old code SIGKILLed only when
        // the parent was still running).
        for child in descendants {
            kill(child, SIGKILL)
        }
        if process.isRunning {
            kill(pid, SIGKILL)
        }
    }

    /// Batched terminateProcessTree (Phase 34 #7):
    /// SIGTERM every tree first, then one shared 2 s
    /// grace period, then SIGKILL survivors —
    /// including SIGTERM-ignoring descendants of
    /// parents that already exited (E6). Used at
    /// quit, where the per-process wait multiplied
    /// by N on the main thread.
    nonisolated static func terminateProcessTrees(
        _ processes: [Process]
    ) {
        let live = processes.filter { $0.isRunning }
        guard !live.isEmpty else { return }
        var descendants: [pid_t: [pid_t]] = [:]
        for process in live {
            let pid = process.processIdentifier
            let children = descendantPIDs(of: pid)
            descendants[pid] = children
            for child in children { kill(child, SIGTERM) }
            process.terminate()
        }
        let deadline = Date().addingTimeInterval(2)
        while live.contains(where: { $0.isRunning }),
              Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        for process in live {
            let pid = process.processIdentifier
            var children = descendants[pid] ?? []
            if process.isRunning {
                children = Array(Set(children)
                    .union(descendantPIDs(of: pid)))
            }
            for child in children {
                kill(child, SIGKILL)
            }
            if process.isRunning {
                kill(pid, SIGKILL)
            }
        }
    }

    nonisolated private static func descendantPIDs(
        of pid: pid_t
    ) -> [pid_t] {
        var found: [pid_t] = []
        var frontier = [pid]
        var depth = 0
        while !frontier.isEmpty, depth < 4,
              found.count < 64 {
            var next: [pid_t] = []
            for parent in frontier {
                let pgrep = Process()
                pgrep.executableURL = URL(
                    fileURLWithPath: "/usr/bin/pgrep"
                )
                pgrep.arguments = ["-P", String(parent)]
                pgrep.environment = [
                    "PATH": "/usr/bin:/bin"
                ]
                let pipe = Pipe()
                pgrep.standardOutput = pipe
                pgrep.standardInput = FileHandle.nullDevice
                pgrep.standardError = FileHandle.nullDevice
                guard (try? pgrep.run()) != nil else {
                    continue
                }
                let data = pipe.fileHandleForReading
                    .readDataToEndOfFile()
                pgrep.waitUntilExit()
                let text = String(
                    data: data, encoding: .utf8
                ) ?? ""
                for line in text.split(separator: "\n") {
                    if let child = pid_t(
                        line.trimmingCharacters(
                            in: .whitespaces
                        )
                    ), child > 1 {
                        next.append(child)
                    }
                }
            }
            found.append(contentsOf: next)
            frontier = next
            depth += 1
        }
        return Array(found.prefix(64))
    }

    /// Media/torrent terminal notification. Jobs exist
    /// only in-session, so no seeding is needed; the
    /// notified-keys set still guards against a repeated
    /// terminal event. Cancelled jobs never notify.
    private func notifyJobTerminal(
        kind: String, id: UUID, title: String,
        completed: Bool, failed: Bool,
        errorMessage: String?
    ) {
        guard completed || failed else { return }
        let key = Self.notifyKey(
            kind: kind, id: id, completed: completed
        )
        guard notifiedKeys.insert(key).inserted
        else { return }
        notify(
            title: title,
            body: completed
                ? "Completed"
                : "Failed"
                    + (errorMessage.map { ": \($0)" } ?? ""),
            identifier: key,
            isCompletion: completed
        )
    }

    private static func notifyKey(
        kind: String, id: UUID, completed: Bool
    ) -> String {
        "\(kind)-\(id.uuidString.lowercased())-"
            + (completed ? "completed" : "failed")
    }

    /// Posts a completion/failure notification if the
    /// setting is on. Authorization is requested here —
    /// on the first event, never at launch — and a
    /// denial (now or previously) silently no-ops.
    /// Unbundled runs (swift run) have no bundle ID and
    /// UNUserNotificationCenter would trap, so they
    /// no-op too; the bundled app has one.
    ///
    /// Phase 23: title/body are sanitized + capped via
    /// TextSanitizer (filenames and tool error text are
    /// server/tool-controlled: control characters,
    /// newlines, and bidi/format marks must not reach
    /// the banner). Completion bursts coalesce: at most
    /// 3 individual completion banners per 5 s window;
    /// further completions in the window fold into a
    /// single "N more downloads completed" summary
    /// posted when the window closes. Failures and
    /// extraction notices are never coalesced away.
    private func notify(
        title: String, body: String, identifier: String,
        isCompletion: Bool = false
    ) {
        guard settingsNotifyOnFinish,
              Bundle.main.bundleIdentifier != nil
        else { return }
        // Phase 28 haptic, Phase 32: after the notify
        // guard — notifications off means no haptic
        // either.
        if isCompletion {
            NSHapticFeedbackManager.defaultPerformer
                .perform(
                    .generic, performanceTime: .now
                )
        }
        let title = TextSanitizer.notificationText(
            title, maxLength: 80
        )
        let body = TextSanitizer.notificationText(
            body, maxLength: 160
        )
        if isCompletion,
           shouldCoalesceCompletion() {
            return
        }
        postNotification(
            title: title, body: body,
            identifier: identifier
        )
    }

    /// Phase 23 burst gate. Returns true when this
    /// completion was folded into the pending summary
    /// instead of posting its own banner.
    private func shouldCoalesceCompletion() -> Bool {
        let now = Date()
        let window: TimeInterval = 5
        recentCompletionNotifyTimes.removeAll {
            now.timeIntervalSince($0) >= window
        }
        guard recentCompletionNotifyTimes.count >= 3
        else {
            recentCompletionNotifyTimes.append(now)
            return false
        }
        coalescedCompletionCount += 1
        if coalesceFlushTask == nil {
            // Flush when the oldest banner in the window
            // ages out; completions arriving meanwhile
            // only raise the count (the deadline does not
            // slide, so the summary cannot be postponed
            // indefinitely by a steady trickle — after it
            // posts, a new burst starts a fresh window).
            let oldest = recentCompletionNotifyTimes
                .min() ?? now
            let delay = max(
                oldest.addingTimeInterval(window)
                    .timeIntervalSince(now), 0.1
            )
            coalesceFlushTask = Task { [weak self] in
                try? await Task.sleep(
                    for: .seconds(delay)
                )
                guard !Task.isCancelled else { return }
                self?.flushCoalescedCompletions()
            }
        }
        return true
    }

    private func flushCoalescedCompletions() {
        coalesceFlushTask = nil
        let count = coalescedCompletionCount
        coalescedCompletionCount = 0
        recentCompletionNotifyTimes.removeAll()
        guard count > 0, settingsNotifyOnFinish,
              Bundle.main.bundleIdentifier != nil
        else { return }
        postNotification(
            title: TextSanitizer.notificationText(
                "Fluxora", maxLength: 80
            ),
            body: TextSanitizer.notificationText(
                count == 1
                    ? "1 more download completed"
                    : "\(count) more downloads completed",
                maxLength: 160
            ),
            identifier: "coalesced-"
                + UUID().uuidString.lowercased()
        )
    }

    private func postNotification(
        title: String, body: String, identifier: String
    ) {
        let center = UNUserNotificationCenter.current()
        center.delegate = notificationPresenter
        // The completion handler captures only Strings
        // (Sendable); the center is re-fetched inside
        // rather than captured across the boundary.
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                UNUserNotificationCenter.current()
                    .requestAuthorization(
                        options: [.alert, .sound]
                    ) { granted, _ in
                    if granted {
                        Self.deliver(
                            title: title, body: body,
                            identifier: identifier
                        )
                    }
                }
            case .authorized, .provisional, .ephemeral:
                Self.deliver(
                    title: title, body: body,
                    identifier: identifier
                )
            case .denied:
                break
            @unknown default:
                break
            }
        }
    }

    private static func deliver(
        title: String, body: String, identifier: String
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // Phase 32 row-action sequencing: actions for one
    // download run in click order (last click wins —
    // pause then resume cannot land reversed), and
    // the row's buttons disable while an action is
    // in flight instead of accepting contradictory
    // clicks into unsequenced Tasks.
    @Published private(set) var busyRowIDs: Set<UUID> = []
    private var rowActionTasks: [UUID: Task<Void, Never>] = [:]
    private var rowActionGeneration: [UUID: Int] = [:]

    func pause(id: UUID) {
        guard let queue, !databaseReadOnly else {
            perform(id: id) { try await $0.pause(id: id) }
            return
        }
        Task { [weak self] in
            let discards = await queue
                .pauseWouldDiscardProgress(id: id)
            guard let self else { return }
            if discards {
                requestNonResumablePause(id: id, all: false)
            } else {
                perform(id: id) {
                    try await $0.pause(id: id)
                }
            }
        }
    }

    /// BUG-03: present the discard confirmation once.
    /// Menu-bar Pause All can arrive with the main
    /// window closed, so open it first — the dialog
    /// lives on ContentView and an unseen flag would
    /// wedge the presentation gate. Duplicate clicks
    /// while showing/pending are dropped.
    private func requestNonResumablePause(
        id: UUID?, all: Bool
    ) {
        guard !showingNonResumablePauseConfirm,
              pendingConfirm != .nonResumablePause
        else { return }
        pendingNonResumablePauseID = id
        pendingNonResumablePauseAll = all
        openMainWindow()
        requestConfirm(.nonResumablePause)
    }

    /// BUG-03: user kept downloading; clear pending.
    func cancelNonResumablePause() {
        pendingNonResumablePauseID = nil
        pendingNonResumablePauseAll = false
    }

    /// BUG-03: user confirmed discarding progress.
    func confirmNonResumablePause() {
        if pendingNonResumablePauseAll {
            pendingNonResumablePauseAll = false
            perform(id: nil) { try await $0.pauseAll() }
        } else if let id = pendingNonResumablePauseID {
            pendingNonResumablePauseID = nil
            perform(id: id) { try await $0.pause(id: id) }
        }
    }

    func resume(id: UUID) {
        perform(id: id) { try await $0.resume(id: id) }
    }

    func cancel(id: UUID) {
        perform(id: id) { try await $0.cancel(id: id) }
    }

    /// Removes a terminal record (completed/failed/
    /// cancelled); the file itself is kept.
    func remove(id: UUID) {
        guard !databaseReadOnly else {
            alertMessage = databaseReadOnlyMessage
            return
        }
        guard let engine else { return }
        // Phase 34 (#11): chain behind any in-flight
        // pause/resume/cancel for this row (same
        // sequencing as perform) instead of removing
        // synchronously underneath it.
        let generation = (rowActionGeneration[id] ?? 0) + 1
        rowActionGeneration[id] = generation
        busyRowIDs.insert(id)
        let previous = rowActionTasks[id]
        rowActionTasks[id] = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                try engine.remove(id: id)
            } catch {
                self.presentAlert("\(error)")
            }
            self.refresh()
            if self.rowActionGeneration[id] == generation {
                self.rowActionTasks[id] = nil
                self.busyRowIDs.remove(id)
            }
        }
    }

    /// Regular downloads only — see canPauseDownloads
    /// for the honest scope (media/torrent have no
    /// pause primitive; never pause-by-cancel).
    func pauseAll() {
        guard let queue, !databaseReadOnly else {
            perform(id: nil) { try await $0.pauseAll() }
            return
        }
        Task { [weak self] in
            let discards = await queue
                .pauseAllWouldDiscardProgress()
            guard let self else { return }
            if discards {
                requestNonResumablePause(id: nil, all: true)
            } else {
                perform(id: nil) {
                    try await $0.pauseAll()
                }
            }
        }
    }

    func resumeAll() {
        perform(id: nil) { try await $0.resumeAll() }
    }

    private func perform(
        id: UUID?,
        _ action: @escaping @Sendable (DownloadQueue)
            async throws -> Void
    ) {
        guard !databaseReadOnly else {
            alertMessage = databaseReadOnlyMessage
            return
        }
        guard let queue else { return }
        // nil id = Pause/Resume Downloads, sequenced
        // against itself under a fixed key.
        let key = id
            ?? UUID(
                uuidString:
                    "00000000-0000-0000-0000-000000000001"
            )!
        let generation = (rowActionGeneration[key] ?? 0) + 1
        rowActionGeneration[key] = generation
        if let id { busyRowIDs.insert(id) }
        let previous = rowActionTasks[key]
        rowActionTasks[key] = Task { [weak self] in
            await previous?.value
            do {
                try await action(queue)
            } catch {
                self?.alertMessage = "\(error)"
            }
            guard let self else { return }
            self.refresh()
            if self.rowActionGeneration[key] == generation {
                self.rowActionTasks[key] = nil
                if let id { self.busyRowIDs.remove(id) }
            }
        }
        // Busy must not stick forever if the queue
        // action hangs (e.g. cancel waiting out a
        // hash): re-enable after 15 s; sequencing
        // above still orders the actions themselves.
        if let id {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self,
                      self.rowActionGeneration[key]
                          == generation
                else { return }
                self.busyRowIDs.remove(id)
            }
        }
    }

    // MARK: Media actions (Phase 9)

    /// Opens the Media sheet, re-checking for yt-dlp/ffmpeg
    /// (the user may have just installed them).
    func openMediaSheet(
        prefillURL: String? = nil,
        destination: URL? = nil,
        allowPrivateHost: Bool = true
    ) {
        presentSheet(.media) { [weak self] in
            guard let self else { return }
            self.mediaSheetError = nil
            if let prefillURL {
                self.mediaURLString = prefillURL
                // Phase 32: origin follows the prefill.
                // Only the scheme-confirm path passes
                // allowPrivateHost: false; Add-sheet
                // routing / drag-drop are user-typed.
                self.mediaBridgeOriginated =
                    !allowPrivateHost
            } else if self.mediaURLString
                .trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty {
                // Fresh sheet, no draft: manual origin.
                self.mediaBridgeOriginated = false
            }
            // Destination: explicit routing destination
            // wins; a draft keeps its folder; a fresh
            // sheet takes the current default.
            if let destination {
                self.mediaDestination = destination
            } else if self.mediaURLString
                .trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty {
                self.mediaDestination =
                    self.settingsDefaultDestination
            }
            self.mediaTools = ToolDiscovery.discover()
            self.mediaToolVersion = nil
            if let ytDlp = self.mediaTools.ytDlp {
                Task { [weak self] in
                    let version = await ToolDiscovery
                        .version(of: ytDlp)
                    self?.mediaToolVersion = version
                    if self?.mediaTools.ytDlp == ytDlp {
                        self?.mediaTools.ytDlpVersion =
                            version
                    }
                }
            }
        }
    }

    /// Running media jobs, for the sheet's
    /// concurrency-cap check (Phase 32: the cap was
    /// only discovered after the sheet dismissed).
    var runningMediaCount: Int {
        mediaJobs.filter(\.isRunning).count
    }

    var runningTorrentCount: Int {
        torrentJobs.filter(\.isRunning).count
    }

    /// Returns true when the job started (sheet may
    /// dismiss); false keeps the sheet open with
    /// mediaSheetError inline.
    @discardableResult
    func startMediaDownload() -> Bool {
        let url: URL
        do {
            url = try SequentialDownloadEngine.validate(
                urlString: mediaURLString.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
            )
        } catch {
            mediaSheetError = "\(error)"
            return false
        }
        // Phase 32: bridge-originated drafts refuse
        // private/LAN hosts here (inline sheet error)
        // and again in MediaDownloader via the request.
        do {
            try MediaURLValidator.validate(
                url,
                allowPrivateHost: !mediaBridgeOriginated
            )
        } catch {
            mediaSheetError = "\(error)"
            return false
        }
        if let reason = startMedia(
            url: url,
            destinationBase: mediaDestination,
            format: mediaFormat,
            playlist: mediaPlaylist,
            allowPrivateHost: !mediaBridgeOriginated
        ) {
            mediaSheetError = reason
            return false
        }
        mediaSheetError = nil
        mediaURLString = ""
        mediaBridgeOriginated = false
        return true
    }

    /// Starts one media job. Returns nil on success or
    /// the reason it did not start (Phase 14: shared by
    /// the Media sheet and batch add, which reports the
    /// reason per skipped link instead of alerting).
    /// `destinationBase` is before auto-categorization.
    @discardableResult
    func startMedia(
        url: URL,
        destinationBase: URL,
        format: MediaFormat,
        playlist: Bool,
        categorize: Bool? = nil,
        allowPrivateHost: Bool = true
    ) -> String? {
        guard mediaTools.canDownload else {
            return "yt-dlp is not installed. "
                + "Install it with: "
                + MediaTool.ytDlp.installCommand
        }
        guard mediaJobs.filter(\.isRunning).count
            < Self.maxConcurrentMediaJobs else {
            return "Already running "
                + "\(Self.maxConcurrentMediaJobs) media "
                + "downloads. Wait for one to finish."
        }
        let destination = DownloadCategorizer
            .destination(
                base: destinationBase, category: .media,
                categorize: categorize ?? settingsCategorize
            )
        ensureDirectory(destination)
        var job = MediaJob(
            id: UUID(),
            urlString: url.absoluteString,
            format: format,
            destinationDirectory: destination,
            title: url.absoluteString
        )
        job.playlist = playlist
        mediaJobs.insert(job, at: 0)
        let downloader = MediaDownloader(tools: mediaTools)
        mediaDownloaders[job.id] = downloader
        let request = MediaRequest(
            url: url,
            format: format,
            destinationDirectory: destination,
            playlist: playlist,
            // Phase 24: schedule-aware effective cap.
            speedLimitBytesPerSecond:
                effectiveSpeedLimitBytesPerSecond,
            // Phase 20: aria2 multi-connection media
            // downloads. `fastDownload` is added by the
            // parallel media pass (Bool, default true);
            // a non-nil speed limit disables it there.
            fastDownload: fastMediaEnabled,
            // Phase 32: false only for bridge-originated
            // sheet starts; batch/resume are explicit
            // user actions and keep the typed default.
            allowPrivateHost: allowPrivateHost
        )
        mediaTasks[job.id] = Task { [weak self] in
            for await event in downloader.events(for: request) {
                self?.applyMediaEvent(event, jobID: job.id)
            }
            self?.mediaDownloaders[job.id] = nil
            self?.mediaTasks[job.id] = nil
            self?.updateDockBadge()
        }
        updateDockBadge()
        savePersistedJobs()
        showAddedFeedbackIfHidden(
            kind: .media, label: "Media download"
        )
        return nil
    }

    /// Parses yt-dlp sizes like "10.00MiB", "512KiB".
    /// Phase 22 (M7): non-finite, negative, or absurd
    /// (>16 TiB) values are rejected, never propagated
    /// into size/percent maths or Int64 conversions.
    private static func parseSize(
        _ text: String
    ) -> Double? {
        let cap = 17_592_186_044_416.0 // 16 TiB
        let units: [(String, Double)] = [
            ("GiB", 1_073_741_824), ("MiB", 1_048_576),
            ("KiB", 1_024), ("GB", 1_000_000_000),
            ("MB", 1_000_000), ("KB", 1_000), ("B", 1),
        ]
        for (suffix, multiplier) in units
        where text.hasSuffix(suffix) {
            let number = text.dropLast(suffix.count)
            if let value = Double(number) {
                let bytes = value * multiplier
                guard bytes.isFinite, bytes >= 0,
                      bytes <= cap
                else { return nil }
                return bytes
            }
            return nil
        }
        guard let bytes = Double(text),
              bytes.isFinite, bytes >= 0, bytes <= cap
        else { return nil }
        return bytes
    }

    private static func formatBytes(
        _ bytes: Double
    ) -> String {
        // Phase 22 (M7): Int64(Double) traps on NaN/inf/
        // huge — clamp into a sane range first.
        let clamped = bytes.isFinite
            ? min(max(bytes, 0), 17_592_186_044_416.0)
            : 0
        return ByteCountFormatter.string(
            fromByteCount: Int64(clamped),
            countStyle: .file
        )
    }

    /// Phase 34 (#12): strip bidi/format/control
    /// scalars from untrusted display text (same set
    /// as TextSanitizer; whitespace preserved).
    nonisolated static func displayClean(
        _ text: String
    ) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x061C, 0x200B...0x200F,
                 0x202A...0x202E, 0x2060,
                 0x2066...0x2069, 0xFEFF:
                continue
            default:
                if CharacterSet.controlCharacters
                    .contains(scalar) {
                    out.append(" ")
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    /// Host+path only (query tokens never display);
    /// magnets show no parameters.
    nonisolated static func displayRedactedURL(
        _ value: String
    ) -> String {
        if value.lowercased().hasPrefix("magnet:?") {
            return "magnet link"
        }
        guard let url = URL(string: value),
              let host = url.host, !host.isEmpty
        else { return displayClean(value) }
        var display = host
        if let port = url.port { display += ":\(port)" }
        if !url.path.isEmpty, url.path != "/" {
            display += url.path
        }
        return displayClean(display)
    }

    /// Phase 34 (#15): HistoryCSV already strips
    /// http(s) query/fragment/userinfo (Phase 22);
    /// magnets pass through there, so export only
    /// the xt info-hash — dn/tr params (display
    /// name, tracker URLs) stay out of the CSV.
    private static func exportTorrentURL(
        _ source: TorrentSource
    ) -> String {
        switch source {
        case .magnet(let link):
            return "magnet:?xt=urn:btih:" + link.infoHash
        case .torrentFile(let url):
            return displayClean(url.path)
        case .remoteTorrentFile(let url):
            return url.absoluteString
        }
    }

    /// Tool-reported ETA/speed strings are display-only;
    /// cap their length so a hostile/buggy tool cannot
    /// flood the row (Phase 22 M7).
    private static func cappedToolText(
        _ text: String?
    ) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text.count <= 32 ? text : nil
    }

    private static func clampedPercent(
        _ percent: Double?
    ) -> Double? {
        guard let percent, percent.isFinite
        else { return nil }
        return min(max(percent, 0), 100)
    }

    /// Row title for a yt-dlp output path, hiding the
    /// per-stream suffix (`Title.f396.mp4` -> `Title.mp4`,
    /// `Title.f140-7.m4a` -> `Title.m4a`).
    private static func displayTitle(
        forPath path: String
    ) -> String {
        let name = URL(fileURLWithPath: path)
            .lastPathComponent
        guard let dot = name.lastIndex(of: ".") else {
            return name
        }
        let stem = String(name[..<dot])
        let ext = String(name[dot...])
        guard let marker = stem.range(
            of: ".f",
            options: .backwards
        ) else { return name }
        let suffix = stem[marker.upperBound...]
        let isStreamID = !suffix.isEmpty
            && suffix.allSatisfy {
                $0.isNumber || $0 == "-"
            }
        return isStreamID
            ? String(stem[..<marker.lowerBound]) + ext
            : name
    }

    /// Phase 23 stdout path containment: a path
    /// reported by yt-dlp/aria2 on stdout is untrusted
    /// (a hostile/compromised tool or site metadata
    /// could point anywhere). Only paths inside the
    /// job's destination folder are kept as the job's
    /// filePath — the value Open/Reveal/Extract/
    /// quarantine act on. Outside paths clear filePath:
    /// the job still completes, Open is hidden, Reveal
    /// falls back to the destination folder, and
    /// nothing outside the folder is quarantined or
    /// extracted. Returns the path when contained.
    /// Internal (not private) so ContentView's
    /// drag-out can re-validate containment at drag
    /// time (Phase 34, see NOTES-C hunk).
    nonisolated static func containedToolPath(
        _ path: String, in directory: URL
    ) -> String? {
        PathContainment.isContained(path, in: directory)
            ? path : nil
    }

    /// Phase 32 quarantine-all (audit: only the
    /// top/last file was marked; a directory mark
    /// does not propagate to its contents). Phase 34:
    /// the freshness filter is creation-date OR
    /// mtime, never mtime alone — yt-dlp `--mtime`
    /// backdates to the upload date and torrent
    /// payloads carry old mtimes, so mtime-only
    /// silently skipped exactly the files it exists
    /// to mark. A file created in the destination
    /// during the job counts however old its mtime;
    /// a pre-existing file the job overwrote counts
    /// by its fresh mtime; an untouched pre-existing
    /// file counts by neither and is left alone.
    /// `primary` is marked unconditionally, and when
    /// it is a directory inside `directory` (multi-
    /// file torrent) that folder is job scope: every
    /// file under it is marked, no date filter.
    /// Symlinks are never followed/marked. Capped
    /// walk. Async wrapper: `completion` runs on the
    /// main actor after marking, so notifications
    /// never race ahead of the marks.
    private func quarantineDownloadedFiles(
        in directory: URL,
        since start: Date?,
        primary: String?,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        Task.detached(priority: .utility) { [weak self] in
            let truncated = Self
                .quarantineDownloadedFilesSync(
                    in: directory, since: start,
                    primary: primary
                )
            if truncated {
                // Phase 34 (E5): cap truncation is
                // reported, not silent (once per
                // session; see noteQuarantineCap).
                await self?.noteQuarantineCap()
            }
            if let completion {
                await completion()
            }
        }
    }

    private func noteQuarantineCap() {
        guard !quarantineCapAlerted else { return }
        quarantineCapAlerted = true
        presentAlert(
            "Quarantine marking stopped at 2,000 "
                + "files; remaining downloaded files "
                + "were not marked."
        )
    }

    /// Synchronous core, callable off the main actor
    /// (extraction marks before notifying, Phase 34).
    /// Returns true when the 2,000-file walk cap
    /// truncated marking (Phase 34 E5: reported by
    /// the async wrapper, never silent).
    @discardableResult
    nonisolated static func quarantineDownloadedFilesSync(
        in directory: URL,
        since start: Date?,
        primary: String?
    ) -> Bool {
        // Defense in depth: never mark (or walk)
        // anything outside the job's destination,
        // whatever a caller passes as primary.
        let containedPrimary = primary.flatMap {
            PathContainment.isContained($0, in: directory)
                ? $0 : nil
        }
        if let containedPrimary {
            Quarantine.apply(
                to: URL(fileURLWithPath: containedPrimary)
            )
        }
        var roots: [(url: URL, since: Date?)] =
            [(directory, start)]
        if let primary = containedPrimary {
            let primaryURL = URL(fileURLWithPath: primary)
            var isDirectory: ObjCBool = false
            if primaryURL.path != directory.path,
               FileManager.default.fileExists(
                   atPath: primaryURL.path,
                   isDirectory: &isDirectory
               ), isDirectory.boolValue {
                roots.append((primaryURL, nil))
            }
        }
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isSymbolicLinkKey,
            .contentModificationDateKey, .creationDateKey,
        ]
        var marked = 0
        var seen = Set<String>()
        for root in roots {
            guard let walker = FileManager.default
                .enumerator(
                    at: root.url,
                    includingPropertiesForKeys: keys
                )
            else { continue }
            while let url = walker.nextObject() as? URL {
                guard seen.insert(url.path).inserted,
                      let values = try? url
                          .resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true,
                      values.isSymbolicLink != true
                else { continue }
                if let start = root.since {
                    let cutoff =
                        start.addingTimeInterval(-5)
                    let created = values.creationDate
                    let modified =
                        values.contentModificationDate
                    let fresh =
                        (created.map { $0 >= cutoff }
                            ?? false)
                        || (modified.map { $0 >= cutoff }
                            ?? false)
                    // No dates at all: fail safe and
                    // mark — an unmarkable-by-date file
                    // in the destination during the job
                    // is likelier the job's than not.
                    if !fresh,
                       created != nil || modified != nil {
                        continue
                    }
                }
                // Eligibility-aware cap: only a file
                // that would actually be marked counts
                // as truncation (Phase 34 E5).
                if marked >= 2000 { return true }
                Quarantine.apply(to: url)
                marked += 1
            }
        }
        return false
    }

    private func applyMediaEvent(
        _ event: MediaEvent,
        jobID: UUID
    ) {
        guard let index = mediaJobs.firstIndex(
            where: { $0.id == jobID }
        ) else { return }
        // Phase 34: a job that already reached a
        // terminal state (including watchdog-cancelled
        // while its tool kept running) must never be
        // resurrected by a late event — no state,
        // progress, notify, quarantine, or extract
        // from a stream the user already cancelled.
        guard mediaJobs[index].isRunning else { return }
        // Phase 34 (E1): record every event, including
        // coalesced progress that returns early below,
        // so nothingFetched cannot miss a fetch.
        mediaJobs[index].outcome.record(event)
        if case .progress = event {
            let now = Date()
            if let last = lastMediaProgressAt[jobID],
               now.timeIntervalSince(last) < 0.25 {
                pendingMediaProgress[jobID] = event
                if mediaProgressFlush[jobID] == nil {
                    mediaProgressFlush[jobID] = Task {
                        [weak self] in
                        try? await Task.sleep(
                            for: .milliseconds(250)
                        )
                        guard !Task.isCancelled,
                              let self
                        else { return }
                        self.mediaProgressFlush[jobID] = nil
                        if let pending = self
                            .pendingMediaProgress
                            .removeValue(forKey: jobID) {
                            self.lastMediaProgressAt[jobID] =
                                nil
                            self.applyMediaEvent(
                                pending, jobID: jobID
                            )
                        }
                    }
                }
                return
            }
            lastMediaProgressAt[jobID] = now
        }
        // Phase 34 (#6): ANY non-progress event
        // discards coalesced progress — a flush
        // landing after destination/merging/error
        // regressed percent/size over newer state.
        // (The flush re-enters with a progress event,
        // so it never discards itself.)
        if case .progress = event {
        } else {
            pendingMediaProgress[jobID] = nil
            mediaProgressFlush[jobID]?.cancel()
            mediaProgressFlush[jobID] = nil
            lastMediaProgressAt[jobID] = nil
        }
        if event.isTerminal {
            cancellingJobIDs.remove(jobID)
        }
        var job = mediaJobs[index]
        // Phase 24: persist only when a persisted
        // field changes (state/title/filePath/error/
        // completedAt), never on progress ticks.
        let persistedBefore = (
            job.state,
            job.title,
            job.filePath,
            job.errorMessage,
            job.completedAt
        )
        switch event {
        case .progress(let rawPercent, let total, let speed, let eta):
            // Phase 22 (M7): tool numbers are untrusted.
            let percent = Self.clampedPercent(rawPercent) ?? 0
            // Overall progress across both streams: video
            // is most of the bytes, audio the tail.
            if job.format.isAudio
                || job.streamIndex <= 1 {
                job.percent =
                    job.format.isAudio
                    ? percent : percent * 0.85
            } else {
                job.percent =
                    85 + percent * 0.15
            }
            job.speedText =
                Self.cappedToolText(speed)
            job.etaText =
                Self.cappedToolText(eta)
            if let total,
               let totalBytes = Self.parseSize(total) {
                job.currentStreamTotalBytes =
                    totalBytes
                let downloaded =
                    job.finishedStreamBytes
                    + totalBytes * percent / 100
                let overall = job
                    .finishedStreamBytes + totalBytes
                job.sizeText =
                    Self.formatBytes(downloaded)
                    + " of " + Self.formatBytes(overall)
                    + (job.streamIndex <= 1
                        && !job.format.isAudio
                        ? "+" : "")
                // Once both stream totals are known, the
                // percent is the real byte ratio so it
                // always agrees with the size text.
                if job.streamIndex == 2,
                   overall > 0 {
                    job.percent =
                        downloaded / overall * 100
                }
            }
        case .destination(let path):
            // yt-dlp and aria2 both announce the same
            // stream file in fast mode; count it once.
            if job.lastDestinationPath == path {
                return
            }
            job.lastDestinationPath = path
            // Playlists repeat video+audio per item.
            if job.streamIndex == 1,
               let done = job
                   .currentStreamTotalBytes {
                job.finishedStreamBytes = done
            } else if job.streamIndex == 2 {
                job.finishedStreamBytes = 0
            }
            job.currentStreamTotalBytes = nil
            job.streamIndex =
                job.streamIndex % 2 + 1
            if !job.format.isAudio {
                job.statusText =
                    job.streamIndex <= 1
                    ? "Downloading video…"
                    : "Downloading audio…"
            }
            job.title = Self.displayTitle(
                forPath: path
            )
            job.filePath =
                Self.containedToolPath(
                    path,
                    in: job
                        .destinationDirectory
                )
        case .merging(let path):
            job.statusText = "Merging…"
            job.title = Self.displayTitle(
                forPath: path
            )
            job.filePath =
                Self.containedToolPath(
                    path,
                    in: job
                        .destinationDirectory
                )
        case .extractingAudio(let path):
            job.statusText = "Extracting audio…"
            job.title = URL(
                fileURLWithPath: path
            ).lastPathComponent
            job.filePath =
                Self.containedToolPath(
                    path,
                    in: job
                        .destinationDirectory
                )
        case .alreadyDownloaded(let path):
            if let path {
                job.title = URL(
                    fileURLWithPath: path
                ).lastPathComponent
                job.filePath =
                    Self.containedToolPath(
                        path,
                        in: job
                            .destinationDirectory
                    )
            }
            job.percent = 100
            job.statusText = "Already downloaded — "
                + "existing file left unchanged"
        case .error(let message):
            job.errorMessage = message
        case .finished(let filePath):
            job.state = .completed
            job.percent = 100
            // Phase 34 (E1): a nothing-fetched finish
            // must not read as a fresh completion.
            job.statusText = job.outcome.nothingFetched
                ? "Already downloaded — nothing fetched"
                : (job.outcome.sawAlreadyDownloaded
                    ? "Completed (some items already "
                        + "downloaded)"
                    : nil)
            job.speedText = nil
            job.etaText = nil
            if let filePath {
                // Phase 23: clear (not keep) an outside
                // path — see containedToolPath. The job
                // still completes; terminal quarantine/
                // extract below only run on a kept path.
                job.filePath =
                    Self.containedToolPath(
                        filePath,
                        in: job
                            .destinationDirectory
                    )
                job.title = Self.displayTitle(
                    forPath: filePath
                )
            } else {
                // No finished path reported: do not let a
                // stale destination/merging path stand in
                // for the finished file unless it is
                // contained (it was checked when set, but
                // re-checking is free).
                if let stale = job.filePath {
                    job.filePath =
                        Self.containedToolPath(
                            stale,
                            in: job
                                .destinationDirectory
                        )
                }
            }
        case .failed(let message):
            job.state = .failed
            job.errorMessage = message
            job.statusText = nil
        case .cancelled:
            job.state = .cancelled
            job.statusText = nil
        }
        // Stamp completion BEFORE storing back (and
        // before savePersistedJobs below): setting it
        // on the local copy after mediaJobs[index] = job
        // never reached the array or the persisted file.
        if event.isTerminal, job.state == .completed {
            job.completedAt = Date()
        }
        mediaJobs[index] = job
        if event.isTerminal {
            scheduleJobCleanup(jobID: jobID, media: true)
            // Phase 34 (Pass 1): quarantine on EVERY
            // terminal state — completed, failed, and
            // cancelled partials are all untrusted
            // content — whether or not a contained
            // filePath was reported. Notify/extract
            // run from the completion, after marking.
            let completed = job.state == .completed
            let failed = job.state == .failed
            let title = job.title
            let errorMessage = job.errorMessage
            let filePath = job.filePath
            let destination = job.destinationDirectory
            // Phase 34 (E1): nothing was fetched — the
            // file was already on disk. Do not
            // re-quarantine or auto-extract the
            // pre-existing file, and do not notify as
            // a fresh completion. (Failed/cancelled
            // still quarantine below, per C.)
            if completed, job.outcome.nothingFetched {
                let key = Self.notifyKey(
                    kind: "media", id: jobID,
                    completed: true
                )
                if notifiedKeys.insert(key).inserted {
                    notify(
                        title: title,
                        body: "Already downloaded — "
                            + "nothing was fetched",
                        identifier: key,
                        isCompletion: false
                    )
                }
                updateDockBadge()
            } else {
                let alreadyPaths = job.outcome
                    .alreadyDownloadedPaths
                quarantineDownloadedFiles(
                    in: destination,
                    since: job.createdAt,
                    // Mixed playlist: the already-
                    // downloaded primary is not marked;
                    // the walk still marks fetched files.
                    primary: filePath.flatMap {
                        alreadyPaths.contains($0)
                            ? nil : $0
                    }
                ) { [weak self] in
                    guard let self else { return }
                    self.notifyJobTerminal(
                        kind: "media", id: jobID,
                        title: title,
                        completed: completed,
                        failed: failed,
                        errorMessage: errorMessage
                    )
                    if completed, let filePath,
                       !alreadyPaths.contains(filePath) {
                        self.extractArchiveIfEnabled(
                            fileURL: URL(
                                fileURLWithPath: filePath
                            ),
                            in: destination,
                            key: Self.notifyKey(
                                kind: "media", id: jobID,
                                completed: true
                            )
                        )
                    }
                }
            }
            updateDockBadge()
        }
        if persistedBefore != (
            job.state,
            job.title,
            job.filePath,
            job.errorMessage,
            job.completedAt
        ) {
            savePersistedJobs()
        }
    }

    /// Terminal event seen but the event stream may
    /// never finish (hung tool): drop downloader/task
    /// references after a grace period so the
    /// concurrency slot and dictionaries cannot leak.
    private func scheduleJobCleanup(
        jobID: UUID, media: Bool
    ) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self
            else { return }
            // Phase 34: cancel the event task, not
            // just the reference — a hung stream must
            // not keep applying events (the running
            // guard also blocks them) or leak.
            if media {
                self.mediaDownloaders[jobID] = nil
                self.mediaTasks[jobID]?.cancel()
                self.mediaTasks[jobID] = nil
            } else {
                self.torrentDownloaders[jobID] = nil
                self.torrentTasks[jobID]?.cancel()
                self.torrentTasks[jobID] = nil
            }
        }
    }

    func cancelMedia(id: UUID) {
        guard mediaJobs.contains(
            where: { $0.id == id && $0.isRunning }
        ), !cancellingJobIDs.contains(id)
        else { return }
        cancellingJobIDs.insert(id)
        mediaDownloaders[id]?.cancel()
        // Watchdog: a tool that ignores termination
        // must not hold its slot (and the row) forever.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self,
                  self.cancellingJobIDs.contains(id),
                  let index = self.mediaJobs.firstIndex(
                      where: { $0.id == id && $0.isRunning }
                  )
            else { return }
            self.cancellingJobIDs.remove(id)
            self.mediaJobs[index].state = .cancelled
            self.mediaJobs[index].statusText =
                "Cancel did not stop the tool; "
                + "marked cancelled"
            // Phase 34: cancel the event task (was:
            // reference dropped, stream kept applying
            // events and could resurrect the job as
            // completed) and clear pending progress.
            // The isRunning guard in applyMediaEvent
            // is the second line of defence.
            self.mediaProgressFlush[id]?.cancel()
            self.mediaProgressFlush[id] = nil
            self.pendingMediaProgress[id] = nil
            self.lastMediaProgressAt[id] = nil
            self.mediaDownloaders[id] = nil
            self.mediaTasks[id]?.cancel()
            self.mediaTasks[id] = nil
            // Terminal state: quarantine partials
            // (Pass 1), even though the tool may
            // still be writing — marks applied now
            // cover what exists; see NOTES-C residual.
            let job = self.mediaJobs[index]
            self.quarantineDownloadedFiles(
                in: job.destinationDirectory,
                since: job.createdAt,
                primary: job.filePath
            )
            // The tool may still be writing after the
            // mark above; one delayed re-mark covers
            // files it finishes in the next minute
            // (late events are guard-blocked, so this
            // is the last quarantine this job gets).
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                self?.quarantineDownloadedFiles(
                    in: job.destinationDirectory,
                    since: job.createdAt,
                    primary: job.filePath
                )
            }
            self.savePersistedJobs()
            self.updateDockBadge()
            self.presentAlert("A media download did "
                + "not stop when cancelled and was "
                + "marked cancelled. Its tool process "
                + "may still be finishing in the "
                + "background.")
        }
    }

    /// Removes a finished/interrupted media job from
    /// the list (file kept).
    func removeMedia(id: UUID) {
        mediaJobs.removeAll { $0.id == id && !$0.isRunning }
        savePersistedJobs()
    }

    func revealMedia(_ job: MediaJob) {
        // Phase 23: re-validate at action time too —
        // filePath was containment-checked when set, but
        // Open/Reveal must never act outside the job's
        // destination folder even if state changes.
        if let filePath = job.filePath,
           Self.containedToolPath(
               filePath, in: job.destinationDirectory
           ) != nil,
           FileManager.default.fileExists(atPath: filePath) {
            NSWorkspace.shared.activateFileViewerSelecting(
                [URL(fileURLWithPath: filePath)]
            )
        } else {
            NSWorkspace.shared.open(job.destinationDirectory)
        }
    }

    func openMedia(_ job: MediaJob) {
        guard let filePath = job.filePath,
              Self.containedToolPath(
                  filePath, in: job.destinationDirectory
              ) != nil
        else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: filePath))
    }

    // MARK: Torrent actions (Phase 11)

    /// Opens the Torrent sheet, re-checking for aria2c (the
    /// user may have just installed it).
    func openTorrentSheet(
        prefill: String? = nil,
        destination: URL? = nil
    ) {
        presentSheet(.torrent) { [weak self] in
            guard let self else { return }
            self.torrentSheetError = nil
            if let prefill {
                self.torrentInputString = prefill
            }
            // Seeding is opt-in per download, never
            // sticky — reset every presentation.
            self.torrentSeedAfterComplete = false
            if let destination {
                self.torrentDestination = destination
            } else if self.torrentInputString
                .trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty {
                self.torrentDestination =
                    self.settingsDefaultDestination
            }
            self.torrentTools =
                TorrentToolDiscovery.discover()
            self.torrentToolVersion = nil
            if let aria2c = self.torrentTools.aria2c {
                Task { [weak self] in
                    let version = await TorrentToolDiscovery
                        .version(of: aria2c)
                    self?.torrentToolVersion = version
                }
            }
        }
    }

    /// Sheet Cancel / dismissal: an in-flight file
    /// list fetch (magnet metadata, up to ~60 s) is
    /// cancelled instead of running on behind a
    /// closed sheet. Input/selection draft is kept.
    func torrentSheetDismissed() {
        torrentFileListGeneration += 1
        torrentFileListTask?.cancel()
        torrentFileListTask = nil
        torrentFileListLoading = false
    }

    // MARK: Torrent file picker (Phase 15)

    /// Fetches the file list for the current sheet input
    /// via aria2 (`--show-files`; magnets first fetch
    /// metadata from peers, up to ~60 s, cancellable by
    /// changing the input). On success every file starts
    /// selected, matching the download-all default.
    func loadTorrentFileList() {
        let input = torrentInputString.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !input.isEmpty else { return }
        let source: TorrentSource
        do {
            source = try TorrentSource.parse(input)
        } catch {
            torrentFileListError = "\(error)"
            return
        }
        // Phase 23: typed/dragged local paths get the
        // same 10 MiB cap as the picker.
        if case .torrentFile(let fileURL) = source,
           let problem = Self.torrentFileSizeProblem(
               at: fileURL
           ) {
            torrentFileListError = problem
            return
        }
        torrentFileListTask?.cancel()
        torrentFileListGeneration += 1
        let generation = torrentFileListGeneration
        torrentFileListInput = input
        torrentFileList = []
        torrentSelectedFileIndices = []
        torrentFileListError = nil
        torrentFileListLoading = true
        let tools = torrentTools
        torrentFileListTask = Task { [weak self] in
            do {
                let files = try await TorrentFileLister(
                    tools: tools
                ).listFiles(for: source)
                guard let self,
                      self.torrentFileListGeneration
                          == generation
                else { return }
                self.torrentFileList = files
                self.torrentSelectedFileIndices =
                    Set(files.map(\.index))
                self.torrentFileListLoading = false
            } catch is CancellationError {
                guard let self,
                      self.torrentFileListGeneration
                          == generation
                else { return }
                self.torrentFileListLoading = false
            } catch {
                guard let self,
                      self.torrentFileListGeneration
                          == generation
                else { return }
                self.torrentFileListError = "\(error)"
                self.torrentFileListLoading = false
            }
        }
    }

    func toggleTorrentFile(index: Int) {
        if torrentSelectedFileIndices.contains(index) {
            torrentSelectedFileIndices.remove(index)
        } else {
            torrentSelectedFileIndices.insert(index)
        }
    }

    func selectAllTorrentFiles() {
        torrentSelectedFileIndices =
            Set(torrentFileList.map(\.index))
    }

    func selectNoTorrentFiles() {
        torrentSelectedFileIndices = []
    }

    /// Drops the fetched list/selection and cancels any
    /// in-flight fetch. Called when the sheet input
    /// changes to a different torrent.
    func clearTorrentFileSelection() {
        torrentFileListGeneration += 1
        torrentFileListTask?.cancel()
        torrentFileListTask = nil
        torrentFileListInput = nil
        torrentFileList = []
        torrentSelectedFileIndices = []
        torrentFileListLoading = false
        torrentFileListError = nil
    }

    /// Returns true when the job started; false
    /// keeps the sheet open with torrentSheetError
    /// inline (concurrency cap included).
    @discardableResult
    func startTorrentDownload() -> Bool {
        let source: TorrentSource
        do {
            source = try TorrentSource.parse(torrentInputString)
        } catch {
            torrentSheetError = "\(error)"
            return false
        }
        if case .torrentFile(let fileURL) = source,
           let problem = Self.torrentFileSizeProblem(
               at: fileURL
           ) {
            torrentSheetError = problem
            return false
        }
        var selectedFileIndices: [Int]?
        let input = torrentInputString.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if !torrentFileList.isEmpty,
           torrentFileListInput == input {
            if torrentSelectedFileIndices.isEmpty {
                torrentSheetError = "Select at least one "
                    + "file, or clear the file list by "
                    + "editing the magnet/.torrent input "
                    + "to download everything."
                return false
            }
            if torrentSelectedFileIndices.count
                < torrentFileList.count {
                selectedFileIndices =
                    torrentSelectedFileIndices.sorted()
            }
        }
        let seedMinutes = torrentSeedAfterComplete
            ? Self.torrentSeedMinutes : 0
        if let reason = startTorrent(
            source: source,
            destinationBase: torrentDestination,
            seedMinutes: seedMinutes,
            selectedFileIndices: selectedFileIndices
        ) {
            torrentSheetError = reason
            return false
        }
        torrentSheetError = nil
        torrentInputString = ""
        torrentSeedAfterComplete = false
        return true
    }

    /// Starts one torrent job. Returns nil on success or
    /// the reason it did not start (Phase 14: shared by
    /// the Torrent sheet and batch add).
    /// `destinationBase` is before auto-categorization.
    @discardableResult
    func startTorrent(
        source: TorrentSource,
        destinationBase: URL,
        seedMinutes: Int,
        categorize: Bool? = nil,
        selectedFileIndices: [Int]? = nil
    ) -> String? {
        guard torrentTools.canDownload else {
            return "aria2c is not installed. "
                + "Install it with: "
                + TorrentTool.aria2c.installCommand
        }
        guard torrentJobs.filter(\.isRunning).count
            < Self.maxConcurrentTorrentJobs else {
            return "Already running "
                + "\(Self.maxConcurrentTorrentJobs) torrent "
                + "downloads. Wait for one to finish."
        }
        let destination = DownloadCategorizer
            .destination(
                base: destinationBase, category: .torrents,
                categorize: categorize ?? settingsCategorize
            )
        ensureDirectory(destination)
        let job = TorrentJob(
            id: UUID(),
            source: source,
            destinationDirectory: destination,
            seedMinutes: seedMinutes,
            title: source.displayTitle,
            selectedFileIndices: selectedFileIndices
        )
        torrentJobs.insert(job, at: 0)
        let downloader = TorrentDownloader(tools: torrentTools)
        torrentDownloaders[job.id] = downloader
        let request = TorrentRequest(
            source: source,
            destinationDirectory: destination,
            seedMinutes: seedMinutes,
            // Phase 24: schedule-aware effective cap.
            speedLimitBytesPerSecond:
                effectiveSpeedLimitBytesPerSecond,
            selectedFileIndices: selectedFileIndices
        )
        torrentTasks[job.id] = Task { [weak self] in
            for await event in downloader.events(for: request) {
                self?.applyTorrentEvent(event, jobID: job.id)
            }
            self?.torrentDownloaders[job.id] = nil
            self?.torrentTasks[job.id] = nil
            self?.updateDockBadge()
        }
        updateDockBadge()
        savePersistedJobs()
        showAddedFeedbackIfHidden(
            kind: .torrents, label: job.title
        )
        return nil
    }

    private func applyTorrentEvent(
        _ event: TorrentEvent,
        jobID: UUID
    ) {
        guard let index = torrentJobs.firstIndex(
            where: { $0.id == jobID }
        ) else { return }
        // Phase 34: never resurrect a terminal job
        // (see applyMediaEvent).
        guard torrentJobs[index].isRunning else { return }
        if case .progress = event {
            let now = Date()
            if let last = lastTorrentProgressAt[jobID],
               now.timeIntervalSince(last) < 0.25 {
                pendingTorrentProgress[jobID] = event
                if torrentProgressFlush[jobID] == nil {
                    torrentProgressFlush[jobID] = Task {
                        [weak self] in
                        try? await Task.sleep(
                            for: .milliseconds(250)
                        )
                        guard !Task.isCancelled,
                              let self
                        else { return }
                        self.torrentProgressFlush[jobID] =
                            nil
                        if let pending = self
                            .pendingTorrentProgress
                            .removeValue(forKey: jobID) {
                            self.lastTorrentProgressAt[jobID] =
                                nil
                            self.applyTorrentEvent(
                                pending, jobID: jobID
                            )
                        }
                    }
                }
                return
            }
            lastTorrentProgressAt[jobID] = now
        }
        // Phase 34 (#6): see applyMediaEvent.
        if case .progress = event {
        } else {
            pendingTorrentProgress[jobID] = nil
            torrentProgressFlush[jobID]?.cancel()
            torrentProgressFlush[jobID] = nil
            lastTorrentProgressAt[jobID] = nil
        }
        if event.isTerminal {
            cancellingJobIDs.remove(jobID)
        }
        var job = torrentJobs[index]
        var downloadJustCompleted = false
        // Phase 24: persist on persisted-field change
        // only (see applyMediaEvent).
        let persistedBefore = (
            job.state,
            job.title,
            job.filePath,
            job.errorMessage,
            job.completedAt
        )
        switch event {
        case .progress(let percent, let downloaded, let total,
                       let peers, let seeds,
                       let downloadSpeed, let uploadSpeed,
                       let eta):
            // Phase 22 (M7): tool numbers are untrusted.
            job.percent =
                Self.clampedPercent(percent)
            job.downloadedText =
                Self.cappedToolText(downloaded)
            job.totalText =
                Self.cappedToolText(total)
            job.peers = peers.map {
                min(max($0, 0), 1_000_000)
            }
            job.seeds = seeds.map {
                min(max($0, 0), 1_000_000)
            }
            job.downloadSpeedText =
                Self.cappedToolText(downloadSpeed)
            job.uploadSpeedText =
                Self.cappedToolText(uploadSpeed)
            job.etaText =
                Self.cappedToolText(eta)
            if job.percent == nil {
                job.statusText =
                    "Fetching metadata…"
            } else if job.percent == 100,
                      job.seedMinutes > 0 {
                job.statusText = "Seeding…"
            } else {
                job.statusText = nil
            }
        case .file(let path):
            job.filePath =
                Self.containedToolPath(
                    path,
                    in: job
                        .destinationDirectory
                )
            job.title = URL(
                fileURLWithPath: path
            ).lastPathComponent
        case .downloadComplete(let path):
            downloadJustCompleted = true
            job.filePath =
                Self.containedToolPath(
                    path,
                    in: job
                        .destinationDirectory
                )
            job.title = URL(
                fileURLWithPath: path
            ).lastPathComponent
            job.percent = 100
            job.statusText =
                job.seedMinutes > 0
                ? "Seeding…" : nil
        case .error(let message):
            job.errorMessage = message
        case .finished(let filePath):
            job.state = .completed
            job.percent = 100
            job.statusText = nil
            job.downloadSpeedText = nil
            job.uploadSpeedText = nil
            job.etaText = nil
            if let filePath {
                // Phase 23 containment, as for media:
                // outside paths clear filePath; the job
                // still completes and terminal quarantine/
                // extract only run on a kept path.
                job.filePath =
                    Self.containedToolPath(
                        filePath,
                        in: job
                            .destinationDirectory
                    )
                job.title = URL(
                    fileURLWithPath: filePath
                ).lastPathComponent
            } else if let stale =
                job.filePath {
                job.filePath =
                    Self.containedToolPath(
                        stale,
                        in: job
                            .destinationDirectory
                    )
            }
        case .failed(let message):
            job.state = .failed
            job.errorMessage = message
            job.statusText = nil
        case .cancelled:
            job.state = .cancelled
            job.statusText = nil
        }
        // Stamp completion BEFORE storing back, as in
        // applyMediaEvent, so it is persisted.
        if event.isTerminal, job.state == .completed {
            job.completedAt = Date()
        }
        torrentJobs[index] = job
        if downloadJustCompleted, !event.isTerminal {
            // Phase 34 (Pass 1): download finished,
            // seeding starting — quarantine NOW, not
            // when seeding eventually ends; the user
            // may open the file while it seeds. (With
            // seeding off the terminal event follows
            // and marks again, idempotently.)
            quarantineDownloadedFiles(
                in: job.destinationDirectory,
                since: job.createdAt,
                primary: job.filePath
            )
        }
        if event.isTerminal {
            scheduleJobCleanup(jobID: jobID, media: false)
            // Phase 34 (Pass 1): every terminal state,
            // filePath or not; notify/extract after
            // marking. Torrent filePath may be a
            // directory (multi-file torrent) — that
            // folder is walked unfiltered as job scope;
            // extractArchiveIfEnabled skips directories.
            let completed = job.state == .completed
            let failed = job.state == .failed
            let title = job.title
            let errorMessage = job.errorMessage
            let filePath = job.filePath
            let destination = job.destinationDirectory
            quarantineDownloadedFiles(
                in: destination,
                since: job.createdAt,
                primary: filePath
            ) { [weak self] in
                guard let self else { return }
                self.notifyJobTerminal(
                    kind: "torrent", id: jobID,
                    title: title,
                    completed: completed,
                    failed: failed,
                    errorMessage: errorMessage
                )
                if completed, let filePath {
                    self.extractArchiveIfEnabled(
                        fileURL: URL(
                            fileURLWithPath: filePath
                        ),
                        in: destination,
                        key: Self.notifyKey(
                            kind: "torrent", id: jobID,
                            completed: true
                        )
                    )
                }
            }
            updateDockBadge()
        }
        if persistedBefore != (
            job.state,
            job.title,
            job.filePath,
            job.errorMessage,
            job.completedAt
        ) {
            savePersistedJobs()
        }
    }

    func cancelTorrent(id: UUID) {
        guard torrentJobs.contains(
            where: { $0.id == id && $0.isRunning }
        ), !cancellingJobIDs.contains(id)
        else { return }
        cancellingJobIDs.insert(id)
        torrentDownloaders[id]?.cancel()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled, let self,
                  self.cancellingJobIDs.contains(id),
                  let index = self.torrentJobs.firstIndex(
                      where: { $0.id == id && $0.isRunning }
                  )
            else { return }
            self.cancellingJobIDs.remove(id)
            self.torrentJobs[index].state = .cancelled
            self.torrentJobs[index].statusText =
                "Cancel did not stop aria2; "
                + "marked cancelled"
            // Phase 34: cancel event task + pending
            // progress (see media watchdog).
            self.torrentProgressFlush[id]?.cancel()
            self.torrentProgressFlush[id] = nil
            self.pendingTorrentProgress[id] = nil
            self.lastTorrentProgressAt[id] = nil
            self.torrentDownloaders[id] = nil
            self.torrentTasks[id]?.cancel()
            self.torrentTasks[id] = nil
            let job = self.torrentJobs[index]
            self.quarantineDownloadedFiles(
                in: job.destinationDirectory,
                since: job.createdAt,
                primary: job.filePath
            )
            // The tool may still be writing after the
            // mark above; one delayed re-mark covers
            // files it finishes in the next minute
            // (late events are guard-blocked, so this
            // is the last quarantine this job gets).
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                self?.quarantineDownloadedFiles(
                    in: job.destinationDirectory,
                    since: job.createdAt,
                    primary: job.filePath
                )
            }
            self.savePersistedJobs()
            self.updateDockBadge()
            self.presentAlert("A torrent did not stop "
                + "when cancelled and was marked "
                + "cancelled. aria2 may still be "
                + "finishing in the background — check "
                + "before assuming seeding stopped.")
        }
    }

    /// Removes a finished/interrupted torrent job from
    /// the list (files kept, including any .aria2
    /// control file).
    func removeTorrent(id: UUID) {
        torrentJobs.removeAll { $0.id == id && !$0.isRunning }
        savePersistedJobs()
    }

    func revealTorrent(_ job: TorrentJob) {
        if let filePath = job.filePath,
           Self.containedToolPath(
               filePath, in: job.destinationDirectory
           ) != nil,
           FileManager.default.fileExists(atPath: filePath) {
            NSWorkspace.shared.activateFileViewerSelecting(
                [URL(fileURLWithPath: filePath)]
            )
        } else {
            NSWorkspace.shared.open(job.destinationDirectory)
        }
    }

    func openTorrent(_ job: TorrentJob) {
        guard let filePath = job.filePath,
              Self.containedToolPath(
                  filePath, in: job.destinationDirectory
              ) != nil
        else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: filePath))
    }

    // MARK: Phase 12 destinations

    /// Add-sheet destination after auto-categorization
    /// (by URL extension). Equals the chosen folder when
    /// categorization is off.
    func effectiveAddDestination() -> URL {
        // Batch add categorizes per link; the preview
        // uses the first web link (the sheet says so).
        // Same helper as submit (Phase 15), so the
        // preview cannot disagree with where the file
        // actually lands.
        let firstWeb = addSheetLinks.first {
            $0.kind == .web
        }
        guard let url = firstWeb.flatMap({
            URL(string: $0.value)
        }) else {
            // No web link yet: nothing to categorize by.
            return DownloadCategorizer.destination(
                base: addDestination, category: .other,
                categorize: settingsCategorize
            )
        }
        return DownloadCategorizer.destination(
            base: addDestination, url: url,
            categorize: settingsCategorize
        )
    }

    func effectiveMediaDestination() -> URL {
        DownloadCategorizer.destination(
            base: mediaDestination, category: .media,
            categorize: settingsCategorize
        )
    }

    func effectiveTorrentDestination() -> URL {
        DownloadCategorizer.destination(
            base: torrentDestination, category: .torrents,
            categorize: settingsCategorize
        )
    }

    private func ensureDirectory(_ url: URL) {
        try? FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true
        )
    }

    // MARK: Clear completed + history export (Phase 12)

    private static func isTerminal(
        _ state: StoredDownloadState
    ) -> Bool {
        switch state {
        case .completed, .failed, .cancelled: return true
        default: return false
        }
    }

    var hasTerminalItems: Bool {
        // Phase 24: interrupted jobs are not terminal
        // for clearing — they are resumable work and
        // Clear Completed must not silently drop them.
        rows.contains { Self.isTerminal($0.record.state) }
            || mediaJobs.contains {
                $0.state == .completed
                    || $0.state == .failed
                    || $0.state == .cancelled
            }
            || torrentJobs.contains {
                $0.state == .completed
                    || $0.state == .failed
                    || $0.state == .cancelled
            }
    }

    /// Removes all terminal records/jobs from the lists.
    /// Downloaded files are kept.
    func clearCompleted() {
        // Read-only (M4): regular records belong to the
        // owning process; own media/torrent jobs clear.
        if let engine, !databaseReadOnly {
            for row in rows
            where Self.isTerminal(row.record.state) {
                try? engine.remove(id: row.record.id)
            }
        }
        mediaJobs.removeAll {
            $0.state == .completed
                || $0.state == .failed
                || $0.state == .cancelled
        }
        torrentJobs.removeAll {
            $0.state == .completed
                || $0.state == .failed
                || $0.state == .cancelled
        }
        savePersistedJobs()
        refresh()
    }

    /// Exports download history as CSV via a save panel.
    func exportHistory() {
        var entries: [HistoryEntry] = rows.map { row in
            let record = row.record
            return HistoryEntry(
                filename: Self.displayClean(record.filename),
                url: record.url,
                state: Self.stateLabel(record.state),
                sizeBytes: record.totalBytes
                    ?? (row.downloadedBytes > 0
                        ? row.downloadedBytes : nil),
                completedDate: record.state == .completed
                    ? record.updatedAt : nil,
                destination: Self.displayClean(
                    record.finalPath
                        ?? record.destinationDirectory
                )
            )
        }
        entries += mediaJobs.map { job in
            HistoryEntry(
                filename: Self.displayClean(job.title),
                url: job.urlString,
                state: Self.jobStateLabel(job.state),
                completedDate: job.completedAt,
                destination: Self.displayClean(
                    job.filePath
                        ?? job.destinationDirectory.path
                )
            )
        }
        entries += torrentJobs.map { job in
            HistoryEntry(
                filename: Self.displayClean(job.title),
                // Phase 34 (#15): magnets export as
                // xt-only (dn/tr stay out of the CSV).
                url: Self.exportTorrentURL(job.source),
                state: Self.jobStateLabel(job.state),
                completedDate: job.completedAt,
                destination: Self.displayClean(
                    job.filePath
                        ?? job.destinationDirectory.path
                )
            )
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "fluxora-history.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.prompt = "Export"
        // Phase 34 (#11): modal panels count for the
        // sheet gate + clipboard watch (the 1 s timer
        // fires in .common mode during runModal).
        modalPanelOpen = true
        let response = panel.runModal()
        modalPanelOpen = false
        pumpSheetQueue()
        guard response == .OK,
              let url = panel.url else { return }
        do {
            try HistoryCSV.build(entries: entries).write(
                to: url, atomically: true, encoding: .utf8
            )
        } catch {
            alertMessage =
                "Could not export history: \(error)"
        }
    }

    private static func stateLabel(
        _ state: StoredDownloadState
    ) -> String {
        switch state {
        case .queued: return "queued"
        case .downloading: return "downloading"
        case .paused: return "paused"
        case .verifying: return "verifying"
        case .completed: return "completed"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    private static func jobStateLabel(
        _ state: MediaJob.State
    ) -> String {
        switch state {
        case .running: return "running"
        case .interrupted: return "interrupted"
        case .completed: return "completed"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    private static func jobStateLabel(
        _ state: TorrentJob.State
    ) -> String {
        switch state {
        case .running: return "running"
        case .interrupted: return "interrupted"
        case .completed: return "completed"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    // MARK: Persisted media/torrent jobs (Phase 24)

    /// `~/Library/Application Support/Fluxora/jobs.json`
    /// (same folder as the download database). The file
    /// holds full media URLs/magnets verbatim — Resume
    /// needs them — so it is written 0600.
    static var persistedJobsURL: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support",
                isDirectory: true
            )
        return support
            .appendingPathComponent(
                "Fluxora", isDirectory: true
            )
            .appendingPathComponent("jobs.json")
    }

    private static func persistedState(
        _ state: MediaJob.State
    ) -> PersistedJobState {
        switch state {
        case .running: return .running
        case .interrupted: return .interrupted
        case .completed: return .completed
        case .failed: return .failed
        case .cancelled: return .cancelled
        }
    }

    private static func persistedState(
        _ state: TorrentJob.State
    ) -> PersistedJobState {
        switch state {
        case .running: return .running
        case .interrupted: return .interrupted
        case .completed: return .completed
        case .failed: return .failed
        case .cancelled: return .cancelled
        }
    }

    /// Atomic save on every persisted-field change and
    /// on quit. Failures are silent (best-effort: the
    /// in-memory list is unaffected and the next change
    /// retries) — a jobs file must never block a
    /// download. Cap/sanitize policy is in
    /// FluxoraOrganize `JobPersistence`.
    func savePersistedJobs() {
        let file = PersistedJobsFile(
            media: mediaJobs.map { job in
                PersistedMediaJob(
                    id: job.id,
                    urlString: job.urlString,
                    formatRawValue: job.format.rawValue,
                    playlist: job.playlist,
                    destinationPath:
                        job.destinationDirectory.path,
                    title: job.title,
                    state: Self.persistedState(job.state),
                    filePath: job.filePath,
                    errorMessage: job.errorMessage,
                    completedAt: job.completedAt,
                    createdAt: job.createdAt
                )
            },
            torrents: torrentJobs.map { job in
                let kind: String
                switch job.source {
                case .magnet: kind = "magnet"
                case .torrentFile: kind = "torrentFile"
                case .remoteTorrentFile:
                    kind = "remoteTorrentFile"
                }
                // NOTE: seedMinutes is deliberately not
                // persisted (see PersistedTorrentJob).
                return PersistedTorrentJob(
                    id: job.id,
                    sourceKind: kind,
                    sourceValue: job.source.aria2Argument,
                    destinationPath:
                        job.destinationDirectory.path,
                    title: job.title,
                    state: Self.persistedState(job.state),
                    filePath: job.filePath,
                    errorMessage: job.errorMessage,
                    completedAt: job.completedAt,
                    selectedFileIndices:
                        job.selectedFileIndices,
                    createdAt: job.createdAt
                )
            }
        )
        guard let data = try? JobPersistence.encode(file)
        else { return }
        let url = Self.persistedJobsURL
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // Phase 34 (#10): attributes above apply only
        // on creation; tighten an existing folder too,
        // BEFORE the atomic write, so the temp file
        // (default 0644) is never reachable by other
        // users while it holds full URLs/magnets.
        // Skip a symlinked folder (not ours to chmod).
        let dirType = (try? FileManager.default
            .attributesOfItem(atPath: directory.path))?[
                .type
            ] as? FileAttributeType
        if dirType != .typeSymbolicLink {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700],
                ofItemAtPath: directory.path
            )
        }
        // .atomic = write temp + rename: a crash
        // mid-save leaves the previous file intact.
        guard (try? data.write(
            to: url, options: [.atomic]
        )) != nil else { return }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    /// Restores jobs at launch. Corrupt/missing file =
    /// no jobs (never a launch blocker; the corrupt
    /// file is left in place until the first save
    /// replaces it). Running-at-quit returns
    /// `.interrupted`; nothing auto-starts; torrent
    /// seeding is always restored OFF. Entries whose
    /// source no longer parses are dropped.
    private func restorePersistedJobs() {
        // Phase 32: cap the read before decode — a
        // corrupt/hostile jobs.json must not be loaded
        // unbounded into memory at launch.
        let url = Self.persistedJobsURL
        let size = (try? url.resourceValues(
            forKeys: [.fileSizeKey]
        ))?.fileSize ?? 0
        guard size <= 4 * 1024 * 1024,
              let data = try? Data(contentsOf: url),
              data.count <= 4 * 1024 * 1024,
              let file = JobPersistence.decode(data)
        else { return }
        mediaJobs = file.media.compactMap { saved in
            // Phase 34 (#10): destination must be an
            // absolute path; a relative/empty value
            // would resolve against the process cwd
            // on Resume. Drop the entry.
            guard saved.destinationPath.hasPrefix("/")
            else { return nil }
            let destination = URL(
                fileURLWithPath: saved.destinationPath,
                isDirectory: true
            )
            var job = MediaJob(
                id: saved.id,
                urlString: saved.urlString,
                format: MediaFormat(
                    rawValue: saved.formatRawValue
                ) ?? .bestVideo,
                destinationDirectory: destination,
                title: saved.title
            )
            job.playlist = saved.playlist
            job.createdAt = saved.createdAt
            job.state = Self.mediaState(
                saved.state.restored
            )
            job.errorMessage = saved.errorMessage
            job.completedAt = saved.completedAt
            // Re-validate containment on restore: the
            // file is user-editable, and Open/Reveal
            // must never act outside the destination.
            job.filePath = saved.filePath.flatMap {
                Self.containedToolPath(
                    $0, in: destination
                )
            }
            if job.state == .completed {
                job.percent = 100
            }
            return job
        }
        torrentJobs = file.torrents.compactMap { saved in
            // Phase 34 (#10): see media restore above.
            guard saved.destinationPath.hasPrefix("/")
            else { return nil }
            guard let source = Self.restoredTorrentSource(
                kind: saved.sourceKind,
                value: saved.sourceValue
            ) else { return nil }
            let destination = URL(
                fileURLWithPath: saved.destinationPath,
                isDirectory: true
            )
            var job = TorrentJob(
                id: saved.id,
                source: source,
                destinationDirectory: destination,
                // Seeding OFF on restore, always.
                seedMinutes: 0,
                title: saved.title,
                selectedFileIndices:
                    saved.selectedFileIndices
            )
            job.createdAt = saved.createdAt
            job.state = Self.torrentState(
                saved.state.restored
            )
            job.errorMessage = saved.errorMessage
            job.completedAt = saved.completedAt
            job.filePath = saved.filePath.flatMap {
                Self.containedToolPath(
                    $0, in: destination
                )
            }
            job.statusText = job.state == .interrupted
                ? "Interrupted — Resume to continue"
                : nil
            if job.state == .completed {
                job.percent = 100
            }
            return job
        }
    }

    private static func mediaState(
        _ state: PersistedJobState
    ) -> MediaJob.State {
        switch state {
        case .running, .interrupted: return .interrupted
        case .completed: return .completed
        case .failed: return .failed
        case .cancelled: return .cancelled
        }
    }

    private static func torrentState(
        _ state: PersistedJobState
    ) -> TorrentJob.State {
        switch state {
        case .running, .interrupted: return .interrupted
        case .completed: return .completed
        case .failed: return .failed
        case .cancelled: return .cancelled
        }
    }

    /// Rebuilds a TorrentSource from its persisted
    /// form. Magnets re-parse (invalid = drop entry);
    /// a local .torrent path is kept even if the file
    /// moved (Resume reports it missing instead of
    /// the job vanishing); remote links must still
    /// validate as http/https.
    private static func restoredTorrentSource(
        kind: String, value: String
    ) -> TorrentSource? {
        switch kind {
        case "magnet":
            return (try? MagnetLinkParser.parse(value))
                .map(TorrentSource.magnet)
        case "torrentFile":
            guard value.hasPrefix("/") else { return nil }
            return .torrentFile(
                URL(fileURLWithPath: value)
            )
        case "remoteTorrentFile":
            guard let url = try? SequentialDownloadEngine
                .validate(urlString: value)
            else { return nil }
            return .remoteTorrentFile(url)
        default:
            return nil
        }
    }

    /// Resume an interrupted media job: re-run the
    /// same request into the same folder (categorize
    /// already applied when first started). The old
    /// entry is replaced only on successful start.
    func resumeMedia(id: UUID) {
        guard let job = mediaJobs.first(
            where: { $0.id == id }
        ), job.state == .interrupted
            || job.state == .failed
            || job.state == .cancelled else { return }
        mediaTools = ToolDiscovery.discover()
        guard let url = try? SequentialDownloadEngine
            .validate(urlString: job.urlString)
        else {
            alertMessage = "Saved media link is no "
                + "longer valid: "
                + Self.displayRedactedURL(job.urlString)
            return
        }
        if let reason = startMedia(
            url: url,
            destinationBase: job.destinationDirectory,
            format: job.format,
            playlist: job.playlist,
            categorize: false
        ) {
            alertMessage = reason
            return
        }
        mediaJobs.removeAll { $0.id == id }
        savePersistedJobs()
    }

    /// Resume an interrupted torrent job. Seeding is
    /// forced OFF here regardless of how the original
    /// job was started (it is not persisted at all).
    func resumeTorrent(id: UUID) {
        guard let job = torrentJobs.first(
            where: { $0.id == id }
        ), job.state == .interrupted
            || job.state == .failed
            || job.state == .cancelled else { return }
        torrentTools = TorrentToolDiscovery.discover()
        if case .torrentFile(let fileURL) = job.source,
           !FileManager.default.fileExists(
               atPath: fileURL.path
           ) {
            alertMessage = "The .torrent file is no "
                + "longer at \(fileURL.path). Re-add "
                + "the torrent to resume it."
            return
        }
        if let reason = startTorrent(
            source: job.source,
            destinationBase: job.destinationDirectory,
            seedMinutes: 0,
            categorize: false,
            selectedFileIndices: job.selectedFileIndices
        ) {
            alertMessage = reason
            return
        }
        torrentJobs.removeAll { $0.id == id }
        savePersistedJobs()
    }

    // MARK: Tool version check (Phase 24)

    /// Probes yt-dlp/ffmpeg/aria2c versions once at
    /// launch and publishes stale-tool warnings
    /// (floors + parsing in FluxoraOrganize). Also
    /// populates the sheet version labels and the
    /// yt-dlp fast-mode gate version, so those are
    /// correct before any sheet opens. Advisory
    /// only: no auto-update, no blocking.
    private func checkToolVersions() {
        let media = mediaTools
        let torrent = torrentTools
        Task { [weak self] in
            var ytDlpBanner: String?
            var ffmpegBanner: String?
            var aria2Banner: String?
            if let ytDlp = media.ytDlp {
                ytDlpBanner = await ToolDiscovery
                    .version(of: ytDlp)
            }
            if let ffmpeg = media.ffmpeg {
                ffmpegBanner = await ToolDiscovery
                    .version(of: ffmpeg)
            }
            if let aria2c = torrent.aria2c {
                aria2Banner = await TorrentToolDiscovery
                    .version(of: aria2c)
            }
            guard let self else { return }
            if let ytDlpBanner {
                self.mediaToolVersion = ytDlpBanner
                // Phase 22 (H2) fast-mode gate.
                self.mediaTools.ytDlpVersion = ytDlpBanner
            }
            self.ffmpegToolVersion = ffmpegBanner
            if let aria2Banner {
                self.torrentToolVersion = aria2Banner
            }
            self.toolVersionWarnings =
                ToolVersionCheck.warnings(
                    ytDlpBanner: ytDlpBanner,
                    aria2Banner: aria2Banner,
                    ffmpegBanner: ffmpegBanner
                )
        }
    }

    // MARK: DNS pre-warm (Phase 24)

    /// Submit-time DNS pre-warm via the engine helper
    /// (`DNSPrewarm.prewarmInBackground`, chunk B):
    /// resolve-only, skips localhost/private/
    /// non-canonical hosts, failures swallowed.
    ///
    /// Deliberately NOT on paste/typing: the engine
    /// contract forbids it (a DNS query reveals the
    /// host to the resolver before the user has
    /// committed to the download), and enqueue()
    /// already pre-warms regular downloads. This
    /// submit-time call covers the batch media/
    /// torrent links enqueue never sees. See
    /// NOTES-C.md for the task-wording conflict.
    private func prewarmAddSheetLinks() {
        var urls = addSheetLinks
            .filter { $0.kind == .web }
            .compactMap { URL(string: $0.value) }
        if let mirror = URL(
            string: addMirrorURLString.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
        ), mirror.scheme == "http"
            || mirror.scheme == "https" {
            urls.append(mirror)
        }
        DNSPrewarm.prewarmInBackground(urls: urls)
    }

    // MARK: Download detail (Phase 24)

    /// Opens the detail sheet for a regular download.
    /// Segment count is one store query, snapshotted
    /// here; everything else reads live from `rows`.
    func openDetail(row: DownloadRow) {
        presentSheet(.detail) { [weak self] in
            self?.detailRowID = row.id
            // segmentsUsed: 0 = adaptive/not planned.
            self?.detailSegmentCount =
                row.record.segmentsUsed
        }
    }

    /// Live row for the detail sheet, nil once the
    /// download is removed.
    var detailRow: DownloadRow? {
        guard let detailRowID else { return nil }
        return rows.first { $0.id == detailRowID }
    }

    // MARK: Finder integration

    func revealInFinder(_ record: DownloadRecord) {
        // Phase 34: containment at action time, as
        // media/torrent already did — a finalPath
        // outside the destination (corrupt/hostile
        // store row) falls back to the folder.
        if let finalPath = record.finalPath,
           Self.containedToolPath(
               finalPath,
               in: URL(
                   fileURLWithPath:
                       record.destinationDirectory,
                   isDirectory: true
               )
           ) != nil,
           FileManager.default.fileExists(atPath: finalPath) {
            NSWorkspace.shared.activateFileViewerSelecting(
                [URL(fileURLWithPath: finalPath)]
            )
        } else {
            NSWorkspace.shared.open(
                URL(
                    fileURLWithPath: record.destinationDirectory,
                    isDirectory: true
                )
            )
        }
    }

    func openFile(_ record: DownloadRecord) {
        // Phase 34: never open outside the destination.
        guard let finalPath = record.finalPath,
              Self.containedToolPath(
                  finalPath,
                  in: URL(
                      fileURLWithPath:
                          record.destinationDirectory,
                      isDirectory: true
                  )
              ) != nil
        else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: finalPath))
    }

    /// Default destination for the Add sheet: ~/Downloads.
    static var defaultDestination: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads", isDirectory: true)
    }
}

/// Menu-bar mini mode (Phase 15): an NSStatusItem showing
/// a download icon, the active-download count, and the
/// combined regular-download speed while anything is
/// running. AppKit directly rather than SwiftUI
/// MenuBarExtra, keeping to APIs known to compile under
/// Command Line Tools with no SwiftUI macros.
///
/// Installed lazily by AppModel on its first refresh —
/// AppModel is created as a @StateObject before NSApp has
/// finished launching, so init is too early for
/// NSStatusBar. If creation fails (no button), the item
/// is removed and never retried; the app works as before.
/// The controller is retained by AppModel for the app's
/// lifetime, which keeps the status item alive.
final class StatusItemController: NSObject,
    NSMenuDelegate
{
    private var statusItem: NSStatusItem?
    private var installAttempted = false
    // Menu actions hop back to the main actor through
    // these handlers; the controller itself is not
    // actor-isolated because @objc menu actions are
    // dispatched by AppKit (on the main thread).
    private var onOpen: (@MainActor @Sendable () -> Void)?
    private var onPauseAll:
        (@MainActor @Sendable () -> Void)?
    private var onResumeAll:
        (@MainActor @Sendable () -> Void)?
    private var canPause: (@MainActor @Sendable () -> Bool)?
    private var canResume: (@MainActor @Sendable () -> Bool)?
    /// Phase 24: active-download lines shown at the
    /// top of the menu. Written on the main actor in
    /// update(); read in menuNeedsUpdate, which AppKit
    /// also calls on the main thread — rebuilding only
    /// on open avoids disturbing a menu being tracked
    /// by the 500 ms refresh.
    private var activeLines: [String] = []

    @MainActor
    func installIfNeeded(model: AppModel) {
        guard !installAttempted else { return }
        installAttempted = true
        onOpen = { [weak model] in
            model?.openMainWindow()
        }
        // Same scope as the toolbar buttons: the regular
        // download queue (media/torrent jobs have their
        // own per-job cancel).
        onPauseAll = { [weak model] in model?.pauseAll() }
        onResumeAll = { [weak model] in model?.resumeAll() }
        canPause = { [weak model] in
            model?.canPauseDownloads ?? false
        }
        canResume = { [weak model] in
            model?.canResumeDownloads ?? false
        }
        let item = NSStatusBar.system.statusItem(
            withLength: NSStatusItem.variableLength
        )
        guard let button = item.button else {
            NSStatusBar.system.removeStatusItem(item)
            return
        }
        button.image = NSImage(
            systemSymbolName: "arrow.down.circle",
            accessibilityDescription: "Fluxora downloads"
        )
        button.image?.isTemplate = true
        button.imagePosition = .imageLeading
        button.font = NSFont.monospacedDigitSystemFont(
            ofSize: NSFont.systemFontSize, weight: .regular
        )
        button.toolTip = "Fluxora"
        let menu = makeMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    /// Idle shows just the icon; active adds
    /// " count · speed" (speed omitted when no regular
    /// download is reporting one).
    @MainActor
    func update(
        activeCount: Int,
        speedText: String?,
        activeLines: [String] = []
    ) {
        // Phase 34 (#14): assign only on change —
        // this runs every refresh poll.
        if self.activeLines != activeLines {
            self.activeLines = activeLines
        }
        guard let button = statusItem?.button else { return }
        let title: String
        let toolTip: String
        if activeCount > 0 {
            title = " \(activeCount)"
                + (speedText.map { " · \($0)" } ?? "")
            toolTip = "Fluxora — \(activeCount) "
                + "active download"
                + (activeCount == 1 ? "" : "s")
                + (speedText.map { ", \($0)" } ?? "")
        } else {
            title = ""
            toolTip = "Fluxora — no active downloads"
        }
        if button.title != title { button.title = title }
        if button.toolTip != toolTip {
            button.toolTip = toolTip
        }
    }

    /// Phase 24: rebuild just before the menu opens
    /// so the active lines are current without the
    /// refresh poll mutating a tracked menu.
    func menuNeedsUpdate(_ menu: NSMenu) {
        // Phase 34 (#8): auto-enable re-enabled
        // pause/resume via target/action, ignoring
        // isEnabled set in makeActionItems.
        menu.autoenablesItems = false
        menu.removeAllItems()
        if activeLines.isEmpty {
            let idle = NSMenuItem(
                title: "No active downloads",
                action: nil, keyEquivalent: ""
            )
            idle.isEnabled = false
            menu.addItem(idle)
        } else {
            for line in activeLines {
                let item = NSMenuItem(
                    title: line,
                    action: nil, keyEquivalent: ""
                )
                item.isEnabled = false
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        for item in makeActionItems() {
            menu.addItem(item)
        }
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false // Phase 34 (#8)
        for item in makeActionItems() {
            menu.addItem(item)
        }
        return menu
    }

    private func makeActionItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        items.append(menuItem(
            "Open Fluxora",
            action: #selector(openFluxora)
        ))
        items.append(.separator())
        // Honest scope (Phase 32): regular downloads
        // only; disabled when none can pause/resume
        // (e.g. only media/torrent running).
        let pauseItem = menuItem(
            "Pause Downloads",
            action: #selector(pauseAll)
        )
        let pauseCheck = canPause
        pauseItem.isEnabled = MainActor.assumeIsolated {
            pauseCheck?() ?? false
        }
        items.append(pauseItem)
        let resumeItem = menuItem(
            "Resume Downloads",
            action: #selector(resumeAll)
        )
        let resumeCheck = canResume
        resumeItem.isEnabled = MainActor.assumeIsolated {
            resumeCheck?() ?? false
        }
        items.append(resumeItem)
        items.append(.separator())
        let quit = menuItem(
            "Quit Fluxora",
            action: #selector(quitFluxora)
        )
        quit.keyEquivalent = "q"
        items.append(quit)
        return items
    }

    private func menuItem(
        _ title: String, action: Selector
    ) -> NSMenuItem {
        let item = NSMenuItem(
            title: title, action: action, keyEquivalent: ""
        )
        item.target = self
        return item
    }

    // No deinit: controller lives for app lifetime;
    // Swift 6 sending rules block statusItem cleanup
    // from nonisolated deinit.

    @objc private func openFluxora() {
        let handler = onOpen
        Task { @MainActor in handler?() }
    }

    @objc private func pauseAll() {
        let handler = onPauseAll
        Task { @MainActor in handler?() }
    }

    @objc private func resumeAll() {
        let handler = onResumeAll
        Task { @MainActor in handler?() }
    }

    @objc private func quitFluxora() {
        Task { @MainActor in NSApp.terminate(nil) }
    }
}

/// Phase 22 (M10): live extractor processes, so app
/// termination can kill them instead of leaving ditto/
/// tar/7z running orphaned. `@unchecked Sendable`
/// justification: the dictionary is lock-guarded;
/// `Process` references are only terminated/queried.
final class ExtractionProcessRegistry: @unchecked Sendable {
    static let shared = ExtractionProcessRegistry()
    private let lock = NSLock()
    private var processes: [UUID: Process] = [:]

    func register(_ process: Process) -> UUID {
        let id = UUID()
        lock.lock()
        processes[id] = process
        lock.unlock()
        return id
    }

    func unregister(_ id: UUID) {
        lock.lock()
        processes[id] = nil
        lock.unlock()
    }

    func terminateAll() {
        lock.lock()
        let live = Array(processes.values)
        lock.unlock()
        // Phase 34 (#7): one shared grace deadline
        // for all extractors — the serial loop waited
        // up to 2 s PER process on the main thread
        // during willTerminate.
        AppModel.terminateProcessTrees(live)
    }
}

/// Phase 22 (M10): sink that keeps at most `cap`
/// bytes and discards the rest while still draining the
/// pipe. Phase 34: also tracks total bytes received
/// (`overflowed` when the producer sent more than the
/// cap — the archive-listing preflight fails closed
/// on it instead of validating a silently truncated
/// listing) and pipe EOF for async drains.
/// `@unchecked Sendable` justification: all state
/// is lock-guarded.
final class CappedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private let cap: Int
    private var stored = Data()
    private var totalReceived = 0
    private var eof = false

    init(cap: Int) {
        self.cap = cap
    }

    func append(_ chunk: Data) {
        lock.lock()
        totalReceived += chunk.count
        if stored.count < cap {
            stored.append(
                chunk.prefix(cap - stored.count)
            )
        }
        lock.unlock()
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    /// True once more than `cap` bytes arrived, i.e.
    /// `data` is a truncated prefix, not the whole
    /// output. Exactly `cap` bytes is not overflow.
    var overflowed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return totalReceived > cap
    }

    func markEOF() {
        lock.lock()
        eof = true
        lock.unlock()
    }

    var isEOF: Bool {
        lock.lock()
        defer { lock.unlock() }
        return eof
    }
}
