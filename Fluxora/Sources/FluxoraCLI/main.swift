import Darwin
import FluxoraCore
import FluxoraDiscover
import FluxoraEngine
import FluxoraMedia
import FluxoraTorrent
import FluxoraStore
import Foundation

// FluxoraCLI — internal development interface for exercising the
// core package, the Phase 5 persistent download engine, and the
// Phase 6 queue/scheduler before graphical integration.
//
// `self-check` verifies core logic only (no network). `download`
// performs a real persistent download through FluxoraEngine
// (segmented/resumable when safe and worthwhile, sequential
// otherwise) recorded in the FluxoraStore database.

enum CLIExit {
    static let ok: Int32 = 0
    static let usageError: Int32 = 64
    static let selfCheckFailed: Int32 = 70
    static let downloadFailed: Int32 = 70
    /// Paused via Ctrl-C; resume with `FluxoraCLI resume <id>`.
    /// (EX_TEMPFAIL: not an error, work remains.)
    static let paused: Int32 = 75
    /// Phase 22 (M4): another Fluxora process owns the
    /// database; retry after it exits. (EX_TEMPFAIL.)
    static let databaseInUse: Int32 = 75
    /// BUG-08: locking failed on the filesystem
    /// (permissions, symlink, ...); retrying will not
    /// help, so this is not EX_TEMPFAIL. (EX_CANTCREAT.)
    static let databaseError: Int32 = 73
}

extension Result {
    /// Whether this result is `.success`. (Small helper kept local
    /// so the CLI does not depend on newer stdlib Result members.)
    fileprivate var isOk: Bool {
        switch self {
        case .success: true
        case .failure: false
        }
    }
}

func printHelp() {
    print("""
    Fluxora CLI v1.16.2

    Usage:
      FluxoraCLI --help              Show this help
      FluxoraCLI --version          Print version
      FluxoraCLI self-check         Run core-logic self checks (no network, no downloads)
      FluxoraCLI range <start> <end>    Print the HTTP Range header for a half-open interval
      FluxoraCLI states <state>   List allowed next states for a download state
      FluxoraCLI download <url> [--to <directory>] [--sha256 <hex>]
                                  [--segments <n>] [--db <path>]
                                  Download a file, recorded in the
                                  database (default directory:
                                  ~/Downloads; default segments: adaptive,
                                  falling back to sequential when
                                  ranges are unavailable; small files
                                  use one resumable segment).
                                  Ctrl-C pauses (partial kept);
                                  Ctrl-C again cancels.
      FluxoraCLI list [--db <path>]     List recorded downloads
      FluxoraCLI resume <id> [--db <path>]
                                  Resume a paused download (id may be
                                  an unambiguous prefix). Ctrl-C pauses.
      FluxoraCLI cancel <id> [--db <path>]
                                  Cancel a paused download (partial deleted)
      FluxoraCLI remove <id> [--db <path>]
                                  Remove a completed/failed/cancelled
                                  record (completed file is kept)
      FluxoraCLI add <url> [<url> ...] [--to <directory>]
                                  [--sha256 <hex>] [--segments <n>]
                                  [--priority <n>]
                                  [--at <ISO8601|+90s|+5m|+2h>]
                                  [--db <path>]
                                  Queue downloads without starting
                                  them (higher priority starts
                                  first; --at schedules the
                                  earliest start for all;
                                  --sha256 is single-url only)
      FluxoraCLI run [--max-concurrent <n>] [--db <path>]
                                  Process the queue until idle
                                  (default 3 concurrent; waits for
                                  scheduled/retry times; Ctrl-C
                                  pauses active downloads, exit 75)
      FluxoraCLI queue [--db <path>]
                                  Show queued/active/paused downloads
                                  with priority and schedule info
      FluxoraCLI media <url> [--audio | --quality <144-2160>] [--playlist]
                                  [--to <directory>]
                                  Download video/audio via yt-dlp
                                  (default: best video MP4; --audio
                                  MP3; --quality caps height (144-2160); needs
                                  yt-dlp + ffmpeg, see README).
                                  Ctrl-C cancels (re-run to resume).
      FluxoraCLI torrent <magnet|.torrent> [--to <directory>]
                                  [--seed-minutes <n>]
                                  [--select-file <1,3>]
                                  Download a torrent via aria2
                                  (needs aria2c: brew install
                                  aria2; see README).
                                  Default: no seeding after
                                  completion, all files.
                                  --select-file downloads only
                                  the listed file numbers (see
                                  --show-files). Ctrl-C cancels
                                  (re-run to resume).
      FluxoraCLI torrent --show-files <magnet|.torrent>
                                  List the files inside a
                                  torrent with their numbers
                                  and sizes, then exit. For a
                                  magnet link the list is
                                  fetched from peers (metadata
                                  only, up to ~60 seconds).
      FluxoraCLI discover <query> [--source archive|gutenberg]
                                  Search Internet Archive (default)
                                  or Project Gutenberg; prints
                                  results with download/detail URLs.
                                  Authorized sources only.

    Database: ~/Library/Application Support/Fluxora/fluxora.sqlite3
    unless --db is given. One owner at a time (Phase 22):
    download/resume/cancel/remove/add/run refuse while the
    app (or another CLI) owns the database; list/queue are
    read-only and always work, without crash recovery.

    Exit codes:
      0  success
      64 usage error
      70 self-check or download failure
      73 database could not be locked (filesystem
         error; retrying will not help)
      75 download paused (resume it later), or database
         owned by another Fluxora process (retry later)
    """)
}

