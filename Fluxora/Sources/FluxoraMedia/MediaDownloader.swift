import Foundation

/// Phase 34: what a media job actually did, folded
/// from its event stream. With `--no-overwrites`
/// (Phase 32) re-adding a title that is already on
/// disk completes successfully pointing at the OLD
/// file: yt-dlp emits `.alreadyDownloaded`, fetches
/// nothing, and exits 0. Treating that exactly like a
/// fresh download misleads the user ("Completed",
/// fresh quarantine mark, archive auto-extract of a
/// file that was already there). Callers fold every
/// event through this tracker and, when
/// `nothingFetched`, surface "already downloaded"
/// instead and skip quarantine/extract. A playlist
/// mixing existing and new items has both flags set:
/// quarantine/extract then apply to the fetched
/// items only (callers track fetched paths apart
/// from already-downloaded paths).
public struct MediaDownloadOutcome: Sendable,
    Equatable
{
    /// At least one item was already on disk.
    public private(set) var sawAlreadyDownloaded = false
    /// At least one stream/item was actually fetched
    /// or produced (destination, progress, merging,
    /// audio extraction).
    public private(set) var sawFetch = false
    /// Paths yt-dlp reported as already downloaded.
    public private(set) var alreadyDownloadedPaths:
        [String] = []

    public init() {}

    /// Completed without fetching anything: every
    /// item was already on disk.
    public var nothingFetched: Bool {
        sawAlreadyDownloaded && !sawFetch
    }

    public mutating func record(_ event: MediaEvent) {
        switch event {
        case .alreadyDownloaded(let path):
            sawAlreadyDownloaded = true
            if let path,
               !alreadyDownloadedPaths.contains(path) {
                alreadyDownloadedPaths.append(path)
            }
        case .destination, .merging, .extractingAudio,
             .progress:
            sawFetch = true
        case .error, .finished, .failed, .cancelled:
            break
        }
    }
}

/// Runs one yt-dlp process and streams parsed events
/// (Phase 9). One downloader = one job; create a new instance
/// per download. `cancel()` terminates the process (yt-dlp
/// keeps its `.part` file, and `--continue` resumes it if the
/// same URL/format is added again).
///
/// `@unchecked Sendable` justification: all mutable state is
/// guarded by `lock`; the `AsyncStream` continuation's `yield`
/// is thread-safe. Pipe readability handlers run on Foundation
/// queues — no GCD/cooperative thread is blocked on I/O.
public final class MediaDownloader: @unchecked Sendable {
    private let tools: MediaTools
    private let lock = NSLock()
    private var runner: ProcessGroupRunner?
    private var cancelled = false
    private var finished = false

    public init(tools: MediaTools) {
        self.tools = tools
    }

    /// Starts the download and returns its event stream. The
    /// stream ends after exactly one terminal event
    /// (`.finished` / `.failed` / `.cancelled`). Abandoning
    /// the stream terminates the process.
    public func events(
        for request: MediaRequest
    ) -> AsyncStream<MediaEvent> {
        AsyncStream { continuation in
            // Phase 23: request-layer URL validation —
            // http(s) only, host present, no embedded
            // credentials — before yt-dlp is launched.
            do {
                try request.validate()
            } catch {
                continuation.yield(.failed(message:
                    String(describing: error)))
                continuation.finish()
                return
            }
            guard let ytDlp = tools.ytDlp else {
                continuation.yield(.failed(message:
                    "yt-dlp is not installed. Install it with: "
                        + MediaTool.ytDlp.installCommand))
                continuation.finish()
                return
            }
            do {
                try FileManager.default.createDirectory(
                    at: request.destinationDirectory,
                    withIntermediateDirectories: true
                )
            } catch {
                continuation.yield(.failed(message:
                    "Could not create destination folder: "
                        + error.localizedDescription))
                continuation.finish()
                return
            }

            // Phase 32: HOME isolation is mandatory.
            guard let environment = ToolHomeEnvironment
                .isolatedEnvironment()
            else {
                continuation.yield(.failed(message:
                    "Could not prepare Fluxora's isolated "
                        + "tool folder, so yt-dlp was not "
                        + "started."))
                continuation.finish()
                return
            }
            let state = StreamState(continuation: continuation)
            // Phase 22 (M9/M11): own process group (cancel
            // reaches aria2c/ffmpeg grandchildren) and an
            // allowlisted environment with a fixed trusted
            // PATH. aria2c/ffmpeg are passed by absolute
            // path in the arguments, so PATH is only for
            // script interpreters (e.g. /usr/bin/env python3).
            // Phase 23: HOME/XDG are isolated to Fluxora's
            // empty tool-home (no user yt-dlp plugins,
            // config, or .netrc); TMPDIR is preserved.
            let runner = ProcessGroupRunner(
                executable: ytDlp,
                arguments: MediaArguments.build(
                    request: request,
                    ffmpeg: tools.ffmpeg,
                    aria2: tools.aria2c,
                    ytDlpVersion: tools.ytDlpVersion
                ),
                environment: environment,
                currentDirectory: request.destinationDirectory,
                onStdout: { state.consumeStdout($0) },
                onStderr: { state.consumeStderr($0) }
            )
            runner.setOnExit { [weak self] status in
                // The runner already drained the pipes with
                // a bounded wait; flush any final line.
                state.flushStdout()
                state.flushStderr()
                let wasCancelled = self?.markFinished() ?? false
                state.markTerminated()
                if wasCancelled {
                    state.yield(.cancelled)
                } else if status == 0 {
                    state.yield(
                        .finished(filePath: state.currentFilePath)
                    )
                } else {
                    state.yield(.failed(
                        message: state.failureMessage(
                            exitCode: status
                        )
                    ))
                }
                state.finish()
            }

            lock.lock()
            self.runner = runner
            let alreadyCancelled = cancelled
            lock.unlock()
            if alreadyCancelled {
                state.markTerminated()
                state.yield(.cancelled)
                state.finish()
                return
            }
            continuation.onTermination = { [weak self] _ in
                self?.cancel()
            }
            do {
                try runner.launch()
                // Cancel may have landed before launch; the
                // runner also applies a pre-launch terminate
                // itself, this is belt and braces.
                lock.lock()
                let cancelAfterLaunch = cancelled
                lock.unlock()
                if cancelAfterLaunch {
                    runner.terminate()
                }
            } catch {
                state.markTerminated()
                state.yield(.failed(message:
                    "Could not launch yt-dlp: "
                        + error.localizedDescription))
                state.finish()
            }
        }
    }

