import Foundation

// Phase 15 torrent file picker: list the files inside a
// torrent before downloading, so the user can select a
// subset (`--select-file`). The listing comes from aria2
// itself (`--show-files`), never from Fluxora parsing
// bencode, so indices always match what aria2 will use.
//
// Verified `--show-files` output shape (aria2 1.37 manual
// example plus a real three-file listing):
//
//     Mode: multi
//     Piece Length: 32KiB
//     Total Length: 362KiB (371,000)
//     Name: data
//     Files:
//     idx|path/length
//     ===+==========================
//       1|./data/video.mkv
//        |292KiB (300,000)
//       2|./data/sub/readme.txt
//        |0.9KiB (1,000)
//
// Two lines per file: index|path, then a continuation
// line with the formatted size and the exact byte count
// in parentheses. Older aria2 separated entries with
// `---+---` rules. The parser below is deliberately
// tolerant about format: it also accepts a one-line
// variant (`1|folder/file.mkv|1.2GiB`, optionally
// followed by completed-length/bitfield columns) and
// ignores lines it does not recognise. Phase 23 adds
// fail-closed validation on the result (see
// TorrentShowFilesParser): indices must be contiguous
// from 1, entry count and path length are capped, and
// paths with control/bidi characters reject the whole
// listing — a garbled or spoofed listing must not drive
// `--select-file` choices. Rejection degrades to "no
// file list" (download-all still works), never a crash.

/// One file inside a torrent, as reported by
/// `aria2c --show-files`.
public struct TorrentFileEntry: Sendable, Equatable,
    Identifiable
{
    /// aria2's 1-based file index (the `--select-file`
    /// index). Stable for a given torrent.
    public let index: Int
    /// Path inside the torrent, e.g.
    /// `data/sub/readme.txt` (aria2's leading `./` is
    /// stripped).
    public let path: String
    /// aria2's formatted size, e.g. `292KiB`, when the
    /// listing carried one.
    public let sizeText: String?
    /// Size in bytes: exact when aria2 printed the
    /// parenthesised byte count, otherwise approximated
    /// from `sizeText` (KiB/MiB/GiB are binary units).
    public let sizeBytes: Int64?

    public var id: Int { index }

    /// Last path component, for compact rows.
    public var displayName: String {
        path.split(separator: "/").last.map(String.init)
            ?? path
    }

    public init(
        index: Int,
        path: String,
        sizeText: String? = nil,
        sizeBytes: Int64? = nil
    ) {
        self.index = index
        self.path = path
        self.sizeText = sizeText
        self.sizeBytes = sizeBytes
    }
}

/// Pure parser for `aria2c --show-files` output
/// (unit-tested with fixture strings).
public enum TorrentShowFilesParser {
    /// Phase 23 caps: a listing with more entries than
    /// this, or a longer path, rejects the whole listing
    /// (empty result). 10,000 files is far beyond a
    /// pickable list; the user can still download all.
    public static let maxEntries = 10_000
    public static let maxPathCharacters = 2_048

    /// Whether an entry path may appear in the picker
    /// (Phase 23, pure/unit-tested): non-empty, bounded,
    /// no control characters (incl. tab/newline — a name
    /// containing one cannot be represented unambiguously
    /// in aria2's line output) and no bidi controls.
    static func isAcceptableEntryPath(
        _ path: String
    ) -> Bool {
        guard !path.isEmpty,
              path.count <= maxPathCharacters
        else { return false }
        return !path.unicodeScalars.contains { scalar in
            scalar.value < 0x20
                || (scalar.value >= 0x7F && scalar.value <= 0x9F)
                || (scalar.value >= 0x202A && scalar.value <= 0x202E)
                || (scalar.value >= 0x2066 && scalar.value <= 0x2069)
        }
    }