/// Exercises the implemented core logic. No network, no downloads.
/// Returns true only when every check group passes.
func selfCheck() -> Bool {
    var failures: [String] = []

    func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        if !condition() { failures.append(label) }
    }

    // 1. Happy path reaches completion.
    do {
        var machine = DownloadStateMachine()
        var sequence: [DownloadState] = []
        for target in [
            DownloadState.inspecting, .queued, .preparing, .downloading,
            .verifying, .finalizing, .completed,
        ] {
            machine.transition(to: target)
            sequence.append(target)
        }
        check(machine.state == .completed && sequence.count == 7,
              "happy path should end at .completed (ended at \(machine.state))")
    }

    // 2. Illegal transitions are rejected without mutation or crash.
    do {
        var machine = DownloadStateMachine(state: .completed)
        let result = machine.transition(to: .downloading)
        var rejected = false
        if case .failure(let error) = result {
            rejected = error.from == .completed && error.to == .downloading
                && machine.state == .completed
        }
        check(rejected, "terminal state should reject transition")

        var cancelled = DownloadStateMachine(state: .cancelled)
        check(!cancelled.transition(to: .downloading).isOk,
              "cancelled state must be an absolute terminal")
    }

    // 3. Failed state exits only via authorized retrying.
    do {
        var machine = DownloadStateMachine(state: .failed)
        check(machine.transition(to: .retrying).isOk, "failed -> retrying must be allowed")
        check(machine.transition(to: .downloading).isOk, "retrying -> downloading must be allowed")
    }

    // 4. Byte-range plans tile perfectly at several sizes.
    do {
        for total in [Int64(1), 4, 9, 1000, 1_000_000, 5_000_000_000] {
            for count in [1, 2, 4, 8, 16] {
                guard let ranges = ByteRangePlanning.split(totalBytes: total, count: count) else {
                    failures.append("split failed for total=\(total) count=\(count)")
                    continue
                }
                check(ranges.first?.start == 0 && ranges.last?.end == total,
                      "plan does not tile [0, \(total))")
                for i in 0..<(ranges.count - 1) where ranges[i].end != ranges[i + 1].start {
                    failures.append("gap in plan total=\(total) count=\(count)")
                }
            }
        }
    }

    // 5. Range-to-header conversion matches the documented example.
    do {
        check(
            {
                guard let r1 = DownloadByteRange(start: 0, end: 250),
                      r1.httpRangeHeader == "bytes=0-249",
                      let r4 = DownloadByteRange(start: 750, end: 1000),
                      r4.httpRangeHeader == "bytes=750-999"
                else { return false }
                return true
            }(),
            "httpRangeHeader mismatch with documented example"
        )
        check(DownloadByteRange(start: 0, end: 0)?.httpRangeHeader == nil,
              "empty range must have no HTTP header")
        check(DownloadByteRange(start: -1, end: 10) == nil
              && DownloadByteRange(start: 10, end: 0) == nil,
              "invalid ranges must be rejected")
        check(DownloadByteRange(start: 4_000_000_000, end: 4_000_000_001) != nil,
              "ranges beyond 4 GB must be representable")
    }

    // 6. Progress invariants.
    do {
        check(DownloadProgress(totalBytes: 0, completedBytes: 1) == nil,
              "completed > total must be rejected")
        let unknown = DownloadProgress(totalBytes: nil, completedBytes: 123)
        check(unknown != nil, "unknown-total progress must be constructable")
        check(unknown?.fractionComplete == nil,
              "unknown total must not yield a fraction")
        let zero = DownloadProgress(totalBytes: 0, completedBytes: 0)
        check(zero != nil && zero!.isComplete,
              "known zero-byte file at zero bytes must be complete")
        let half = DownloadProgress(totalBytes: 100, completedBytes: 50, bytesPerSecond: 25)
        check(
            half?.fractionComplete == 0.5
                && half?.estimatedSecondsRemaining == 2.0
                && half!.isComplete == false,
            "progress math wrong"
        )
        check(
            DownloadProgress(totalBytes: 100, completedBytes: 50, bytesPerSecond: .nan) == nil
                && DownloadProgress(totalBytes: 100, completedBytes: 50, bytesPerSecond: -1) == nil,
            "NaN or negative speed must be rejected"
        )
        check(DownloadProgress(totalBytes: 100, completedBytes: -1) == nil,
              "negative completed bytes must be rejected")
    }

    // 7. Generations are strictly increasing and stale detection works.
    do {
        let g0 = DownloadGeneration.initial
        let g1 = g0.next()
        let g2 = g1.next()
        check(
            g0 < g1 && g1 < g2
                && !g2.isStale(relativeTo: g2)
                && g0.isStale(relativeTo: g1),
            "generation ordering or stale detection wrong"
        )
    }

    // 8. DownloadID round-trips through its string form.
    do {
        let id = DownloadID()
        let restored = DownloadID(rawString: id.description)
        check(restored == id && DownloadID(rawString: "not-a-uuid") == nil,
              "DownloadID string round-trip broken")
    }

    if failures.isEmpty {
        print("self-check: all core-logic checks passed (8 groups)")
        return true
    }
    print("self-check: FAILED")
    for failure in failures { print("  - \(failure)") }
    return false
}


// MARK: - Download command

/// Thread-safe box for handing the download outcome back to the
/// synchronous top-level code. `@unchecked Sendable` justification:
/// the single mutable value is guarded by `lock`.
final class ExitCodeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int32 = CLIExit.downloadFailed
    func set(_ newValue: Int32) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
    func get() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

func formatBytes(_ bytes: Int64) -> String {
    // Phase 22 (M7): negative counts are corrupt input,
    // not a size; units cap at TB so huge values stay
    // finite and printable.
    let bytes = max(bytes, 0)
    let units = ["B", "KB", "MB", "GB", "TB"]
    var value = Double(bytes)
    var unit = 0
    while value >= 1024, unit < units.count - 1 {
        value /= 1024
        unit += 1
    }
    if unit == 0 {
        return "\(bytes) B"
    }
    return String(format: "%.1f %@", value, units[unit])
}

/// Phase 22 (M7): tool-reported display strings (ETA,
/// speed, sizes from yt-dlp/aria2) are length-capped
/// before printing; absurd values are omitted.
func cappedToolText(_ text: String?) -> String? {
    guard let text, !text.isEmpty, text.count <= 32
    else { return nil }
    return text
}

/// Phase 23: plain-http link to an executable-type
/// file — anyone on the network path could substitute
/// the bytes. Warning only (stderr), never a block:
/// the CLI user typed the command, but the risk is
/// easy to miss in a pasted link.
///
/// Local fallback classifier: the FluxoraCLI target
/// does not depend on FluxoraOrganize (where the app's
/// InsecureDownloadWarning lives), and Package.swift
/// is outside this slice. Keep the extension list in
/// step with FluxoraOrganize's classifier; if the CLI
/// target gains the dependency, delete this and call
/// InsecureDownloadWarning.needsWarning(url:) instead.
func isInsecureExecutableURL(_ url: URL) -> Bool {
    guard url.scheme?.lowercased() == "http" else {
        return false
    }
    let executableExtensions: Set<String> = [
        "dmg", "pkg", "app", "exe", "msi", "com", "scr",
        "bat", "cmd", "ps1", "sh", "command", "jar",
        "deb", "rpm", "apk", "iso", "img", "bin", "run",
        "appimage", "workflow", "action", "scpt",
        "mpkg", "xip", "zip", "tar", "gz", "tgz", "7z",
        "rar",
    ]
    return executableExtensions.contains(
        url.pathExtension.lowercased()
    )
}

func warnIfInsecureExecutable(_ url: URL) {
    guard isInsecureExecutableURL(url) else { return }
    let message: String =
        "warning: insecure http link to an "
        + "executable-type file ("
        + url.lastPathComponent
        + "); anyone on the network path could "
        + "substitute a different file. Prefer "
        + "the https version if one exists.\n"
    FileHandle.standardError.write(
        Data(message.utf8)
    )
}

/// Phase 23: an http .torrent-file link is the same
/// substitution risk one step removed — a swapped
/// .torrent silently changes what gets downloaded
/// (and from whom). Warn for any http torrent-file
/// link, whatever its path shape; magnets and local
/// files do not warn.
func warnIfInsecureTorrentLink(_ source: TorrentSource) {
    guard case .remoteTorrentFile(let url) = source,
          url.scheme?.lowercased() == "http"
    else { return }
    FileHandle.standardError.write(Data(
        ("warning: insecure http torrent-file link; "
            + "anyone on the network path could "
            + "substitute a different .torrent file. "
            + "Prefer the https version if one "
            + "exists.\n").utf8
    ))
}

func printProgress(_ update: DownloadProgressUpdate) {
    var line = "\rDownloading: \(formatBytes(update.bytesReceived))"
    if let total = update.totalBytes, total > 0 {
        let percent = Double(update.bytesReceived) / Double(total) * 100
        if percent.isFinite {
            let clamped = min(max(percent, 0), 100)
            line += " / \(formatBytes(total)) (\(String(format: "%.1f", clamped))%)"
        }
    }
    // Phase 22 (M7): Int64(Double) traps on NaN/inf/huge;
    // ETA beyond 7 days is omitted, not printed raw.
    if update.bytesPerSecond.isFinite,
       update.bytesPerSecond > 0,
       update.bytesPerSecond <= 1_000_000_000_000 {
        line += " at \(formatBytes(Int64(update.bytesPerSecond)))/s"
        if let eta = update.estimatedSecondsRemaining,
           eta.isFinite, eta >= 0, eta <= 604_800 {
            line += " ETA \(Int(eta.rounded()))s"
        }
    }
    line += "        "
    FileHandle.standardOutput.write(Data(line.utf8))
}

/// Extracts `--db <path>` from arguments, returning the database
/// URL and the remaining arguments. Nil database = usage error.
func extractDatabase(
    _ arguments: [String]
) -> (
    database: URL,
    directoryPolicy: DatabaseDirectoryPolicy,
    rest: [String]
)? {
    var rest: [String] = []
    var databasePath: String?
    var index = 0
    while index < arguments.count {
        if arguments[index] == "--db" {
            index += 1
            guard index < arguments.count else { return nil }
            databasePath = arguments[index]
        } else {
            rest.append(arguments[index])
        }
        index += 1
    }
    let database: URL
    if let databasePath {
        let expanded = (databasePath as NSString).expandingTildeInPath
        database = URL(fileURLWithPath: expanded)
    } else {
        database = DownloadStore.defaultURL()
    }
    // BUG-04: a user-chosen --db directory is not
    // Fluxora-owned; never chmod it if it pre-exists.
    return (
        database,
        databasePath == nil ? .dedicated : .preserveExisting,
        rest
    )
}