    /// Terminates the running process group, if any
    /// (SIGTERM, then SIGKILL after a grace period). The
    /// event stream then ends with `.cancelled`.
    public func cancel() {
        lock.lock()
        cancelled = true
        let running = runner
        let alreadyFinished = finished
        lock.unlock()
        if !alreadyFinished, let running {
            running.terminate()
        }
    }

    /// Marks the job finished; returns whether the user had
    /// cancelled it.
    private func markFinished() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        finished = true
        return cancelled
    }
}

/// Mutable per-stream parsing state, fed from pipe handlers.
/// `@unchecked Sendable` justification: every access is under
/// `lock`.
private final class StreamState: @unchecked Sendable {
    private let continuation: AsyncStream<MediaEvent>.Continuation
    private let lock = NSLock()
    private var stdoutBuffer = CappedLineBuffer()
    /// RISK-03: stderr is line-buffered like stdout;
    /// per-chunk decoding dropped split UTF-8 and
    /// fragmented ERROR lines.
    private var stderrBuffer = CappedLineBuffer()
    private var terminated = false
    private var stderrTail = ""
    private var lastError: String?
    private var lastFilePath: String?

    var currentFilePath: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastFilePath
    }

    init(continuation: AsyncStream<MediaEvent>.Continuation) {
        self.continuation = continuation
    }

    func yield(_ event: MediaEvent) {
        continuation.yield(event)
    }

    func finish() {
        continuation.finish()
    }

    /// After the terminal event, late pipe data (a
    /// grandchild still holding stdout) is ignored.
    func markTerminated() {
        lock.lock()
        terminated = true
        lock.unlock()
    }

    func consumeStdout(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        if terminated {
            lock.unlock()
            return
        }
        // 64 KiB partial-line cap (Phase 22).
        let lines = stdoutBuffer.append(data)
        lock.unlock()
        for line in lines { handle(line: line) }
    }

    /// Parses a final unterminated line at process exit.
    func flushStdout() {
        lock.lock()
        let line = terminated ? nil : stdoutBuffer.flush()
        lock.unlock()
        guard let line else { return }
        handle(line: line)
    }

    func consumeStderr(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        if terminated {
            lock.unlock()
            return
        }
        // RISK-03: parse only complete lines; chunk
        // boundaries respect neither lines nor UTF-8.
        let lines = stderrBuffer.append(data)
        appendToStderrTail(lines)
        lock.unlock()
        for line in lines
        where MediaStderrLineFilter.isInteresting(line) {
            handle(line: line)
        }
    }

    /// Parses a final unterminated stderr line at exit,
    /// before `failureMessage` reads the tail.
    func flushStderr() {
        lock.lock()
        let line = terminated ? nil : stderrBuffer.flush()
        if let line { appendToStderrTail([line]) }
        lock.unlock()
        guard let line,
              MediaStderrLineFilter.isInteresting(line)
        else { return }
        handle(line: line)
    }

    /// Caller must hold `lock`.
    private func appendToStderrTail(_ lines: [String]) {
        for line in lines {
            stderrTail += line + "\n"
        }
        if stderrTail.count > 4_000 {
            stderrTail = String(stderrTail.suffix(4_000))
        }
    }

    private func handle(line: String) {
        guard let event = MediaProgressParser.parse(line: line)
        else { return }
        lock.lock()
        if terminated {
            lock.unlock()
            return
        }
        switch event {
        case .destination(let path),
             .merging(let path),
             .extractingAudio(let path):
            lastFilePath = path
        case .alreadyDownloaded(let path):
            if let path { lastFilePath = path }
        case .error(let message):
            lastError = message
        default:
            break
        }
        lock.unlock()
        continuation.yield(event)
    }

    func failureMessage(exitCode: Int32) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let lastError { return lastError }
        let tail = stderrTail
            .split(whereSeparator: { $0.isNewline })
            .map(String.init)
            .filter { !$0.isEmpty }
            .suffix(3)
            .joined(separator: "\n")
        if !tail.isEmpty { return tail }
        return "yt-dlp exited with code \(exitCode)."
    }
}

/// RISK-03: which completed stderr lines are worth
/// structured parsing. yt-dlp writes ERROR lines to
/// stderr; aria2 summary/FILE lines are also accepted
/// here in case an aria2/yt-dlp version routes the
/// external downloader's output to stderr. Phase 34:
/// an already-downloaded notice routed to stderr must
/// still surface, or the job looks like a fresh fetch
/// that produced the old file.
enum MediaStderrLineFilter {
    static func isInteresting(_ line: String) -> Bool {
        line.hasPrefix("ERROR:")
            || line.hasPrefix("[#")
            || line.hasPrefix("FILE:")
            || line.hasSuffix("has already been downloaded")
    }
}
