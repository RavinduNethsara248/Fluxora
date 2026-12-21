import CryptoKit
import FluxoraCore
import Foundation

/// Phase 3 sequential download engine.
///
/// One download at a time per call: validate the URL, probe metadata
/// with HEAD (best-effort, never authoritative; short timeout so a
/// slow HEAD cannot stall the start), stream the GET body
/// into a hidden partial file in the destination directory, verify
/// byte count and SHA-256, then atomically move the partial to its
/// final collision-safe name. Incorrect responses never produce a
/// final file; partial files are deleted on cancellation and on
/// every failure (pause/resume persistence is Phase 5).
///
/// The engine is stateless and `Sendable`; concurrent calls are
/// independent. Blocking file I/O happens on the URLSession delegate
/// queue and in bounded synchronous chunks during verification —
/// never on GCD or cooperative-pool threads for socket work.
public struct SequentialDownloadEngine: Sendable {
    /// Timeout for probing (HEAD, and the ranged GET probe that
    /// backs it up). A slow or broken probe must not stall the
    /// download; the GET is authoritative. Default 3 seconds
    /// (Phase 14; was 15 — a probe that has not answered in 3s is
    /// treated as failed and the download proceeds without it).
    public var headTimeoutSeconds: TimeInterval
    /// Per-request inactivity timeout for the GET transfer.
    public var requestTimeoutSeconds: TimeInterval
    /// Shared global speed limiter (Phase 15). The same instance
    /// should be injected into every engine whose downloads must
    /// share one aggregate cap. Nil = unthrottled (default;
    /// zero behavior change). The limiter's own limit can be
    /// changed live via `RateLimiter.setLimit`.
    public var rateLimiter: RateLimiter?
    /// Shared per-host probe hint cache (Phase 20). The same
    /// instance should be injected into every engine whose
    /// downloads should learn probe strategy from each other
    /// (skip a HEAD known to fail, skip segmentation on a host
    /// proven to ignore ranges). Hints only choose strategy;
    /// they never supply metadata or bypass validation (see
    /// ProbeCache.swift). Nil = no caching (default; zero
    /// behavior change).
    public var probeCache: ProbeCache?

    public init(
        headTimeoutSeconds: TimeInterval = 3,
        requestTimeoutSeconds: TimeInterval = 60,
        rateLimiter: RateLimiter? = nil,
        probeCache: ProbeCache? = nil
    ) {
        self.headTimeoutSeconds = headTimeoutSeconds
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.rateLimiter = rateLimiter
        self.probeCache = probeCache
    }

    // MARK: URL validation