func makeEngine(
    database: URL,
    directoryPolicy: DatabaseDirectoryPolicy
) -> ResumableDownloadEngine? {
    do {
        return try ResumableDownloadEngine(
            databaseURL: database,
            directoryPolicy: directoryPolicy,
            probeCache: ProbeCache()
        )
    } catch {
        print("error: could not open database \(database.path): \(error)")
        return nil
    }
}

/// Phase 22 (M4): database ownership for this process.
/// Retained in a process-lifetime holder — a local could
/// be released early by ARC shortening, dropping the
/// flock mid-command. Process exit releases it.
/// `@unchecked Sendable` justification: lock-guarded.
final class HeldDatabaseLock: @unchecked Sendable {
    static let shared = HeldDatabaseLock()
    private let lock = NSLock()
    private var held: DatabaseLock?
    func hold(_ databaseLock: DatabaseLock) {
        lock.lock()
        held = databaseLock
        lock.unlock()
    }
}

/// Mutating commands: claim ownership or refuse.
/// Returns nil when ownership is held; otherwise the
/// exit code to return, after printing why. BUG-08:
/// held-by-other (exit 75, retry later) is reported
/// separately from a filesystem locking failure
/// (exit 73, retrying will not help). Fail-closed
/// either way: no proven ownership, no mutation.
func acquireDatabaseOwnership(
    database: URL,
    directoryPolicy: DatabaseDirectoryPolicy
) -> Int32? {
    let lock = DatabaseLock(
        databaseURL: database,
        directoryPolicy: directoryPolicy
    )
    switch lock.acquireOutcome() {
    case .acquired:
        HeldDatabaseLock.shared.hold(lock)
        return nil
    case .heldByOther:
        print("error: the Fluxora database is in use by "
            + "another Fluxora process (the app or a CLI "
            + "command). This command changes downloads, "
            + "so it will not run at the same time. Quit "
            + "the other process, or use `list`/`queue` "
            + "(read-only) meanwhile.")
        return CLIExit.databaseInUse
    case .filesystemError(let detail):
        print("error: could not lock the Fluxora "
            + "database: \(detail)")
        return CLIExit.databaseError
    }
}

/// Read-only commands (`list`, `queue`): take the lock
/// if it is free (keeps the snapshot consistent), but
/// proceed without it when the owner holds it — and
/// never run crash recovery either way (Phase 22 M4:
/// recovery is the owner's job; a reader flipping
/// `downloading` rows to `paused` under a live owner
/// was the bug).
func acquireDatabaseForReading(
    database: URL,
    directoryPolicy: DatabaseDirectoryPolicy
) {
    let lock = DatabaseLock(
        databaseURL: database,
        directoryPolicy: directoryPolicy
    )
    if (try? lock.tryAcquire()) == true {
        HeldDatabaseLock.shared.hold(lock)
    }
}

/// Counts Ctrl-C presses: first pauses, second cancels.
/// `@unchecked Sendable` justification: count guarded by `lock`.
final class InterruptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

/// Runs a download/resume operation with Ctrl-C = pause (partial
/// kept, exit 75, resume command printed), Ctrl-C again = cancel.
/// Phase 5 semantics change: in Phases 3/4 Ctrl-C cancelled and
/// deleted the partial. Pausing is now the safe default because
/// the download is persistent; cancelling is still one more
/// Ctrl-C (or `FluxoraCLI cancel <id>` afterwards).
func runTransfer(
    id: UUID,
    operation: @escaping @Sendable (DownloadHandle) async throws -> DownloadResult
) -> Int32 {
    let handle = DownloadHandle()
    let interrupts = InterruptCounter()
    signal(SIGINT, SIG_IGN)
    let signalSource = DispatchSource.makeSignalSource(
        signal: SIGINT,
        queue: DispatchQueue.global()
    )
    signalSource.setEventHandler {
        if interrupts.next() == 1 {
            print("\nPausing... (Ctrl-C again to cancel)")
            handle.pause()
        } else {
            print("\nCancelling...")
            handle.cancel()
        }
    }
    signalSource.resume()
    defer { signalSource.cancel() }

    let exitBox = ExitCodeBox()
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        do {
            let result = try await operation(handle)
            print("\nDownload complete: \(result.filename)")
            if result.segmentsUsed > 1 {
                print("Segments: \(result.segmentsUsed) parallel")
            } else {
                print("Segments: sequential")
            }
            print("Size: \(formatBytes(result.byteCount)) (\(result.byteCount) bytes)")
            print("SHA-256: \(result.sha256Hex)")
            print("Saved to: \(result.fileURL.path)")
            exitBox.set(CLIExit.ok)
        } catch let error as DownloadError where error == .paused {
            print("\nDownload paused. Resume with:")
            print("  FluxoraCLI resume \(id.uuidString.lowercased())")
            exitBox.set(CLIExit.paused)
        } catch {
            print("\nDownload failed: \(error)")
            exitBox.set(CLIExit.downloadFailed)
        }
        semaphore.signal()
    }
    semaphore.wait()
    return exitBox.get()
}