    public static func parse(
        _ output: String
    ) -> [TorrentFileEntry] {
        var entries: [TorrentFileEntry] = []
        var seenIndices: Set<Int> = []
        var pending: TorrentFileEntry?
        var overflow = false

        func flushPending() {
            guard let entry = pending else { return }
            pending = nil
            // First occurrence of an index wins; a repeated
            // index means garbled output, not a real file.
            if !seenIndices.contains(entry.index) {
                seenIndices.insert(entry.index)
                entries.append(entry)
                if entries.count > maxEntries {
                    overflow = true
                }
            }
        }

        func applySize(
            _ size: (text: String, bytes: Int64?)
        ) {
            guard let entry = pending else { return }
            pending = TorrentFileEntry(
                index: entry.index,
                path: entry.path,
                sizeText: size.text,
                sizeBytes: size.bytes
            )
            flushPending()
        }

        for rawLine in output.split(
            whereSeparator: { $0.isNewline }
        ) {
            let line = String(rawLine).trimmingCharacters(
                in: .whitespaces
            )
            if line.isEmpty { continue }
            if isHeaderOrRule(line) {
                flushPending()
                continue
            }
            if line.contains("|") {
                let parts = line.split(
                    separator: "|",
                    omittingEmptySubsequences: false
                ).map {
                    String($0).trimmingCharacters(
                        in: .whitespaces
                    )
                }
                if let index = Int(parts[0]), index > 0,
                   parts.count >= 2 {
                    flushPending()
                    var path: String
                    var size: (text: String, bytes: Int64?)?
                    if parts.count >= 3,
                       let parsed = parseSize(parts[2]),
                       isSizeColumnTail(parts.dropFirst(3)) {
                        // One-line variant:
                        // 1|folder/file.mkv|1.2GiB[|…]
                        path = parts[1]
                        size = parsed
                    } else {
                        // Two-line format; re-join so a path
                        // containing "|" survives intact.
                        path = parts.dropFirst()
                            .joined(separator: "|")
                    }
                    path = cleanPath(path)
                    // Phase 23: a bad path (empty, over-long,
                    // control/bidi characters) rejects the
                    // entry; the contiguity check below then
                    // rejects the whole listing.
                    guard isAcceptableEntryPath(path)
                    else { continue }
                    if index > maxEntries {
                        overflow = true
                    }
                    pending = TorrentFileEntry(
                        index: index,
                        path: path,
                        sizeText: size?.text,
                        sizeBytes: size?.bytes
                    )
                    if size != nil { flushPending() }
                    continue
                }
                if parts[0].isEmpty, parts.count >= 2,
                   pending != nil,
                   let parsed = parseSize(parts[1]) {
                    // Size continuation line: `   |292KiB …`
                    applySize(parsed)
                }
                // Any other pipe line is garbage: ignore it
                // rather than failing the whole listing.
                continue
            }
            // A bare size line after an index line (no pipe)
            // is accepted too; everything else (Mode:,
            // Name:, FILE:, summaries) is ignored.
            if pending != nil, let parsed = parseSize(line) {
                applySize(parsed)
            }
        }
        flushPending()
        // Phase 23 fail-closed result validation: capped
        // count, and indices exactly 1...count contiguous
        // (aria2 numbers files that way; a gap, a start
        // above 1, or a missing entry means the output
        // was garbled/spoofed and must not drive
        // --select-file). Empty stays empty.
        guard !overflow else { return [] }
        let sorted = entries.sorted { $0.index < $1.index }
        guard sorted.enumerated().allSatisfy({ pair in
            pair.element.index == pair.offset + 1
        }) else { return [] }
        return sorted
    }

    /// `idx|path/length` header and `===+===` / `---+---`
    /// rules between entries.
    private static func isHeaderOrRule(
        _ line: String
    ) -> Bool {
        if line.hasPrefix("idx|") { return true }
        let ruleCharacters: Set<Character> = ["=", "-", "+", "|", " "]
        return line.allSatisfy { ruleCharacters.contains($0) }
            && (line.contains("=") || line.contains("-"))
    }

    /// Columns after a one-line size must look like a
    /// completed length / bitfield, otherwise the third
    /// column was really part of the path.
    private static func isSizeColumnTail(
        _ tail: ArraySlice<String>
    ) -> Bool {
        tail.allSatisfy { column in
            column.isEmpty
                || parseSize(column) != nil
                || column.allSatisfy { $0.isHexDigit }
        }
    }

