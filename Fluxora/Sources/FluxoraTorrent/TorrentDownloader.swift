import Foundation

/// Phase 23: local `.torrent` size cap. A real .torrent
/// is kilobytes to a few MB even for huge torrents; a
/// bigger file is not torrent metadata and must not be
/// handed to aria2 (parser memory/CPU). Enforced in
/// `TorrentDownloader` launch and `TorrentFileLister`
/// before aria2 runs; the app's file picker should use
/// the same validator for early feedback. The remote
/// fetch path already caps the streamed body at the
/// same limit (Phase 22, M8).
public enum TorrentFileSizeValidator {
    /// 10 MiB, matching the remote-fetch cap.
    public static let maxBytes = 10 * 1024 * 1024

    /// Pure size policy (unit-tested): a known size in
    /// `0...maxBytes` is acceptable; unknown/negative is
    /// not (fail closed — the caller then reports the
    /// file as unreadable rather than guessing).
    public static func isAcceptable(
        byteCount: Int64?
    ) -> Bool {
        guard let byteCount else { return false }
        return byteCount >= 0
            && byteCount <= Int64(maxBytes)
    }

    /// Throws `TorrentFileSizeError` when `url` is not a
    /// readable regular file within the cap. Size is
    /// read via resource values (follows symlinks, so a
    /// link to a huge file is measured by its target).
    public static func validate(fileAt url: URL) throws {
        let values = try? url.resourceValues(
            forKeys: [.fileSizeKey, .isDirectoryKey]
        )
        if values?.isDirectory == true {
            throw TorrentFileSizeError.unreadable(url.path)
        }
        let byteCount = values?.fileSize.map(Int64.init)
        guard let byteCount else {
            throw TorrentFileSizeError.unreadable(url.path)
        }
        guard isAcceptable(byteCount: byteCount) else {
            throw TorrentFileSizeError.tooLarge(
                bytes: byteCount, limit: maxBytes
            )
        }
    }
}

public enum TorrentFileSizeError: Error, Equatable,
    CustomStringConvertible
{
    case tooLarge(bytes: Int64, limit: Int)
    case unreadable(String)

    public var description: String {
        switch self {
        case .tooLarge(let bytes, let limit):
            return "That .torrent file is "
                + "\(bytes / 1_048_576) MB; Fluxora accepts "
                + "at most \(limit / 1_048_576) MB. It is "
                + "probably not a real .torrent file."
        case .unreadable(let path):
            return "Could not read the .torrent file at "
                + "\(path)."
        }
    }
}

/// Runs one aria2c process and streams parsed events
/// (Phase 11). One downloader = one job; create a new
/// instance per download. `cancel()` terminates the process;
/// aria2 keeps the partial data plus its `.aria2` control
/// file, so adding the same magnet/.torrent again resumes
/// exactly where it stopped.
///
/// `@unchecked Sendable` justification: all mutable state is
/// guarded by `lock`; the `AsyncStream` continuation's
/// `yield` is thread-safe. Pipe readability handlers run on
/// Foundation queues — no GCD/cooperative thread is blocked
/// on I/O. (Mirrors FluxoraMedia's MediaDownloader.)
public final class TorrentDownloader: @unchecked Sendable {
    private let tools: TorrentTools
    private let lock = NSLock()
    private var runner: ProcessGroupRunner?
    private var fetchTask: Task<Void, Never>?
    private var cancelled = false
    private var finished = false

    public init(tools: TorrentTools) {
        self.tools = tools
    }