/// Runs `FluxoraCLI download <url> [--to <dir>] [--sha256 <hex>]
/// [--segments <n>] [--db <path>]`.
func runDownload(arguments: [String]) -> Int32 {
    let usage = "usage: FluxoraCLI download <url> [--to <directory>] "
        + "[--sha256 <hex>] [--segments <n>] [--db <path>]"
    guard let (database, directoryPolicy, args) =
        extractDatabase(arguments) else {
        print(usage)
        return CLIExit.usageError
    }
    var urlString: String?
    var directoryPath: String?
    var expectedSHA256: String?
    var segments: Int? = nil

    var index = 0
    while index < args.count {
        let argument = args[index]
        switch argument {
        case "--to":
            index += 1
            guard index < args.count else {
                print(usage)
                return CLIExit.usageError
            }
            directoryPath = args[index]
        case "--sha256":
            index += 1
            guard index < args.count else {
                print(usage)
                return CLIExit.usageError
            }
            expectedSHA256 = args[index]
        case "--segments":
            index += 1
            guard index < args.count,
                  let value = Int(args[index]),
                  (1...16).contains(value)
            else {
                print(usage)
                return CLIExit.usageError
            }
            segments = value
        default:
            if argument.hasPrefix("--") || urlString != nil {
                print(usage)
                return CLIExit.usageError
            }
            urlString = argument
        }
        index += 1
    }

    guard let urlString else {
        print(usage)
        return CLIExit.usageError
    }
    let url: URL
    do {
        url = try SequentialDownloadEngine.validate(urlString: urlString)
    } catch {
        print("error: \(error)")
        return CLIExit.usageError
    }
    warnIfInsecureExecutable(url)

    let directory: URL
    if let directoryPath {
        let expanded = (directoryPath as NSString).expandingTildeInPath
        directory = URL(fileURLWithPath: expanded, isDirectory: true)
    } else {
        directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    if let exitCode = acquireDatabaseOwnership(
        database: database,
        directoryPolicy: directoryPolicy
    ) { return exitCode }
    guard let engine = makeEngine(
        database: database,
        directoryPolicy: directoryPolicy
    ) else {
        return CLIExit.downloadFailed
    }
    let id = UUID()
    print("Download ID: \(id.uuidString.lowercased())")
    print("Downloading \(url.absoluteString)")
    print("Destination: \(directory.path)")

    let requestedSegments = segments
    let requestedSHA256 = expectedSHA256
    return runTransfer(id: id) { handle in
        try await engine.download(
            id: id,
            url: url,
            toDirectory: directory,
            segments: requestedSegments,
            expectedSHA256: requestedSHA256,
            handle: handle,
            progress: { update in printProgress(update) }
        )
    }
}

/// Runs `FluxoraCLI list [--db <path>]`. Phase 22 (M4):
/// read-only — no crash recovery here. Recovery belongs
/// to the database owner (app launch, `run`, mutating
/// commands); a reader must not flip a live owner's
/// `downloading` rows to `paused`. Rows left
/// `downloading` by a dead process are recovered by the
/// next owner, not by listing.
func runList(arguments: [String]) -> Int32 {
    guard let (database, directoryPolicy, args) =
        extractDatabase(arguments), args.isEmpty
    else {
        print("usage: FluxoraCLI list [--db <path>]")
        return CLIExit.usageError
    }
    acquireDatabaseForReading(
        database: database,
        directoryPolicy: directoryPolicy
    )
    guard let engine = makeEngine(
        database: database,
        directoryPolicy: directoryPolicy
    ) else {
        return CLIExit.downloadFailed
    }
    do {
        let records = try engine.list()
        if records.isEmpty {
            print("No downloads recorded.")
            return CLIExit.ok
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        for record in records {
            let recorded = (try? engine.store
                .recordedProgress(downloadID: record.id)) ?? 0
            let progressText: String
            if record.state == .completed, let total = record.totalBytes {
                progressText = "100% of \(formatBytes(total))"
            } else if let total = record.totalBytes, total > 0 {
                let rawPercent = Double(recorded) / Double(total) * 100
                let percent = rawPercent.isFinite
                    ? min(max(rawPercent, 0), 100) : 0
                progressText = "\(String(format: "%.1f", percent))% "
                    + "of \(formatBytes(total))"
            } else if let total = record.totalBytes {
                progressText = formatBytes(total)
            } else {
                progressText = "size unknown"
            }
            print(
                "\(record.shortID)  \(record.state.rawValue)  "
                    + "\(record.filename)  \(progressText)  "
                    + "updated \(formatter.string(from: record.updatedAt))"
            )
        }
        return CLIExit.ok
    } catch {
        print("error: \(error)")
        return CLIExit.downloadFailed
    }
}

/// Runs `FluxoraCLI resume <id> [--db <path>]`.
func runResume(arguments: [String]) -> Int32 {
    guard let (database, directoryPolicy, args) =
        extractDatabase(arguments),
          args.count == 1
    else {
        print("usage: FluxoraCLI resume <id> [--db <path>]")
        return CLIExit.usageError
    }
    if let exitCode = acquireDatabaseOwnership(
        database: database,
        directoryPolicy: directoryPolicy
    ) { return exitCode }
    guard let engine = makeEngine(
        database: database,
        directoryPolicy: directoryPolicy
    ) else {
        return CLIExit.downloadFailed
    }
    let record: DownloadRecord
    do {
        _ = try engine.recoverInterrupted()
        record = try engine.resolve(idOrPrefix: args[0])
    } catch {
        print("error: \(error)")
        return CLIExit.downloadFailed
    }
    print("Resuming \(record.filename) (\(record.id.uuidString.lowercased()))")
    let id = record.id
    return runTransfer(id: id) { handle in
        try await engine.resume(
            id: id,
            handle: handle,
            progress: { update in printProgress(update) }
        )
    }
}

/// Runs `FluxoraCLI cancel <id> [--db <path>]` and
/// `FluxoraCLI remove <id> [--db <path>]`.
func runCancelOrRemove(arguments: [String], remove: Bool) -> Int32 {
    let command = remove ? "remove" : "cancel"
    guard let (database, directoryPolicy, args) =
        extractDatabase(arguments),
          args.count == 1
    else {
        print("usage: FluxoraCLI \(command) <id> [--db <path>]")
        return CLIExit.usageError
    }
    if let exitCode = acquireDatabaseOwnership(
        database: database,
        directoryPolicy: directoryPolicy
    ) { return exitCode }
    guard let engine = makeEngine(
        database: database,
        directoryPolicy: directoryPolicy
    ) else {
        return CLIExit.downloadFailed
    }
    do {
        _ = try engine.recoverInterrupted()
        let record = try engine.resolve(idOrPrefix: args[0])
        if remove {
            try engine.remove(id: record.id)
            print("Removed record \(record.shortID) (\(record.filename)).")
        } else {
            try engine.cancel(id: record.id)
            print("Cancelled \(record.shortID) (\(record.filename)); partial deleted.")
        }
        return CLIExit.ok
    } catch {
        print("error: \(error)")
        return CLIExit.downloadFailed
    }
}

// MARK: - Queue commands (Phase 6)

/// Parses `--at` values: ISO8601 (`2026-12-18T18:00:00+05:30`)
/// or relative offsets `+90s`, `+5m`, `+2h`, `+1d`. Nil = invalid.
func parseScheduledStart(_ value: String) -> Date? {
    if value.hasPrefix("+"), value.count >= 3,
       let unit = value.last,
       let amount = Double(value.dropFirst().dropLast()),
       amount >= 0 {
        let multiplier: TimeInterval
        switch unit {
        case "s": multiplier = 1
        case "m": multiplier = 60
        case "h": multiplier = 3_600
        case "d": multiplier = 86_400
        default: return nil
        }
        return Date().addingTimeInterval(amount * multiplier)
    }
    let fractional = ISO8601DateFormatter()
    fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = fractional.date(from: value) { return date }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: value)
}

/// Runs `FluxoraCLI add <url> [<url> ...] ...`:
/// enqueue only, no network. Phase 14: several URLs
/// queue in one invocation (--to/--segments/--priority/
/// --at apply to all; --sha256 stays single-url). A
/// single invalid URL is a usage error, as before; in a
/// batch, invalid URLs are reported and skipped, the
/// rest still queue, and the exit code is non-zero.
func runQueueAdd(arguments: [String]) -> Int32 {
    let usage = "usage: FluxoraCLI add <url> [<url> ...] "
        + "[--to <directory>] [--sha256 <hex>] "
        + "[--segments <n>] [--priority <n>] "
        + "[--at <ISO8601|+90s|+5m|+2h>] [--db <path>]"
    guard let (database, directoryPolicy, args) =
        extractDatabase(arguments) else {
        print(usage)
        return CLIExit.usageError
    }
    var urlStrings: [String] = []
    var directoryPath: String?
    var expectedSHA256: String?
    var segments: Int? = nil
    var priority = 0
    var scheduledStartAt: Date?

    var index = 0
    while index < args.count {
        let argument = args[index]
        switch argument {
        case "--to", "--sha256", "--segments", "--priority", "--at":
            index += 1
            guard index < args.count else {
                print(usage)
                return CLIExit.usageError
            }
            let value = args[index]
            switch argument {
            case "--to":
                directoryPath = value
            case "--sha256":
                expectedSHA256 = value
            case "--segments":
                guard let parsed = Int(value),
                      (1...16).contains(parsed)
                else {
                    print(usage)
                    return CLIExit.usageError
                }
                segments = parsed
            case "--priority":
                guard let parsed = Int(value) else {
                    print(usage)
                    return CLIExit.usageError
                }
                priority = parsed
            default: // --at
                guard let parsed = parseScheduledStart(value) else {
                    print("error: invalid --at value '\(value)' "
                        + "(want ISO8601 or +90s/+5m/+2h)")
                    print(usage)
                    return CLIExit.usageError
                }
                scheduledStartAt = parsed
            }
        default:
            if argument.hasPrefix("--") {
                print(usage)
                return CLIExit.usageError
            }
            urlStrings.append(argument)
        }
        index += 1
    }

    guard !urlStrings.isEmpty else {
        print(usage)
        return CLIExit.usageError
    }
    if expectedSHA256 != nil, urlStrings.count > 1 {
        print("error: --sha256 applies to a single url; "
            + "add checksummed downloads one at a time")
        print(usage)
        return CLIExit.usageError
    }
    var urls: [URL] = []
    var invalidCount = 0
    for urlString in urlStrings {
        do {
            urls.append(
                try SequentialDownloadEngine.validate(
                    urlString: urlString
                )
            )
        } catch {
            if urlStrings.count == 1 {
                print("error: \(error)")
                return CLIExit.usageError
            }
            invalidCount += 1
            print("error: skipping '\(urlString)': \(error)")
        }
    }
    guard !urls.isEmpty else {
        return CLIExit.usageError
    }
    for url in urls {
        warnIfInsecureExecutable(url)
    }
    let directory: URL
    if let directoryPath {
        let expanded = (directoryPath as NSString).expandingTildeInPath
        directory = URL(fileURLWithPath: expanded, isDirectory: true)
    } else {
        directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads", isDirectory: true)
    }
    if let exitCode = acquireDatabaseOwnership(
        database: database,
        directoryPolicy: directoryPolicy
    ) { return exitCode }
    guard let engine = makeEngine(
        database: database,
        directoryPolicy: directoryPolicy
    ) else {
        return CLIExit.downloadFailed
    }

    let queue = DownloadQueue(engine: engine)
    let exitBox = ExitCodeBox()
    let semaphore = DispatchSemaphore(value: 0)
    let requestedSegments = segments
    let requestedSHA256 = expectedSHA256
    let requestedPriority = priority
    let requestedStart = scheduledStartAt
    let requestedURLs = urls
    let requestedInvalid = invalidCount
    Task {
        var queuedCount = 0
        var failedCount = requestedInvalid
        for url in requestedURLs {
            do {
                let id = try await queue.enqueue(
                    url: url,
                    toDirectory: directory,
                    segments: requestedSegments,
                    expectedSHA256: requestedSHA256,
                    priority: requestedPriority,
                    scheduledStartAt: requestedStart
                )
                queuedCount += 1
                print("Queued \(id.uuidString.lowercased())")
                print("  \(url.absoluteString)")
                print("  destination: \(directory.path)  "
                    + "priority: \(requestedPriority)")
                if let requestedStart {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
                    print("  scheduled start: "
                        + formatter.string(from: requestedStart))
                }
            } catch {
                failedCount += 1
                print("error: could not queue "
                    + "\(url.absoluteString): \(error)")
            }
        }
        if requestedURLs.count + requestedInvalid > 1 {
            print("Added \(queuedCount) download"
                + (queuedCount == 1 ? "" : "s")
                + (failedCount > 0
                    ? ", skipped \(failedCount)" : "")
                + ".")
        }
        print("Process the queue with: FluxoraCLI run")
        exitBox.set(
            failedCount == 0
                ? CLIExit.ok : CLIExit.downloadFailed
        )
        semaphore.signal()
    }
    semaphore.wait()
    return exitBox.get()
}

/// Counts queue outcomes for the `run` summary. Lock-guarded.
final class QueueRunSummary: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = 0
    private var failed = 0
    private var paused = 0
    private var cancelled = 0
    private var retries = 0
    private var interruptedFlag = false

    func record(_ event: QueueEvent) {
        lock.lock()
        defer { lock.unlock() }
        switch event {
        case .completed: completed += 1
        case .failed: failed += 1
        case .paused: paused += 1
        case .cancelled: cancelled += 1
        case .retryScheduled: retries += 1
        case .storageError: failed += 1
        case .queued, .started, .progress: break
        }
    }

    func markInterrupted() {
        lock.lock()
        interruptedFlag = true
        lock.unlock()
    }

    var interrupted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return interruptedFlag
    }

    var failedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return failed
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return "Queue summary: \(completed) completed, "
            + "\(failed) failed, \(paused) paused, "
            + "\(cancelled) cancelled, \(retries) retries scheduled"
    }
}