    /// Strips aria2's leading `./` (repeatedly, just in
    /// case) so rows show `data/file.mkv`, not
    /// `./data/file.mkv`.
    private static func cleanPath(_ path: String) -> String {
        var cleaned = path.trimmingCharacters(
            in: .whitespaces
        )
        while cleaned.hasPrefix("./") {
            cleaned = String(cleaned.dropFirst(2))
        }
        return cleaned
    }

    /// Parses an aria2 size: `292KiB (300,000)`, `99.9MiB`,
    /// `1.2GiB`, `45KiB`, `0B`, or a bare byte count.
    /// Returns the formatted text (without the exact-count
    /// parenthesis) and bytes — exact when the parenthesis
    /// is present, approximated from the unit otherwise.
    /// Nil when the text is not size-like at all.
    static func parseSize(
        _ raw: String
    ) -> (text: String, bytes: Int64?)? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        var exactBytes: Int64?
        if let open = text.firstIndex(of: "("),
           text.hasSuffix(")") {
            let inside = text[
                text.index(after: open)
                    ..< text.index(before: text.endIndex)
            ]
            if inside.allSatisfy({
                $0.isNumber || $0 == "," || $0 == " "
            }), let value = Int64(
                inside.filter { $0.isNumber }
            ) {
                exactBytes = value
                text = String(text[..<open])
                    .trimmingCharacters(in: .whitespaces)
                if text.isEmpty {
                    return (
                        text: raw.trimmingCharacters(
                            in: .whitespaces
                        ),
                        bytes: exactBytes
                    )
                }
            }
        }
        var numberText = ""
        var unitText = ""
        for character in text {
            if unitText.isEmpty,
               character.isNumber || character == "."
                   || character == "," {
                numberText.append(character)
            } else if character == " ", unitText.isEmpty,
                      !numberText.isEmpty {
                continue // "292 KiB"
            } else {
                unitText.append(character)
            }
        }
        guard let value = Double(
            numberText.replacingOccurrences(of: ",", with: "")
        ), value >= 0 else { return nil }
        let multiplier: Double
        switch unitText.lowercased() {
        case "", "b":
            multiplier = 1
        case "k", "kib":
            multiplier = 1_024
        case "kb":
            multiplier = 1_000
        case "m", "mib":
            multiplier = 1_024 * 1_024
        case "mb":
            multiplier = 1_000 * 1_000
        case "g", "gib":
            multiplier = 1_024 * 1_024 * 1_024
        case "gb":
            multiplier = 1_000 * 1_000 * 1_000
        case "t", "tib":
            multiplier = 1_024 * 1_024 * 1_024 * 1_024
        case "tb":
            multiplier = 1_000 * 1_000 * 1_000 * 1_000
        case "p", "pib":
            multiplier = 1_024 * 1_024 * 1_024 * 1_024 * 1_024
        default:
            return nil
        }
        let approximate = value * multiplier
        let bytes = exactBytes ?? (
            approximate <= Double(Int64.max)
                ? Int64(approximate.rounded())
                : Int64.max
        )
        return (text: text, bytes: bytes)
    }
}

/// Validation for a user-typed file selection such as
/// `1,3` (CLI `--select-file`). Pure and unit-tested;
/// ranges (`1-3`) are deliberately not accepted so the
/// selection always names exact `--show-files` indices.
public enum TorrentFileSelection {
    public static func parse(_ text: String) throws -> [Int] {
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmed.isEmpty else {
            throw TorrentFileSelectionError.empty
        }
        var indices: [Int] = []
        for part in trimmed.split(
            separator: ",", omittingEmptySubsequences: false
        ) {
            let piece = String(part).trimmingCharacters(
                in: .whitespaces
            )
            guard let value = Int(piece), value > 0 else {
                throw TorrentFileSelectionError.invalid(piece)
            }
            indices.append(value)
        }
        return Array(Set(indices)).sorted()
    }
}

public enum TorrentFileSelectionError: Error, Equatable,
    CustomStringConvertible
{
    case empty
    case invalid(String)

    public var description: String {
        switch self {
        case .empty:
            return "File selection is empty: use "
                + "comma-separated file numbers from "
                + "--show-files, e.g. 1,3."
        case .invalid(let piece):
            return "Invalid file selection \"\(piece)\": "
                + "use comma-separated positive file "
                + "numbers from --show-files, e.g. 1,3."
        }
    }
}