    /// Starts the download and returns its event stream. The
    /// stream ends after exactly one terminal event
    /// (`.finished` / `.failed` / `.cancelled`). Abandoning
    /// the stream terminates the process.
    public func events(
        for request: TorrentRequest
    ) -> AsyncStream<TorrentEvent> {
        AsyncStream { continuation in
            // Remote .torrent link (torrent.php?h=...):
            // aria2 will NOT follow it (filename is not
            // .torrent), so Fluxora fetches and validates
            // the .torrent file itself first, then hands
            // aria2 a real local .torrent file.
            if case .remoteTorrentFile(let remoteURL)
                = request.source {
                continuation.onTermination = { [weak self] _ in
                    self?.cancel()
                }
                let task = Task { [weak self] in
                    guard let self else { return }
                    do {
                        let localFile = try await Self
                            .fetchTorrentFile(from: remoteURL)
                        if self.isCancelled {
                            continuation.yield(.cancelled)
                            continuation.finish()
                            return
                        }
                        var localRequest = request
                        localRequest.source =
                            .torrentFile(localFile)
                        self.launch(
                            request: localRequest,
                            continuation: continuation
                        )
                    } catch {
                        if self.isCancelled {
                            continuation.yield(.cancelled)
                        } else {
                            continuation.yield(.failed(
                                message: "Could not fetch "
                                    + ".torrent file: "
                                    + error.localizedDescription
                            ))
                        }
                        continuation.finish()
                    }
                }
                lock.lock()
                fetchTask = task
                lock.unlock()
                return
            }
            launch(request: request, continuation: continuation)
        }
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Hard cap for a fetched .torrent file (Phase 22, M8;
    /// same limit as the local-file cap, Phase 23).
    static let maxTorrentFileBytes =
        TorrentFileSizeValidator.maxBytes

    /// Downloads a .torrent file over http(s), verifies it
    /// really is bencoded torrent metadata, and stores it
    /// under a deterministic temp name (re-adding the same
    /// link reuses/refreshes the same file).
    ///
    /// Phase 22 (M3/M8): dedicated session with a resource
    /// timeout, redirect hops revalidated, and the body
    /// streamed under a 10 MB cap that aborts the transfer
    /// instead of buffering first and checking after.
    /// Over-cap keeps the historical `notTorrentData`
    /// error/message.
    static func fetchTorrentFile(
        from url: URL
    ) async throws -> URL {
        guard TorrentRedirectPolicy.isAcceptableInitial(url)
        else { throw TorrentFetchError.invalidURL }
        // Phase 23: resolved-host check — a public name
        // resolving to a private/loopback address is
        // blocked before connecting (redirect hops get
        // the same check in the delegate). Phase 32:
        // fails closed on resolver failure/timeout.
        guard await TorrentHostResolver
            .allowsInitialResolvedHost(url)
        else { throw TorrentFetchError.redirectBlocked }
        var urlRequest = URLRequest(url: url)
        urlRequest.timeoutInterval = 30
        urlRequest.setValue(
            "Fluxora", forHTTPHeaderField: "User-Agent"
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let delegate = TorrentCappedFetchDelegate(
            initialURL: url,
            maxBytes: maxTorrentFileBytes,
            capError: { TorrentFetchError.notTorrentData },
            redirectError: { TorrentFetchError.redirectBlocked }
        )
        let result = try await delegate.run(
            request: urlRequest, configuration: configuration
        )
        if let status = result.statusCode,
           !(200...299).contains(status) {
            throw TorrentFetchError.httpStatus(status)
        }
        let data = result.data
        guard data.count <= maxTorrentFileBytes,
              isValidTorrentData(data) else {
            throw TorrentFetchError.notTorrentData
        }
        let name = TorrentFileLinkDetector.infoHash(in: url)
            ?? UUID().uuidString
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("fluxora-\(name).torrent")
        try data.write(to: file, options: .atomic)
        return file
    }

    /// Bencode sanity (Phase 32): a well-formed
    /// dictionary with an `info` dictionary and no
    /// non-public embedded tracker/web-seed endpoints
    /// (`TorrentMetadataInspector`). Previously this
    /// only searched for the bytes `4:info` anywhere.
    public static func isValidTorrentData(_ data: Data) -> Bool {
        guard let metadata = TorrentMetadataInspector
            .inspect(data)
        else { return false }
        return metadata.endpointWarning == nil
    }

    private func launch(
        request: TorrentRequest,
        continuation: AsyncStream<TorrentEvent>.Continuation
    ) {
            guard let aria2c = tools.aria2c else {
                continuation.yield(.failed(message:
                    "aria2c is not installed. Install it with: "
                        + TorrentTool.aria2c.installCommand))
                continuation.finish()
                return
            }
            // Phase 23: local .torrent size cap before
            // aria2 sees the file (also re-checks the
            // fetched remote copy, which was already
            // capped while streaming).
            if case .torrentFile(let torrentFile)
                = request.source {
                do {
                    try TorrentFileSizeValidator.validate(
                        fileAt: torrentFile
                    )
                } catch {
                    continuation.yield(.failed(message:
                        String(describing: error)))
                    continuation.finish()
                    return
                }
                // Phase 32: embedded trackers/web seeds
                // get the same public-host policy as
                // magnet tr=/ws=. A .torrent announcing
                // to the LAN/loopback is refused, not
                // silently handed to aria2.
                guard let metadata =
                    TorrentMetadataInspector.inspect(
                        fileAt: torrentFile
                    )
                else {
                    continuation.yield(.failed(message:
                        "That file is not valid .torrent "
                            + "metadata."))
                    continuation.finish()
                    return
                }
                if let warning = metadata.endpointWarning {
                    continuation.yield(.failed(
                        message: warning))
                    continuation.finish()
                    return
                }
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
            guard let environment =
                TorrentToolHomeEnvironment
                    .isolatedEnvironment()
            else {
                continuation.yield(.failed(message:
                    "Could not prepare Fluxora's isolated "
                        + "tool folder, so aria2c was not "
                        + "started."))
                continuation.finish()
                return
            }
            let state = TorrentStreamState(
                continuation: continuation
            )
            // Phase 22 (M9/M11): own process group and an
            // allowlisted environment (fixed trusted PATH).
            // Phase 23: HOME/XDG isolated to Fluxora's
            // tool-home (no ~/.aria2 residue); TMPDIR kept.
            let runner = ProcessGroupRunner(
                executable: aria2c,
                arguments: TorrentArguments.build(
                    request: request
                ),
                environment: environment,
                currentDirectory: request.destinationDirectory,
                onStdout: { state.consumeStdout($0) },
                onStderr: { state.consumeStderr($0) }
            )
            runner.setOnExit { [weak self] status in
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
                lock.lock()
                let cancelAfterLaunch = cancelled
                lock.unlock()
                if cancelAfterLaunch {
                    runner.terminate()
                }
            } catch {
                state.markTerminated()
                state.yield(.failed(message:
                    "Could not launch aria2c: "
                        + error.localizedDescription))
                state.finish()
            }
    }

    /// Terminates the running process group, if any
    /// (SIGTERM, then SIGKILL after a grace period). The
    /// event stream then ends with `.cancelled`. aria2
    /// handles SIGTERM by saving its control file, so
    /// resume works.
    public func cancel() {
        lock.lock()
        cancelled = true
        let running = runner
        let fetching = fetchTask
        let alreadyFinished = finished
        lock.unlock()
        fetching?.cancel()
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
/// `@unchecked Sendable` justification: every access is
/// under `lock`.
private final class TorrentStreamState: @unchecked Sendable {
    private let continuation:
        AsyncStream<TorrentEvent>.Continuation
    private let lock = NSLock()
    private var stdoutBuffer = CappedLineBuffer(
        separators: [0x0A, 0x0D]
    )
    /// RISK-03: stderr is line-buffered like stdout;
    /// per-chunk decoding dropped split UTF-8 and
    /// fragmented error lines.
    private var stderrBuffer = CappedLineBuffer(
        separators: [0x0A, 0x0D]
    )
    private var terminated = false
    private var stderrTail = ""
    private var lastError: String?
    private var lastFilePath: String?

    var currentFilePath: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastFilePath
    }

    init(continuation: AsyncStream<TorrentEvent>.Continuation) {
        self.continuation = continuation
    }

    func yield(_ event: TorrentEvent) {
        continuation.yield(event)
    }

    func finish() {
        continuation.finish()
    }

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
        // Split on \n and \r (aria2 summaries end with
        // \n; be tolerant of carriage-return updates),
        // with a 64 KiB partial-line cap (Phase 22).
        let lines = stdoutBuffer.append(data)
            .filter { !$0.isEmpty }
        lock.unlock()
        for line in lines { handle(line: line) }
    }

    /// Parses a final unterminated line at process exit.
    func flushStdout() {
        lock.lock()
        let line = terminated ? nil : stdoutBuffer.flush()
        lock.unlock()
        guard let line, !line.isEmpty else { return }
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
        // aria2 errors normally go to stdout, but parse
        // stderr lines too so nothing is missed.
        let lines = stderrBuffer.append(data)
            .filter { !$0.isEmpty }
        appendToStderrTail(lines)
        lock.unlock()
        for line in lines { handle(line: line) }
    }

    /// Parses a final unterminated stderr line at exit,
    /// before `failureMessage` reads the tail.
    func flushStderr() {
        lock.lock()
        let line = terminated ? nil : stderrBuffer.flush()
        if let line, !line.isEmpty {
            appendToStderrTail([line])
        }
        lock.unlock()
        guard let line, !line.isEmpty else { return }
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
        guard let event = TorrentProgressParser.parse(line: line)
        else { return }
        lock.lock()
        if terminated {
            lock.unlock()
            return
        }
        switch event {
        case .file(let path), .downloadComplete(let path):
            lastFilePath = path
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
        // Phase 34 (E3): TorrentFailureMessage checks
        // exit 13 (file already exists, the designed
        // never-overwrite refusal) before the raw
        // aria2 error line; other exits are identical
        // to the previous inline logic.
        return TorrentFailureMessage.message(
            exitCode: exitCode,
            lastError: lastError,
            stderrTail: stderrTail
        )
    }
}


enum TorrentFetchError: Error, LocalizedError {
    var errorDescription: String? { description }
    case httpStatus(Int)
    case notTorrentData
    case invalidURL
    case redirectBlocked

    var description: String {
        switch self {
        case .httpStatus(let code):
            return "server returned HTTP \(code)"
        case .notTorrentData:
            return "the link did not return a valid "
                + ".torrent file"
        case .invalidURL:
            return "the link is not a valid http(s) URL"
        case .redirectBlocked:
            return "the link redirected to a blocked "
                + "address"
        }
    }
}