func shortQueueID(_ id: UUID) -> String {
    String(id.uuidString.prefix(8)).lowercased()
}

/// Runs `FluxoraCLI run [--max-concurrent <n>] [--db <path>]`.
/// Recovers crash-interrupted downloads back into the queue,
/// processes until idle (waiting through scheduled starts and
/// retry backoffs), and prints a summary. Ctrl-C pauses active
/// downloads and exits 75; queued/scheduled work stays queued.
func runQueueRun(arguments: [String]) -> Int32 {
    let usage = "usage: FluxoraCLI run [--max-concurrent <n>] [--db <path>]"
    guard let (database, directoryPolicy, args) =
        extractDatabase(arguments) else {
        print(usage)
        return CLIExit.usageError
    }
    var maxConcurrent = 3
    var index = 0
    while index < args.count {
        guard args[index] == "--max-concurrent" else {
            print(usage)
            return CLIExit.usageError
        }
        index += 1
        guard index < args.count,
              let value = Int(args[index]),
              (1...8).contains(value)
        else {
            print(usage)
            return CLIExit.usageError
        }
        maxConcurrent = value
        index += 1
    }
    if let exitCode = acquireDatabaseOwnership(
        database: database,
        directoryPolicy: directoryPolicy
    ) { return exitCode }
    guard let engine = makeEngine(
        database: database,
        directoryPolicy: directoryPolicy
    ) else {
        return CLIExit.downloadFailed
    }

    let summary = QueueRunSummary()
    let queue = DownloadQueue(
        engine: engine,
        maxConcurrent: maxConcurrent,
        eventHandler: { event in
            summary.record(event)
            switch event {
            case .queued:
                break
            case .started(let id):
                print("[\(shortQueueID(id))] started")
            case .progress:
                break // per-download progress lines would interleave
            case .completed(let id, let result):
                print("[\(shortQueueID(id))] completed: "
                    + "\(result.filename) (\(formatBytes(result.byteCount)))")
            case .failed(let id, let reason):
                print("[\(shortQueueID(id))] failed: \(reason)")
            case .paused(let id):
                print("[\(shortQueueID(id))] paused")
            case .cancelled(let id):
                print("[\(shortQueueID(id))] cancelled")
            case .storageError(let reason):
                print("queue storage error: \(reason); "
                    + "retrying with backoff")
            case .retryScheduled(let id, let attempt, let at):
                let formatter = DateFormatter()
                formatter.dateFormat = "HH:mm:ss"
                print("[\(shortQueueID(id))] transient failure; "
                    + "retry \(attempt) at \(formatter.string(from: at))")
            }
        }
    )

    signal(SIGINT, SIG_IGN)
    let signalSource = DispatchSource.makeSignalSource(
        signal: SIGINT,
        queue: DispatchQueue.global()
    )
    signalSource.setEventHandler {
        if !summary.interrupted {
            summary.markInterrupted()
            print("\nPausing active downloads... "
                + "(queued work stays queued)")
            Task { await queue.stop() }
        }
    }
    signalSource.resume()
    defer { signalSource.cancel() }

    let exitBox = ExitCodeBox()
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        do {
            let recovered = try await queue.recoverAndRequeue()
            if !recovered.isEmpty {
                print("Recovered \(recovered.count) interrupted "
                    + "download(s) into the queue.")
            }
            await queue.start()
            await queue.waitUntilIdle()
            print(summary.text)
            if summary.interrupted {
                print("Interrupted; resume with: FluxoraCLI run")
                exitBox.set(CLIExit.paused)
            } else if summary.failedCount > 0 {
                exitBox.set(CLIExit.downloadFailed)
            } else {
                exitBox.set(CLIExit.ok)
            }
        } catch {
            print("error: \(error)")
            exitBox.set(CLIExit.downloadFailed)
        }
        semaphore.signal()
    }
    semaphore.wait()
    return exitBox.get()
}