public enum TorrentFileListError: Error, Equatable,
    CustomStringConvertible
{
    case aria2NotInstalled
    /// Magnet metadata did not arrive from peers in time.
    case metadataTimedOut(seconds: Int)
    case aria2Failed(message: String)
    case noFilesFound

    public var description: String {
        switch self {
        case .aria2NotInstalled:
            return "aria2c is not installed. Install it "
                + "with: "
                + TorrentTool.aria2c.installCommand
        case .metadataTimedOut(let seconds):
            return "Could not fetch the file list from "
                + "peers within \(seconds) seconds. You "
                + "can download without choosing files "
                + "(all files), try again, or use a "
                + ".torrent file."
        case .aria2Failed(let message):
            return message
        case .noFilesFound:
            return "aria2 did not report any files in "
                + "this torrent."
        }
    }
}

/// Fetches the file list for a torrent source (Phase 15).
///
/// - `.torrent` file: `aria2c --show-files` directly.
/// - Remote `.torrent` link: fetched and validated via
///   the existing `TorrentDownloader.fetchTorrentFile`
///   path, then `--show-files` on the local copy.
/// - Magnet: metadata-only fetch
///   (`--bt-metadata-only=true --bt-save-metadata=true`
///   into a unique temp directory, same peer-discovery
///   gate as a real download), then `--show-files` on the
///   saved `<infohash>.torrent`. No file data is
///   downloaded. Bounded by `magnetTimeout` (default
///   60 s) and cancellable via task cancellation; both
///   terminate the aria2c process. A magnet with no
///   reachable peers therefore fails with a clear
///   timeout error instead of hanging the sheet — the
///   user can still download all files without picking.
public struct TorrentFileLister: Sendable {
    private let tools: TorrentTools

    public static let defaultMagnetTimeout: TimeInterval = 60

    public init(tools: TorrentTools) {
        self.tools = tools
    }

    public func listFiles(
        for source: TorrentSource,
        magnetTimeout: TimeInterval =
            TorrentFileLister.defaultMagnetTimeout
    ) async throws -> [TorrentFileEntry] {
        guard let aria2c = tools.aria2c else {
            throw TorrentFileListError.aria2NotInstalled
        }
        switch source {
        case .torrentFile(let url):
            return try await showFiles(
                aria2c: aria2c, torrentFile: url
            )
        case .remoteTorrentFile(let url):
            let localFile = try await TorrentDownloader
                .fetchTorrentFile(from: url)
            return try await showFiles(
                aria2c: aria2c, torrentFile: localFile
            )
        case .magnet(let link):
            return try await listMagnetFiles(
                aria2c: aria2c,
                link: link,
                timeout: max(magnetTimeout, 1)
            )
        }
    }

    private func showFiles(
        aria2c: URL,
        torrentFile: URL
    ) async throws -> [TorrentFileEntry] {
        // Phase 23: local .torrent size cap before aria2
        // parses it (covers user files, the fetched
        // remote copy, and magnet-saved metadata alike).
        do {
            try TorrentFileSizeValidator.validate(
                fileAt: torrentFile
            )
        } catch {
            throw TorrentFileListError.aria2Failed(
                message: String(describing: error)
            )
        }
        let result = try await Aria2ProcessRunner.run(
            executable: aria2c,
            arguments: [
                "--no-conf=true",
                "--show-files=true",
                // Phase 23: listing must not follow a
                // metalink or save metadata anywhere.
                "--follow-metalink=false",
                "--bt-save-metadata=false",
                torrentFile.path,
            ],
            // Local file: this is normally instant. The
            // timeout only guards against a wedged aria2c.
            timeout: 30
        )
        if result.timedOut {
            throw TorrentFileListError.aria2Failed(
                message: "aria2 took too long to list "
                    + "the files in "
                    + "\(torrentFile.lastPathComponent)."
            )
        }
        guard result.status == 0 else {
            throw TorrentFileListError.aria2Failed(
                message: Self.failureMessage(
                    result,
                    fallback: "aria2 could not read "
                        + "\(torrentFile.lastPathComponent) "
                        + "(exit code \(result.status))."
                )
            )
        }
        let entries = TorrentShowFilesParser.parse(
            result.stdout
        )
        guard !entries.isEmpty else {
            throw TorrentFileListError.noFilesFound
        }
        return entries
    }