    /// Validates a download URL.
    ///
    /// Only http/https with a host are accepted. URLs containing
    /// embedded credentials (`user:pass@host`) are rejected: they
    /// leak into logs/history and Fluxora has no credential store
    /// yet; authenticated downloads will use an explicit mechanism
    /// in a later phase.
    public static func validate(url: URL) throws {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            throw DownloadError.invalidURL(
                "only http and https URLs can be downloaded: \(url.absoluteString)"
            )
        }
        guard let host = url.host, !host.isEmpty else {
            throw DownloadError.invalidURL("URL has no host: \(url.absoluteString)")
        }
        if url.user != nil || url.password != nil {
            throw DownloadError.invalidURL(
                "URLs with embedded credentials are not accepted"
            )
        }
    }

    /// Parses and validates a URL string.
    public static func validate(urlString: String) throws -> URL {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else {
            throw DownloadError.invalidURL("malformed URL: \(urlString)")
        }
        try validate(url: url)
        return url
    }

    /// Validates an optional expected SHA-256, returning it
    /// normalized to lowercase hex.
    static func validateExpectedSHA256(_ value: String?) throws -> String? {
        guard let value else { return nil }
        let normalized = value.trimmingCharacters(in: .whitespaces).lowercased()
        let isHex = normalized.count == 64
            && normalized.allSatisfy { $0.isHexDigit }
        guard isHex else {
            throw DownloadError.invalidExpectedChecksum(value)
        }
        return normalized
    }

    // MARK: Metadata inspection

    /// Phase 23 DNS-rebinding gate, run before any socket
    /// work on a user-supplied URL: a named host resolving
    /// to a non-public address is a hard policy rejection
    /// (`.invalidURL`); a resolution failure is a transient
    /// `.network` error so resumable records stay
    /// resumable. Enqueueing never calls this — only
    /// transfer start does, so offline queue-add is
    /// unaffected.
    static func validateResolvedHost(url: URL) async throws {
        // Phase 34 (H2): shared throwing gate; every
        // Sequential entry point already called this
        // before connecting (inspect, probeForSegmentation
        // incl. the ranged probe, performDownload incl.
        // the prefetched-metadata path), so behavior is
        // unchanged — the helper exists so the A-owned
        // per-part attempts can add the same one-liner.
        try await RedirectValidator.requireResolvedHost(
            url: url, initialURL: url
        )
    }

    /// Best-effort HEAD probe. Throws for an invalid URL
    /// and for a host blocked by the Phase 23 rebinding
    /// gate; HEAD failures (unsupported, error status,
    /// transport) return metadata with
    /// `headSucceeded == false` so the caller can proceed
    /// to the authoritative GET.
    public func inspect(url: URL) async throws -> DownloadMetadata {
        try Self.validate(url: url)
        try await Self.validateResolvedHost(url: url)

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = headTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = headTimeoutSeconds
        configuration.waitsForConnectivity = false
        // Phase 22 (M3): every redirect hop is revalidated.
        let session = URLSession(
            configuration: configuration,
            delegate: RedirectValidatingDelegate(initialURL: url),
            delegateQueue: nil
        )
        defer { session.finishTasksAndInvalidate() }

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return DownloadMetadata(
                    finalURL: url, headStatus: nil, headSucceeded: false,
                    contentLength: nil, etag: nil, acceptsRanges: false,
                    contentDisposition: nil, contentType: nil
                )
            }
            let length: Int64?
            if let header = http.value(forHTTPHeaderField: "Content-Length"),
               let value = Int64(header.trimmingCharacters(in: .whitespaces)),
               value >= 0 {
                length = value
            } else if http.expectedContentLength >= 0 {
                length = http.expectedContentLength
            } else {
                length = nil
            }
            // Phase 32: a HEAD answer carrying a content
            // coding describes the encoded variant; its
            // length/ETag must not gate segmentation.
            // Report a failed probe (GET stays
            // authoritative and will hard-fail there if
            // the coding persists).
            guard ContentEncodingValidator.isIdentity(
                http.value(forHTTPHeaderField: "Content-Encoding")
            ) else {
                return DownloadMetadata(
                    finalURL: RedirectValidator
                        .strippingUserinfo(http.url ?? url),
                    headStatus: http.statusCode,
                    headSucceeded: false,
                    contentLength: nil, etag: nil,
                    acceptsRanges: false,
                    contentDisposition: nil, contentType: nil
                )
            }
            let acceptRanges = http.value(forHTTPHeaderField: "Accept-Ranges")?
                .lowercased().contains("bytes") ?? false
            return DownloadMetadata(
                finalURL: RedirectValidator.strippingUserinfo(
                    http.url ?? url
                ),
                headStatus: http.statusCode,
                headSucceeded: (200...299).contains(http.statusCode),
                contentLength: length,
                etag: http.value(forHTTPHeaderField: "ETag"),
                acceptsRanges: acceptRanges,
                contentDisposition: http.value(forHTTPHeaderField: "Content-Disposition"),
                contentType: http.value(forHTTPHeaderField: "Content-Type")
            )
        } catch {
            // HEAD unsupported / transport failure: not fatal.
            return DownloadMetadata(
                finalURL: url, headStatus: nil, headSucceeded: false,
                contentLength: nil, etag: nil, acceptsRanges: false,
                contentDisposition: nil, contentType: nil
            )
        }
    }

    /// Probe for the segmented/resumable engines: HEAD first, and
    /// when HEAD fails (unsupported, error status, transport, or
    /// the short probe timeout), one ranged GET probe
    /// (`Range: bytes=0-0`) whose body is cancelled the moment the
    /// response headers arrive. This supersedes the Phase 4/5
    /// "retry HEAD once" behavior: a transient HEAD failure and a
    /// server without HEAD both recover through the GET probe,
    /// which additionally proves range support instead of trusting
    /// an `Accept-Ranges` advertisement. Worst case probing costs
    /// two probe timeouts (6s at the default) instead of two 15s
    /// HEAD attempts; the common case is still a single HEAD.
    ///
    /// A 206 answer yields size (Content-Range total), ETag,
    /// filename headers, and `acceptsRanges == true`. A 200 answer
    /// means ranges are ignored: metadata is captured with
    /// `acceptsRanges == false` so callers fall back to sequential
    /// exactly as before. A 416 with `Content-Range: bytes */0`
    /// is a zero-byte representation. Any probe failure returns
    /// the original HEAD metadata (`probeSucceeded == false`), and
    /// callers proceed to the authoritative GET as before. Probe
    /// bytes are never written anywhere.
    ///
    /// Phase 20: with a `probeCache` injected, a host known to
    /// fail HEAD is probed with the ranged GET first (HEAD only
    /// if that is inconclusive, in case HEAD has been fixed),
    /// skipping a doomed HEAD and its possible full timeout; and
    /// a host proven to ignore ranges reports
    /// `acceptsRanges == false` even when HEAD advertises ranges,
    /// so no segment attempt is wasted re-proving it. Every
    /// outcome is recorded back into the cache. Hints choose
    /// strategy only — size/ETag/filename always come from this
    /// probe's own response, and segment validation is unchanged.
    /// Without a cache the flow is exactly the Phase 14 one.
    ///
    /// `applyRangesIgnoredHint: false` (resume revalidation)
    /// suppresses only the `acceptsRanges` downgrade: a caller
    /// with recorded bytes at stake must learn whether ranges
    /// work *now*, not whether another download once proved
    /// they did not, or a stale hint would discard a valid
    /// partial. Probe ordering and outcome recording still apply.
    func probeForSegmentation(
        url: URL,
        applyRangesIgnoredHint: Bool = true
    ) async throws -> DownloadMetadata {
        // Phase 23: gate before either probe flavor; the
        // ranged GET probe is a real connection too.
        try Self.validate(url: url)
        try await Self.validateResolvedHost(url: url)
        let hint = probeCache?.hint(for: url)
        var rangedProbeTried = false

        if hint?.headBroken == true {
            // Known HEAD-less host: ranged GET probe first.
            rangedProbeTried = true
            if let probed = await rangeProbe(url: url) {
                recordProbeOutcome(url: url, metadata: probed)
                return probed
            }
            // Inconclusive: HEAD may have been fixed since the
            // hint was recorded; fall through to HEAD below,
            // which re-records whatever it learns. The ranged
            // probe is not retried a second time in this call.
        }

        let head = try await inspect(url: url)
        probeCache?.recordHead(url: url, succeeded: head.headSucceeded)
        if head.headSucceeded {
            if applyRangesIgnoredHint,
               hint?.rangesProvenIgnored == true, head.acceptsRanges {
                // The advertisement has been proven false on this
                // host before; do not waste a segment attempt
                // re-proving it. Metadata is otherwise this
                // probe's own. (A 206 ranged probe would clear
                // the mark, but running one here would spend the
                // round trip the hint exists to save; the entry
                // expires on its own.)
                return DownloadMetadata(
                    finalURL: head.finalURL,
                    headStatus: head.headStatus,
                    headSucceeded: true,
                    contentLength: head.contentLength,
                    etag: head.etag,
                    acceptsRanges: false,
                    contentDisposition: head.contentDisposition,
                    contentType: head.contentType,
                    probeSucceeded: true
                )
            }
            return head
        }
        guard !rangedProbeTried,
              let probed = await rangeProbe(url: url)
        else {
            return head
        }
        recordProbeOutcome(url: url, metadata: probed)
        return probed
    }

    /// Feeds a ranged-probe outcome back into the cache: a 206
    /// (or 416) proves ranges work; a 200 proves they are
    /// ignored — this probe carries no If-Range validator, so
    /// the 200 cannot be a representation-change answer.
    private func recordProbeOutcome(url: URL, metadata: DownloadMetadata) {
        guard metadata.probeSucceeded else { return }
        if metadata.acceptsRanges {
            probeCache?.recordRangesProven(url: url)
        } else {
            probeCache?.recordRangesProvenIgnored(url: url)
        }
    }

    /// One ranged GET probe. Returns nil on transport failure or
    /// an unusable response; never downloads a body.
    private func rangeProbe(url: URL) async -> DownloadMetadata? {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = headTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")

        let delegate = RangeProbeDelegate(requestURL: url)
        let delegateQueue = OperationQueue()
        delegateQueue.name = "FluxoraEngine.range-probe"
        delegateQueue.maxConcurrentOperationCount = 1
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = headTimeoutSeconds
        configuration.waitsForConnectivity = false
        let session = URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: delegateQueue
        )
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: request)
        return await withCheckedContinuation { continuation in
            delegate.setContinuation(continuation)
            task.resume()
        }
    }

    // MARK: Download

    /// Downloads `url` sequentially into `directory`.
    ///
    /// - Parameters:
    ///   - url: http/https URL (validated; credentials rejected).
    ///   - directory: destination directory, created if missing.
    ///     An existing file is never overwritten; collisions get a
    ///     "name (1).ext" style suffix.
    ///   - expectedSHA256: optional 64-hex digest the completed
    ///     file must match.
    ///   - handle: cancellation handle; cancelling deletes the
    ///     partial file, leaves no final file, and throws
    ///     `DownloadError.cancelled`. Swift task cancellation is
    ///     also honored.
    ///   - progress: throttled live progress callbacks.
    /// - Returns: the verified result, including the SHA-256 of the
    ///   completed file.
    public func download(
        url: URL,
        toDirectory directory: URL,
        expectedSHA256: String? = nil,
        handle: DownloadHandle = DownloadHandle(),
        progress: (@Sendable (DownloadProgressUpdate) -> Void)? = nil
    ) async throws -> DownloadResult {
        try await download(
            url: url,
            toDirectory: directory,
            expectedSHA256: expectedSHA256,
            handle: handle,
            progress: progress,
            prefetchedMetadata: nil
        )
    }

    /// Engine-internal variant taking metadata a probe in the
    /// same call already gathered (Phase 20): the segmented and
    /// resumable engines probe, decide against segmentation, and
    /// hand the result here instead of paying a second HEAD for
    /// the sequential fallback. Metadata is best-effort either
    /// way — the GET response stays authoritative for filename,
    /// length validation, and checksum — so reusing a just-probed
    /// value changes no invariant. Callers must NOT pass metadata
    /// they know is stale (e.g. after a representation change was
    /// detected mid-segmentation); those paths pass nil and get a
    /// fresh HEAD, exactly as before.
    func download(
        url: URL,
        toDirectory directory: URL,
        expectedSHA256: String? = nil,
        handle: DownloadHandle = DownloadHandle(),
        progress: (@Sendable (DownloadProgressUpdate) -> Void)? = nil,
        prefetchedMetadata: DownloadMetadata?
    ) async throws -> DownloadResult {
        try await withTaskCancellationHandler {
            try await performDownload(
                url: url,
                toDirectory: directory,
                expectedSHA256: expectedSHA256,
                handle: handle,
                progress: progress,
                prefetchedMetadata: prefetchedMetadata
            )
        } onCancel: {
            handle.cancel()
        }
    }

    private func performDownload(
        url: URL,
        toDirectory directory: URL,
        expectedSHA256: String?,
        handle: DownloadHandle,
        progress: (@Sendable (DownloadProgressUpdate) -> Void)?,
        prefetchedMetadata: DownloadMetadata?
    ) async throws -> DownloadResult {
        try Self.validate(url: url)
        let expected = try Self.validateExpectedSHA256(expectedSHA256)
        if handle.isCancelled {
            throw DownloadError.cancelled
        }
        // Phase 23: rebinding gate even when metadata was
        // prefetched by a calling engine.
        try await Self.validateResolvedHost(url: url)

        // State machine is driven best-effort: every transition is
        // attempted through the core machine and illegal ones are
        // ignored rather than forced (see NOTES.md). The happy path
        // inspecting -> queued -> preparing -> downloading ->
        // verifying -> finalizing -> completed is the documented
        // core sequence.
        var machine = DownloadStateMachine()
        func transition(_ state: DownloadState) {
            _ = machine.transition(to: state)
        }

        transition(.inspecting)
        let metadata: DownloadMetadata
        if let prefetchedMetadata {
            // Probed moments ago by the calling engine in this
            // same download; a second HEAD would only repeat it.
            metadata = prefetchedMetadata
        } else if probeCache?.hint(for: url)?.headBroken == true {
            // HEAD is known to fail on this host (Phase 20):
            // skip it and proceed with the same empty metadata a
            // failed HEAD produces. The GET is authoritative.
            metadata = DownloadMetadata(
                finalURL: url, headStatus: nil, headSucceeded: false,
                contentLength: nil, etag: nil, acceptsRanges: false,
                contentDisposition: nil, contentType: nil
            )
        } else {
            metadata = try await inspect(url: url)
            probeCache?.recordHead(
                url: url, succeeded: metadata.headSucceeded
            )
        }
        if handle.isCancelled {
            transition(.cancelled)
            throw DownloadError.cancelled
        }

        transition(.queued)
        transition(.preparing)

        // Destination directory: create if missing.
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        } catch {
            transition(.failed)
            throw DownloadError.filesystem(
                "could not create destination directory \(directory.path): \(error.localizedDescription)"
            )
        }

        // Disk-space precheck when the size is known from HEAD.
        // (The GET response length is validated during transfer;
        // this only fails fast before writing anything.)
        if let knownSize = metadata.contentLength, knownSize > 0,
           let available = availableCapacity(at: directory),
           knownSize > available {
            transition(.failed)
            throw DownloadError.insufficientSpace(
                required: knownSize,
                available: available
            )
        }

        transition(.downloading)
        let outcome: TransferOutcome
        do {
            outcome = try await transfer(
                url: url,
                directory: directory,
                handle: handle,
                progress: progress
            )
        } catch let error as DownloadError {
            transition(error == .cancelled ? .cancelled : .failed)
            throw error
        } catch {
            transition(.failed)
            throw DownloadError.network(error.localizedDescription)
        }

        // From here the partial file exists; every failure path
        // must remove it and leave no final file.
        do {
            if handle.isCancelled {
                throw DownloadError.cancelled
            }
            // Phase 32: pause is honored in verify too
            // (the resumable wrapper maps it to
            // `.pauseUnsupported` for this sequential
            // path; a direct caller sees `.paused`).
            if handle.isPaused {
                throw DownloadError.paused
            }
            // Phase 32: final size assertion — the file
            // on disk must hold exactly the bytes the
            // transfer counted before it can finalize.
            guard PartialFile.regularFileSize(
                at: outcome.partialURL
            ) == outcome.bytesReceived else {
                throw DownloadError.invalidResponse(
                    "partial file size does not match "
                        + "transferred byte count "
                        + "\(outcome.bytesReceived)"
                )
            }

            transition(.verifying)
            let fileSHA = try Self.sha256Hex(
                ofFileAt: outcome.partialURL, handle: handle
            )
            guard fileSHA == outcome.transferSHA256Hex else {
                throw DownloadError.checksumMismatch(
                    expected: outcome.transferSHA256Hex,
                    actual: fileSHA
                )
            }
            if let expected, fileSHA != expected {
                throw DownloadError.checksumMismatch(
                    expected: expected,
                    actual: fileSHA
                )
            }
            if handle.isCancelled {
                throw DownloadError.cancelled
            }
            if handle.isPaused {
                throw DownloadError.paused
            }

            transition(.finalizing)
            let finalURL = try finalize(
                partialURL: outcome.partialURL,
                filename: outcome.filename,
                directory: directory
            )
            transition(.completed)

            return DownloadResult(
                fileURL: finalURL,
                filename: finalURL.lastPathComponent,
                byteCount: outcome.bytesReceived,
                sha256Hex: fileSHA,
                finalURL: outcome.finalURL,
                metadata: metadata
            )
        } catch let error as DownloadError {
            try? FileManager.default.removeItem(at: outcome.partialURL)
            transition(error == .cancelled ? .cancelled : .failed)
            throw error
        } catch {
            try? FileManager.default.removeItem(at: outcome.partialURL)
            transition(.failed)
            throw DownloadError.filesystem(error.localizedDescription)
        }
    }

    // MARK: Transfer

    private func transfer(
        url: URL,
        directory: URL,
        handle: DownloadHandle,
        progress: (@Sendable (DownloadProgressUpdate) -> Void)?
    ) async throws -> TransferOutcome {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = requestTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        // Identity encoding: bytes on disk must be the bytes the
        // server declared (length/checksum), never a transparently
        // decoded transform.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let delegate = TransferDelegate(
            initialURL: url,
            destinationDirectory: directory,
            handle: handle,
            progress: progress,
            rateLimiter: rateLimiter
        )
        let delegateQueue = OperationQueue()
        delegateQueue.name = "FluxoraEngine.transfer"
        delegateQueue.maxConcurrentOperationCount = 1

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeoutSeconds
        configuration.waitsForConnectivity = false
        // Phase 24 (HTTP/2 check): a single sequential
        // transfer needs one connection; this caps
        // connections per host for this session only and
        // does not disable HTTP/2 negotiation (no TLS or
        // protocol restriction anywhere in the engine).
        configuration.httpMaximumConnectionsPerHost = 1
        let session = URLSession(
            configuration: configuration,
            delegate: delegate,
            delegateQueue: delegateQueue
        )
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: request)
        handle.register(task: task)
        defer { handle.clearTask() }

        return try await withCheckedThrowingContinuation { continuation in
            delegate.setContinuation(continuation)
            task.resume()
        }
    }

    // MARK: Finalization

    /// Atomically moves the partial file to a collision-safe final
    /// name in the same directory. Never overwrites: "name.ext",
    /// then "name (1).ext", "name (2).ext", ...
    private func finalize(
        partialURL: URL,
        filename: String,
        directory: URL
    ) throws -> URL {
        // Phase 23: re-sanitize at finalize (stored names
        // from older builds may carry bidi/format spoofing)
        // and never overwrite or follow an existing entry,
        // dangling symlink included (FinalizeMove).
        let filename = FilenameSanitizer
            .sanitizedOrDefault(filename)
        let (stem, ext) = FilenameSanitizer.splitExtension(filename)
        for attempt in 0...10_000 {
            let candidateName = attempt == 0
                ? filename
                : "\(stem) (\(attempt))\(ext)"
            let candidate = directory.appendingPathComponent(candidateName)
            if FinalizeMove.existsIncludingDanglingSymlink(
                at: candidate
            ) {
                continue
            }
            if try FinalizeMove.moveWithoutOverwriting(
                partialURL: partialURL, candidateURL: candidate
            ) {
                // Phase 22 (H1): quarantine-mark the finalized
                // file so Gatekeeper assesses it on first open.
                Quarantine.apply(to: candidate)
                return candidate
            }
            // Lost a race with another creator: next suffix.
        }
        throw DownloadError.filesystem(
            "could not find an unused destination name for \(filename)"
        )
    }

    // MARK: Helpers

    /// Available capacity for important usage on the destination
    /// volume, when the system reports it.
    private func availableCapacity(at directory: URL) -> Int64? {
        let values = try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        )
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// Streaming SHA-256 of a file in bounded 1 MiB
    /// chunks (Phase 24: raised from 256 KiB — the one
    /// buffer enlargement with no invariant surface:
    /// read-only, bounded memory, same digest).
    /// Phase 32: `handle` is checked every chunk so
    /// pause/cancel during verification of a large file
    /// take effect within one 1 MiB read instead of
    /// after the full hash. Throws `.cancelled` /
    /// `.paused` accordingly (cancel wins).
    static func sha256Hex(
        ofFileAt url: URL,
        handle: DownloadHandle? = nil
    ) throws -> String {
        let fileHandle: FileHandle
        do {
            fileHandle = try FileHandle(forReadingFrom: url)
        } catch {
            throw DownloadError.filesystem(
                "could not open file for verification: \(error.localizedDescription)"
            )
        }
        defer { try? fileHandle.close() }

        var hasher = SHA256()
        while true {
            if let handle {
                if handle.isCancelled {
                    throw DownloadError.cancelled
                }
                if handle.isPaused {
                    throw DownloadError.paused
                }
            }
            let chunk: Data?
            do {
                chunk = try fileHandle.read(upToCount: 1024 * 1024)
            } catch {
                throw DownloadError.filesystem(
                    "could not read file for verification: \(error.localizedDescription)"
                )
            }
            guard let chunk, !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
        }
        return hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Ranged GET probe delegate

/// Captures the response headers of a `Range: bytes=0-0` probe
/// and cancels the task before any body byte is consumed, so a
/// server that ignores Range and answers 200 with the whole file
/// costs one round trip, not a full download. The continuation is
/// resumed exactly once, with nil when no usable response arrived.
///
/// `@unchecked Sendable` justification: mutable state is guarded
/// by `lock`; delegate callbacks arrive on a serial queue.
final class RangeProbeDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let requestURL: URL
    private let lock = NSLock()
    private var continuation: CheckedContinuation<DownloadMetadata?, Never>?
    private var finished = false
    private var metadata: DownloadMetadata?

    init(requestURL: URL) {
        self.requestURL = requestURL
        super.init()
    }

    func setContinuation(
        _ continuation: CheckedContinuation<DownloadMetadata?, Never>
    ) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    // Phase 22 (M3): revalidate every redirect hop.
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirectDecision(
            response: response, task: task,
            newRequest: request, initialURL: requestURL,
            completionHandler: completionHandler
        )
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if let http = response as? HTTPURLResponse {
            metadata = Self.metadata(from: http, requestURL: requestURL)
        }
        lock.unlock()
        // Headers are all we came for; never consume the body.
        completionHandler(.cancel)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let metadata = self.metadata
        lock.unlock()
        continuation?.resume(returning: metadata)
    }

    /// Interprets a probe response. Only 206 (range honored),
    /// 416 with a `bytes */<total>` Content-Range (empty or
    /// unsatisfiable representation), and 200 (range ignored)
    /// produce metadata; anything else is a failed probe.
    static func metadata(
        from http: HTTPURLResponse,
        requestURL: URL
    ) -> DownloadMetadata? {
        // Phase 32: encoded probe answers describe the
        // encoded variant; not trustworthy metadata.
        guard ContentEncodingValidator.isIdentity(
            http.value(forHTTPHeaderField: "Content-Encoding")
        ) else { return nil }
        let finalURL = RedirectValidator.strippingUserinfo(
            http.url ?? requestURL
        )
        let etag = http.value(forHTTPHeaderField: "ETag")
        let disposition = http.value(forHTTPHeaderField: "Content-Disposition")
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        switch http.statusCode {
        case 206:
            // Size comes from the Content-Range total, which must
            // describe exactly the one byte we asked for. A lying
            // or `*`-total answer is not trustworthy metadata.
            guard let header = http.value(forHTTPHeaderField: "Content-Range"),
                  let parsed = parseContentRange(header),
                  parsed.start == 0, parsed.end == 0, parsed.total >= 1
            else { return nil }
            return DownloadMetadata(
                finalURL: finalURL, headStatus: nil, headSucceeded: false,
                contentLength: parsed.total, etag: etag,
                acceptsRanges: true, contentDisposition: disposition,
                contentType: contentType, probeSucceeded: true
            )
        case 416:
            guard let header = http.value(forHTTPHeaderField: "Content-Range"),
                  let total = parseUnsatisfiableTotal(header)
            else { return nil }
            return DownloadMetadata(
                finalURL: finalURL, headStatus: nil, headSucceeded: false,
                contentLength: total, etag: etag,
                acceptsRanges: true, contentDisposition: disposition,
                contentType: contentType, probeSucceeded: true
            )
        case 200:
            // Range ignored: ranges are not usable, but size and
            // filename headers are still honest metadata. Callers
            // fall back to the sequential GET.
            let length: Int64?
            if let header = http.value(forHTTPHeaderField: "Content-Length"),
               let value = Int64(header.trimmingCharacters(in: .whitespaces)),
               value >= 0 {
                length = value
            } else if http.expectedContentLength >= 0 {
                length = http.expectedContentLength
            } else {
                length = nil
            }
            return DownloadMetadata(
                finalURL: finalURL, headStatus: nil, headSucceeded: false,
                contentLength: length, etag: etag,
                acceptsRanges: false, contentDisposition: disposition,
                contentType: contentType, probeSucceeded: true
            )
        default:
            return nil
        }
    }

    /// Parses `bytes <start>-<end>/<total>` strictly (same rules
    /// as the segment delegates; a `*` total is rejected).
    static func parseContentRange(
        _ header: String
    ) -> (start: Int64, end: Int64, total: Int64)? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("bytes ") else { return nil }
        let spec = String(trimmed.dropFirst("bytes ".count))
        let slashParts = spec.split(separator: "/", omittingEmptySubsequences: false)
        guard slashParts.count == 2,
              let total = Int64(slashParts[1].trimmingCharacters(in: .whitespaces)),
              total >= 0
        else { return nil }
        let rangeParts = slashParts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard rangeParts.count == 2,
              let start = Int64(rangeParts[0].trimmingCharacters(in: .whitespaces)),
              let end = Int64(rangeParts[1].trimmingCharacters(in: .whitespaces)),
              start >= 0, end >= start
        else { return nil }
        return (start, end, total)
    }

    /// Parses the total from `bytes */<total>` (416 response).
    static func parseUnsatisfiableTotal(_ header: String) -> Int64? {
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("bytes */") else { return nil }
        let total = Int64(
            trimmed.dropFirst("bytes */".count)
                .trimmingCharacters(in: .whitespaces)
        )
        guard let total, total >= 0 else { return nil }
        return total
    }
}