/// Runs `FluxoraCLI queue [--db <path>]`: non-terminal downloads
/// in queue order with priority/schedule/retry details.
/// Phase 22 (M4): read-only, no crash recovery (see
/// runList).
func runQueueList(arguments: [String]) -> Int32 {
    guard let (database, directoryPolicy, args) =
        extractDatabase(arguments),
          args.isEmpty
    else {
        print("usage: FluxoraCLI queue [--db <path>]")
        return CLIExit.usageError
    }
    acquireDatabaseForReading(
        database: database,
        directoryPolicy: directoryPolicy
    )
    guard let engine = makeEngine(
        database: database,
        directoryPolicy: directoryPolicy
    ) else {
        return CLIExit.downloadFailed
    }
    do {
        let queued = try engine.store.queuedDownloads()
        let others = try engine.list().filter {
            $0.state == .downloading || $0.state == .verifying
                || $0.state == .paused
        }
        if queued.isEmpty, others.isEmpty {
            print("Queue is empty.")
            return CLIExit.ok
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        func describe(_ record: DownloadRecord) -> String {
            var line = "\(record.shortID)  \(record.state.rawValue)  "
                + "\(record.filename)  priority \(record.priority)"
            if let scheduled = record.scheduledStartAt,
               scheduled > Date() {
                line += "  starts \(formatter.string(from: scheduled))"
            }
            if let retryAt = record.nextRetryAt, retryAt > Date() {
                line += "  retry \(record.retryCount) at "
                    + formatter.string(from: retryAt)
            } else if record.retryCount > 0 {
                line += "  retries \(record.retryCount)"
            }
            return line
        }
        for record in queued {
            print(describe(record))
        }
        for record in others {
            print(describe(record))
        }
        return CLIExit.ok
    } catch {
        print("error: \(error)")
        return CLIExit.downloadFailed
    }
}


// MARK: - Media command (Phase 9)

/// Thread-safe holder so the Ctrl-C handler can reach the
/// running media downloader. `@unchecked Sendable`
/// justification: the reference is guarded by `lock`.
/// Lock-guarded string slot for bridging the async yt-dlp
/// version probe into synchronous CLI flow (Phase 22, H2).
final class VersionResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ newValue: String?) {
        lock.lock(); value = newValue; lock.unlock()
    }
    func get() -> String? {
        lock.lock(); defer { lock.unlock() }; return value
    }
}

final class MediaDownloaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var downloader: MediaDownloader?
    func set(_ newValue: MediaDownloader?) {
        lock.lock()
        downloader = newValue
        lock.unlock()
    }
    func cancel() {
        lock.lock()
        let current = downloader
        lock.unlock()
        current?.cancel()
    }
}

/// Runs `FluxoraCLI media <url> [--audio | --quality <144-2160>] [--playlist]
/// [--to <directory>]` via the external yt-dlp tool. Media
/// jobs are not recorded in the database (in-memory only, same
/// as the app); yt-dlp `--continue` resumes partials on re-run.
func runMedia(arguments: [String]) -> Int32 {
    let usage = "usage: FluxoraCLI media <url> "
        + "[--audio | --quality <height>] [--playlist] [--no-fast] "
        + "[--to <directory>]"
    var urlString: String?
    var format: MediaFormat = .bestVideo
    var playlist = false
    var fastDownload = true
    var destination = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads", isDirectory: true)
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "--audio":
            format = .audioMP3
        case "--720":
            format = .video720
        case "--quality":
            index += 1
            guard index < arguments.count,
                  let height = Int(arguments[index]),
                  let capped = MediaFormat.video(
                      maxHeight: height
                  )
            else {
                print(usage)
                print("quality must be one of: "
                    + "144, 240, 360, 480, 720, 1080, "
                    + "1440, 2160")
                return CLIExit.usageError
            }
            format = capped
        case "--playlist":
            playlist = true
        case "--no-fast":
            fastDownload = false
        case "--to":
            index += 1
            guard index < arguments.count else {
                print(usage)
                return CLIExit.usageError
            }
            let expanded = (arguments[index] as NSString)
                .expandingTildeInPath
            destination = URL(
                fileURLWithPath: expanded, isDirectory: true
            )
        default:
            if argument.hasPrefix("--") || urlString != nil {
                print(usage)
                return CLIExit.usageError
            }
            urlString = argument
        }
        index += 1
    }
    guard let urlString else {
        print(usage)
        return CLIExit.usageError
    }
    let url: URL
    do {
        url = try SequentialDownloadEngine.validate(
            urlString: urlString
        )
    } catch {
        print("error: \(error)")
        return CLIExit.usageError
    }
    // Classifier only: an http media *page* does not
    // warn unless its path is executable-type.
    warnIfInsecureExecutable(url)
    var tools = ToolDiscovery.discover()
    // Phase 22 (H2): populate yt-dlp version so fast mode
    // can gate on the security floor (nil = aria2 external
    // downloader stays off, concurrent fragments remain).
    if let ytDlp = tools.ytDlp {
        let semaphore = DispatchSemaphore(value: 0)
        let versionBox = VersionResultBox()
        Task {
            versionBox.set(
                await ToolDiscovery.version(of: ytDlp)
            )
            semaphore.signal()
        }
        semaphore.wait()
        tools.ytDlpVersion = versionBox.get()
    }
    guard tools.canDownload else {
        print("error: yt-dlp is not installed.")
        print("Install it with: \(MediaTool.ytDlp.installCommand)")
        return CLIExit.downloadFailed
    }
    if tools.ffmpeg == nil {
        print("warning: ffmpeg not found; merging and audio "
            + "extraction may fail.")
        print("Install it with: \(MediaTool.ffmpeg.installCommand)")
    }
    print("Media: \(format.displayName)")
    print("Saving to: \(destination.path)")

    let downloader = MediaDownloader(tools: tools)
    let box = MediaDownloaderBox()
    box.set(downloader)
    signal(SIGINT, SIG_IGN)
    let signalSource = DispatchSource.makeSignalSource(
        signal: SIGINT,
        queue: DispatchQueue.global()
    )
    signalSource.setEventHandler {
        print("\nCancelling... (re-run the same command to resume)")
        box.cancel()
    }
    signalSource.resume()
    defer { signalSource.cancel() }

    let request = MediaRequest(
        url: url,
        format: format,
        destinationDirectory: destination,
        playlist: playlist,
        fastDownload: fastDownload
    )
    let exitBox = ExitCodeBox()
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        // Phase 32: every reported output path, for
        // quarantine-all at the end (playlists produce
        // many files; the last one is not the only one).
        // Phase 34: fetched paths only — an
        // already-downloaded path is a pre-existing
        // file, never re-quarantined as if just fetched.
        var outputPaths: [String] = []
        var outcome = MediaDownloadOutcome()
        for await event in downloader.events(for: request) {
            outcome.record(event)
            switch event {
            case .progress(let percent, let total, let speed,
                           let eta):
                // Phase 22 (M7): clamp/cap tool numbers.
                let clampedPercent = percent.isFinite
                    ? min(max(percent, 0), 100) : 0
                var line = "\rDownloading: "
                    + String(format: "%.1f%%", clampedPercent)
                if let total = cappedToolText(total) {
                    line += " of \(total)"
                }
                if let speed = cappedToolText(speed) {
                    line += " at \(speed)"
                }
                if let eta = cappedToolText(eta) {
                    line += " ETA \(eta)"
                }
                line += "        "
                FileHandle.standardOutput.write(Data(line.utf8))
            case .destination(let path):
                outputPaths.append(path)
                print("\nDestination: \(path)")
            case .merging(let path):
                outputPaths.append(path)
                print("\nMerging into: \(path)")
            case .extractingAudio(let path):
                outputPaths.append(path)
                print("\nExtracting audio: \(path)")
            case .alreadyDownloaded(let path):
                print("\nAlready downloaded"
                    + (path.map { ": \($0)" } ?? "")
                    + " (existing file left unchanged)")
            case .error(let message):
                print("\nerror: \(message)")
            case .finished(let filePath):
                // Phase 34: --no-overwrites skip. Nothing
                // was fetched, so do not claim a download
                // happened and do not re-quarantine the
                // pre-existing file.
                if outcome.nothingFetched {
                    print("\nAlready downloaded — nothing "
                        + "was fetched; the existing file "
                        + "was left unchanged.")
                    if let filePath {
                        print("Existing file: \(filePath)")
                    }
                    exitBox.set(CLIExit.ok)
                    break
                }
                print("\nMedia download complete.")
                if outcome.sawAlreadyDownloaded {
                    print("Note: some items were already "
                        + "downloaded and were left "
                        + "unchanged.")
                }
                if let filePath,
                   !outcome.alreadyDownloadedPaths
                       .contains(filePath) {
                    outputPaths.append(filePath)
                }
                // Phase 32: quarantine ALL output files
                // contained in the destination (tool-
                // reported paths are untrusted; anything
                // resolving outside is skipped, never
                // marked). Previously only the last file
                // was marked, with no containment check.
                // Phase 34: report the marked count so a
                // capped/empty walk is visible, not silent.
                let marked = Quarantine.applyAll(
                    to: outputPaths,
                    containedIn: request.destinationDirectory
                )
                print("Quarantine marked \(marked) "
                    + "file(s).")
                if let filePath {
                    print("Saved to: \(filePath)")
                }
                exitBox.set(CLIExit.ok)
            case .failed(let message):
                print("\nMedia download failed: \(message)")
                exitBox.set(CLIExit.downloadFailed)
            case .cancelled:
                print("\nMedia download cancelled.")
                exitBox.set(CLIExit.paused)
            }
        }
        semaphore.signal()
    }
    semaphore.wait()
    return exitBox.get()
}