    private func listMagnetFiles(
        aria2c: URL,
        link: MagnetLink,
        timeout: TimeInterval
    ) async throws -> [TorrentFileEntry] {
        // Unique directory per attempt: aria2 does not
        // save metadata if `<infohash>.torrent` already
        // exists, and concurrent picks must not collide.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "fluxora-metadata-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        var arguments: [String] = [
            "--no-conf=true",
            "--dir=\(directory.path)",
            // Metadata only: fetch the torrent info from
            // peers and save it as <infohash>.torrent;
            // download none of the files it describes.
            "--bt-metadata-only=true",
            // The one flow that NEEDS saved metadata: the
            // saved <infohash>.torrent is what --show-files
            // then lists. Every other aria2 invocation in
            // Fluxora passes --bt-save-metadata=false.
            "--bt-save-metadata=true",
            "--follow-metalink=false",
            "--summary-interval=0",
            "--show-console-readout=false",
            "--enable-color=false",
            "--console-log-level=notice",
            "--bt-max-peers=50",
            // Never seed from a metadata fetch.
            "--seed-time=0",
        ]
        // Phase 22 (M1): public trackers/DHT/PEX/LPD only
        // for a hash-only magnet; a magnet with its own
        // trackers gets discovery explicitly off, exactly
        // as in a real download. Seeding stays off above.
        arguments += TorrentArguments
            .discoveryArguments(forMagnet: link)
        // Magnet URI verbatim, as in a real download.
        arguments.append(link.rawValue)

        let result = try await Aria2ProcessRunner.run(
            executable: aria2c,
            arguments: arguments,
            timeout: timeout
        )
        if result.timedOut {
            throw TorrentFileListError.metadataTimedOut(
                seconds: Int(timeout.rounded())
            )
        }
        // The saved file is named by hex info-hash, which
        // is not derivable from a base32 magnet without
        // decoding it — just take the .torrent aria2
        // saved in our private directory. A non-zero exit
        // with a saved file still lists: the metadata is
        // complete enough for aria2 to have written it.
        let saved = (
            try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
        )?.filter {
            $0.pathExtension.lowercased() == "torrent"
        }.sorted { $0.path < $1.path }.first
        guard let saved else {
            throw TorrentFileListError.aria2Failed(
                message: Self.failureMessage(
                    result,
                    fallback: "Could not fetch torrent "
                        + "metadata from peers. You can "
                        + "download without choosing files "
                        + "(all files), or use a .torrent "
                        + "file."
                )
            )
        }
        return try await showFiles(
            aria2c: aria2c, torrentFile: saved
        )
    }

    /// Best-effort human message from aria2 output: the
    /// last error-looking line, else the output tail.
    private static func failureMessage(
        _ result: Aria2RunResult,
        fallback: String
    ) -> String {
        let lines = (result.stdout + "\n" + result.stderr)
            .split(whereSeparator: { $0.isNewline })
            .map {
                String($0).trimmingCharacters(
                    in: .whitespaces
                )
            }
            .filter { !$0.isEmpty }
        if let errorLine = lines.last(where: {
            $0.contains("[ERROR]")
                || $0.contains("Download aborted")
                || $0.hasPrefix("Exception:")
        }) {
            return String(errorLine.prefix(300))
        }
        if let last = lines.last,
           !last.hasPrefix("[#"),
           !last.hasPrefix("***") {
            return String(last.prefix(300))
        }
        return fallback
    }
}

/// Captured result of one short-lived aria2c run.
struct Aria2RunResult: Sendable {
    let status: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
}