// MARK: - Torrent command (Phase 11)

/// Thread-safe holder so the Ctrl-C handler can reach the
/// running torrent downloader. `@unchecked Sendable`
/// justification: the reference is guarded by `lock`.
final class TorrentDownloaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var downloader: TorrentDownloader?
    func set(_ newValue: TorrentDownloader?) {
        lock.lock()
        downloader = newValue
        lock.unlock()
    }
    func cancel() {
        lock.lock()
        let current = downloader
        lock.unlock()
        current?.cancel()
    }
}

/// Runs `FluxoraCLI torrent <magnet|.torrent> [--to <dir>]
/// [--seed-minutes <n>] [--select-file <1,3>]` via the
/// external aria2c tool, or with `--show-files` just
/// lists the torrent's files and exits (Phase 15).
/// Torrent jobs are not recorded in the database (in-memory
/// only, same as the app); aria2's `.aria2` control file
/// resumes partials on re-run. No seeding by default.
func runTorrent(arguments: [String]) -> Int32 {
    let usage = "usage: FluxoraCLI torrent "
        + "<magnet|.torrent> [--to <directory>] "
        + "[--seed-minutes <n>] [--select-file <1,3>] | "
        + "FluxoraCLI torrent --show-files "
        + "<magnet|.torrent>"
    var input: String?
    var seedMinutes = 0
    var showFiles = false
    var selectedFileIndices: [Int]?
    var destination = FileManager.default
        .homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads", isDirectory: true)
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        switch argument {
        case "--to":
            index += 1
            guard index < arguments.count else {
                print(usage)
                return CLIExit.usageError
            }
            let expanded = (arguments[index] as NSString)
                .expandingTildeInPath
            destination = URL(
                fileURLWithPath: expanded, isDirectory: true
            )
        case "--seed-minutes":
            index += 1
            guard index < arguments.count,
                  let minutes = Int(arguments[index]),
                  minutes >= 0
            else {
                print(usage)
                return CLIExit.usageError
            }
            seedMinutes = minutes
        case "--show-files":
            showFiles = true
        case "--select-file":
            index += 1
            guard index < arguments.count else {
                print(usage)
                return CLIExit.usageError
            }
            do {
                selectedFileIndices = try TorrentFileSelection
                    .parse(arguments[index])
            } catch {
                print("error: \(error)")
                print(usage)
                return CLIExit.usageError
            }
        default:
            if argument.hasPrefix("--select-file=") {
                do {
                    selectedFileIndices =
                        try TorrentFileSelection.parse(
                            String(argument.dropFirst(
                                "--select-file=".count
                            ))
                        )
                } catch {
                    print("error: \(error)")
                    print(usage)
                    return CLIExit.usageError
                }
            } else if argument.hasPrefix("--")
                || input != nil {
                print(usage)
                return CLIExit.usageError
            } else {
                input = argument
            }
        }
        index += 1
    }
    guard let input else {
        print(usage)
        return CLIExit.usageError
    }
    if showFiles, selectedFileIndices != nil {
        print("error: --show-files only lists files; "
            + "drop --select-file.")
        print(usage)
        return CLIExit.usageError
    }
    let source: TorrentSource
    do {
        source = try TorrentSource.parse(input)
    } catch {
        print("error: \(error)")
        return CLIExit.usageError
    }
    warnIfInsecureTorrentLink(source)
    let tools = TorrentToolDiscovery.discover()
    guard tools.canDownload else {
        print("error: aria2c is not installed.")
        print("Install it with: "
            + TorrentTool.aria2c.installCommand)
        return CLIExit.downloadFailed
    }
    if showFiles {
        // Phase 15: list and exit 0. Magnet metadata is
        // fetched from peers (metadata only, ~60 s cap in
        // TorrentFileLister); Ctrl-C aborts the process.
        print("Torrent: \(source.displayTitle)")
        let exitBox = ExitCodeBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            do {
                let files = try await TorrentFileLister(
                    tools: tools
                ).listFiles(for: source)
                print("Files (\(files.count)):")
                for entry in files {
                    var line = "  \(entry.index). "
                        + entry.path
                    if let size = entry.sizeText {
                        line += " (\(size))"
                    } else if let bytes = entry.sizeBytes {
                        line += " (\(formatBytes(bytes)))"
                    }
                    print(line)
                }
                print("Download a subset with: "
                    + "--select-file <numbers, e.g. 1,3>")
                exitBox.set(CLIExit.ok)
            } catch {
                print("error: \(error)")
                exitBox.set(CLIExit.downloadFailed)
            }
            semaphore.signal()
        }
        semaphore.wait()
        return exitBox.get()
    }
    print("Torrent: \(source.displayTitle)")
    print("Saving to: \(destination.path)")
    // Phase 32: hash-only magnets announce to public
    // trackers/DHT; say so before starting.
    if case .magnet(let link) = source,
       let warning = link.peerDiscoveryWarning {
        print("warning: \(warning)")
    }
    if let selectedFileIndices {
        print("Files: "
            + selectedFileIndices.map(String.init)
                .joined(separator: ", ")
            + " (others skipped)")
    }
    print(seedMinutes > 0
        ? "Seeding: \(seedMinutes) minutes after completion"
        : "Seeding: off (exits on completion)")

    let downloader = TorrentDownloader(tools: tools)
    let box = TorrentDownloaderBox()
    box.set(downloader)
    signal(SIGINT, SIG_IGN)
    let signalSource = DispatchSource.makeSignalSource(
        signal: SIGINT,
        queue: DispatchQueue.global()
    )
    signalSource.setEventHandler {
        print("\nCancelling... (re-run the same command "
            + "to resume)")
        box.cancel()
    }
    signalSource.resume()
    defer { signalSource.cancel() }

    let request = TorrentRequest(
        source: source,
        destinationDirectory: destination,
        seedMinutes: seedMinutes,
        selectedFileIndices: selectedFileIndices
    )
    let exitBox = ExitCodeBox()
    let semaphore = DispatchSemaphore(value: 0)
    Task {
        // Phase 32: every reported output path, for
        // quarantine-all at the end.
        var outputPaths: [String] = []
        for await event in downloader.events(for: request) {
            switch event {
            case .progress(let percent, let downloaded,
                           let total, let peers, let seeds,
                           let downloadSpeed,
                           let uploadSpeed, let eta):
                var line = "\rDownloading:"
                if let percent, percent.isFinite {
                    line += String(
                        format: " %.0f%%",
                        min(max(percent, 0), 100)
                    )
                } else {
                    line += " fetching metadata..."
                }
                if let downloaded = cappedToolText(downloaded),
                   let total = cappedToolText(total) {
                    line += " \(downloaded)/\(total)"
                }
                if let peers {
                    line += " peers:\(min(max(peers, 0), 1_000_000))"
                }
                if let seeds {
                    line += " seeds:\(min(max(seeds, 0), 1_000_000))"
                }
                if let downloadSpeed = cappedToolText(downloadSpeed) {
                    line += " DL:\(downloadSpeed)"
                }
                if let uploadSpeed = cappedToolText(uploadSpeed) {
                    line += " UL:\(uploadSpeed)"
                }
                if let eta = cappedToolText(eta) {
                    line += " ETA:\(eta)"
                }
                line += "        "
                FileHandle.standardOutput.write(Data(line.utf8))
            case .file(let path):
                outputPaths.append(path)
                print("\nFile: \(path)")
            case .downloadComplete(let path):
                outputPaths.append(path)
                print("\nDownload complete: \(path)")
                if seedMinutes > 0 {
                    print("Seeding for \(seedMinutes) "
                        + "minutes (Ctrl-C to stop)...")
                }
            case .error(let message):
                print("\nerror: \(message)")
            case .finished(let filePath):
                print("\nTorrent download complete.")
                if let filePath {
                    outputPaths.append(filePath)
                }
                // Phase 32: quarantine EVERY output file
                // (a directory mark does not propagate),
                // contained in the destination — tool-
                // reported paths resolving outside are
                // skipped, never marked. Phase 34:
                // report the marked count.
                let marked = Quarantine.applyAll(
                    to: outputPaths,
                    containedIn: request.destinationDirectory
                )
                print("Quarantine marked \(marked) "
                    + "file(s).")
                if let filePath {
                    print("Saved to: \(filePath)")
                }
                exitBox.set(CLIExit.ok)
            case .failed(let message):
                print("\nTorrent download failed: \(message)")
                // Phase 34 belt-and-braces until
                // TorrentDownloader delegates to
                // TorrentFailureMessage (NOTES-E hunk):
                // aria2 exit 13 is the designed
                // never-overwrite refusal.
                if message.contains("exited with code 13")
                    || message.contains(
                        "File already exists"
                    ) {
                    print("A file with that name already "
                        + "exists in the destination "
                        + "folder; it was left unchanged. "
                        + "Move or rename it, or choose "
                        + "a different folder, then try "
                        + "again.")
                }
                exitBox.set(CLIExit.downloadFailed)
            case .cancelled:
                print("\nTorrent download cancelled.")
                exitBox.set(CLIExit.paused)
            }
        }
        semaphore.signal()
    }
    semaphore.wait()
    return exitBox.get()
}

// MARK: - Discover command (Phase 13)

/// Search authorized sources and print results. Read-only:
/// downloading is done by passing a printed URL to
/// `FluxoraCLI download`.
func runDiscover(arguments: [String]) -> Int32 {
    let usage = "usage: FluxoraCLI discover <query> "
        + "[--source archive|gutenberg]"
    var source: DiscoverSource = .internetArchive
    var queryParts: [String] = []
    var index = 0
    while index < arguments.count {
        let argument = arguments[index]
        if argument == "--source" {
            index += 1
            guard index < arguments.count else {
                print(usage)
                return CLIExit.usageError
            }
            switch arguments[index] {
            case "archive":
                source = .internetArchive
            case "gutenberg":
                source = .projectGutenberg
            default:
                print(usage)
                return CLIExit.usageError
            }
        } else if argument.hasPrefix("--") {
            print(usage)
            return CLIExit.usageError
        } else {
            queryParts.append(argument)
        }
        index += 1
    }
    let query = queryParts.joined(separator: " ")
    guard !query.isEmpty else {
        print(usage)
        return CLIExit.usageError
    }

    final class Box: @unchecked Sendable {
        var code: Int32 = CLIExit.downloadFailed
    }
    let box = Box()
    let semaphore = DispatchSemaphore(value: 0)
    let client = DiscoverClient()
    Task {
        do {
            let results = try await client.search(
                source: source, query: query
            )
            if results.isEmpty {
                print("No results for \"\(query)\" on "
                    + source.label + ".")
            }
            for (offset, result) in
                results.enumerated() {
                var line = "\(offset + 1). \(result.title)"
                if let creator = result.creator,
                   !creator.isEmpty {
                    line += " — \(creator)"
                }
                if let year = result.year {
                    line += " (\(year))"
                }
                line += " [\(result.source.badge)]"
                print(line)
                let link = result.downloadURL?
                    .absoluteString
                    ?? result.detailURL.absoluteString
                print("   \(link)")
            }
            box.code = CLIExit.ok
        } catch {
            let message = (error as? LocalizedError)?
                .errorDescription ?? "\(error)"
            print("error: \(message)")
            box.code = CLIExit.downloadFailed
        }
        semaphore.signal()
    }
    semaphore.wait()
    return box.code
}

// Argument parsing — no force-unwraps on external input.
let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    printHelp()
    exit(CLIExit.usageError)
}

switch arguments[1] {
case "--help", "-h":
    printHelp()
case "--version", "-v":
    print("Fluxora CLI v1.16.2")
case "self-check":
    exit(selfCheck() ? CLIExit.ok : CLIExit.selfCheckFailed)
case "range":
    guard arguments.count == 4,
          let start = Int64(arguments[2]),
          let end = Int64(arguments[3])
    else {
        print("usage: FluxoraCLI range <start> <end>")
        exit(CLIExit.usageError)
    }
    guard let range = DownloadByteRange(start: start, end: end) else {
        print("invalid range (must satisfy start >= 0, end >= start)")
        exit(CLIExit.usageError)
    }
    print(range.httpRangeHeader ?? "(empty range — no HTTP range request)")
case "states":
    guard arguments.count == 3 else {
        print("usage: FluxoraCLI states <state>")
        exit(CLIExit.usageError)
    }
    let stateName = arguments[2]
    guard let state = DownloadState.allCases.first(where: {
        String(describing: $0).lowercased() == stateName.lowercased()
    }) else {
        print("unknown state '\(stateName)'. Valid states: " +
              DownloadState.allCases.map { String(describing: $0) }.joined(separator: ", "))
        exit(CLIExit.usageError)
    }
    let machine = DownloadStateMachine(state: state)
    let next = machine.possibleNextStates.sorted {
        String(describing: $0) < String(describing: $1)
    }
    if next.isEmpty {
        print("\(state): no transitions (terminal)")
    } else {
        print("\(state): " + next.map { String(describing: $0) }.joined(separator: ", "))
    }
case "download":
    exit(runDownload(arguments: Array(arguments.dropFirst(2))))
case "list":
    exit(runList(arguments: Array(arguments.dropFirst(2))))
case "resume":
    exit(runResume(arguments: Array(arguments.dropFirst(2))))
case "cancel":
    exit(runCancelOrRemove(arguments: Array(arguments.dropFirst(2)), remove: false))
case "remove":
    exit(runCancelOrRemove(arguments: Array(arguments.dropFirst(2)), remove: true))
case "add":
    exit(runQueueAdd(arguments: Array(arguments.dropFirst(2))))
case "run":
    exit(runQueueRun(arguments: Array(arguments.dropFirst(2))))
case "queue":
    exit(runQueueList(arguments: Array(arguments.dropFirst(2))))
case "media":
    exit(runMedia(arguments: Array(arguments.dropFirst(2))))
case "torrent":
    exit(runTorrent(arguments: Array(arguments.dropFirst(2))))
case "discover":
    exit(runDiscover(arguments: Array(arguments.dropFirst(2))))
default:
    print("unknown command '\(arguments[1])'")
    printHelp()
    exit(CLIExit.usageError)
}