/// Runs aria2c to completion capturing stdout/stderr,
/// with a timeout and task-cancellation both terminating
/// the process. Mirrors `TorrentDownloader`'s subprocess
/// pattern (pipes + readability handlers, sane PATH for
/// GUI apps); unlike a download there is no event stream,
/// just the captured output.
enum Aria2ProcessRunner {
    static func run(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> Aria2RunResult {
        if Task.isCancelled { throw CancellationError() }
        let box = Aria2ProcessBox()
        let clampedTimeout = min(max(timeout, 0.1), 3_600)
        let timeoutTask = Task {
            try? await Task.sleep(
                nanoseconds: UInt64(
                    clampedTimeout * 1_000_000_000
                )
            )
            if !Task.isCancelled {
                box.requestTimeout()
            }
        }
        defer { timeoutTask.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (
                    continuation: CheckedContinuation<
                        Aria2RunResult, Error
                    >
                ) in
                box.setContinuation(continuation)
                // Phase 22 (M9/M11): own process group so
                // timeout/cancel signals the whole tree,
                // allowlisted environment. Phase 23:
                // HOME/XDG isolated to the tool-home.
                // Phase 32: HOME isolation is mandatory;
                // refuse rather than run aria2c with the
                // real HOME.
                guard let environment =
                    TorrentToolHomeEnvironment
                        .isolatedEnvironment()
                else {
                    box.fail(TorrentFileListError.aria2Failed(
                        message: "Could not prepare "
                            + "Fluxora's isolated tool "
                            + "folder, so aria2c was not "
                            + "started."))
                    return
                }
                let runner = ProcessGroupRunner(
                    executable: executable,
                    arguments: arguments,
                    environment: environment,
                    onStdout: { box.appendStdout($0) },
                    onStderr: { box.appendStderr($0) }
                )
                runner.setOnExit { status in
                    box.finish(status: status)
                }
                box.attach(runner)
                do {
                    try runner.launch()
                    if box.shouldTerminate {
                        runner.terminate()
                    }
                } catch {
                    box.fail(error)
                }
            }
        } onCancel: {
            box.requestCancel()
        }
    }
}

/// Mutable state for one `Aria2ProcessRunner` run.
/// `@unchecked Sendable` justification: every access is
/// under `lock`, and the continuation is resumed exactly
/// once (`finished` gate), from whichever of process
/// exit, launch failure, timeout, or cancellation wins.
private final class Aria2ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var runner: ProcessGroupRunner?
    private var continuation:
        CheckedContinuation<Aria2RunResult, Error>?
    private var stdoutData = Data()
    private var stderrData = Data()
    private var cancelRequested = false
    private var timeoutRequested = false
    private var finished = false

    func setContinuation(
        _ continuation: CheckedContinuation<
            Aria2RunResult, Error
        >
    ) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func attach(_ runner: ProcessGroupRunner) {
        lock.lock()
        self.runner = runner
        lock.unlock()
    }

    var shouldTerminate: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelRequested || timeoutRequested
    }

    func appendStdout(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        // A huge torrent's listing is still small; the cap
        // only guards against runaway output.
        if stdoutData.count < 16_000_000 {
            stdoutData.append(
                data.prefix(16_000_000 - stdoutData.count)
            )
        }
        lock.unlock()
    }

    func appendStderr(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        if stderrData.count < 1_000_000 {
            stderrData.append(
                data.prefix(1_000_000 - stderrData.count)
            )
        }
        lock.unlock()
    }

    func requestCancel() {
        lock.lock()
        cancelRequested = true
        let running = runner
        lock.unlock()
        terminate(running)
    }

    func requestTimeout() {
        lock.lock()
        timeoutRequested = true
        let running = runner
        lock.unlock()
        terminate(running)
    }

    private func terminate(_ runner: ProcessGroupRunner?) {
        // If not launched yet, the caller checks
        // `shouldTerminate` right after `launch()`; the
        // group runner also remembers a pre-launch
        // terminate. SIGTERM group, SIGKILL after grace.
        runner?.terminate()
    }

    func fail(_ error: Error) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(throwing: error)
    }

    func finish(status: Int32) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let pending = continuation
        continuation = nil
        let cancelled = cancelRequested
        let timedOut = timeoutRequested
        let stdout = String(
            data: stdoutData, encoding: .utf8
        ) ?? ""
        let stderr = String(
            data: stderrData, encoding: .utf8
        ) ?? ""
        lock.unlock()
        if cancelled {
            pending?.resume(throwing: CancellationError())
        } else {
            pending?.resume(returning: Aria2RunResult(
                status: status,
                stdout: stdout,
                stderr: stderr,
                timedOut: timedOut
            ))
        }
    }
}
