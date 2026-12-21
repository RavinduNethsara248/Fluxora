import CryptoKit
import Foundation

/// Outcome of one sequential GET transfer, delivered exactly once.
struct TransferOutcome: Sendable {
    /// Partial file the body was streamed into (exists on success;
    /// the engine deletes it on any failure).
    let partialURL: URL
    /// Filename determined from the GET response (sanitized).
    let filename: String
    /// Exact body bytes received and written.
    let bytesReceived: Int64
    /// Declared Content-Length when known; nil for
    /// unknown-length/chunked responses.
    let declaredLength: Int64?
    /// SHA-256 of the bytes as received, computed incrementally.
    /// The engine re-hashes the written file during verification
    /// and requires both to agree.
    let transferSHA256Hex: String
    /// URL after redirects.
    let finalURL: URL
    /// ETag from the GET response, if any.
    let etag: String?
}

/// URLSession delegate that streams one GET response body into a
/// partial file with bounded memory.
///
/// Threading: URLSession calls delegate methods on the serial
/// delegate queue supplied by the engine, so file writes and hashing
/// happen off the cooperative pool and off the main thread. All
/// mutable state is additionally guarded by `lock` because
/// cancellation can arrive from any thread. The continuation is
/// resumed exactly once (`finished` flag).
///
/// `@unchecked Sendable` justification: every mutable property is
/// accessed only under `lock`, except the immutable configuration.
final class TransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// Originally requested URL; redirect hops are validated
    /// against its host class (Phase 22, M3).
    private let initialURL: URL
    private let destinationDirectory: URL
    private let handle: DownloadHandle
    private let progress: (@Sendable (DownloadProgressUpdate) -> Void)?
    /// Shared global speed limiter (Phase 15); nil = unthrottled,
    /// exactly the pre-Phase-15 behavior.
    private let rateLimiter: RateLimiter?

    private let lock = NSLock()
    private var continuation: CheckedContinuation<TransferOutcome, Error>?
    private var finished = false
    private var failure: DownloadError?

    private var fileHandle: FileHandle?
    private var partialURL: URL?
    private var filename = FilenameSanitizer.defaultName
    private var finalURL: URL?
    private var etag: String?
    private var declaredLength: Int64?
    private var bytesReceived: Int64 = 0
    private var hasher = SHA256()
    private var firstByteDate: Date?
    private var lastProgressDate: Date?
    /// Phase 32 drip-feed guard + unknown-length disk
    /// guard bookkeeping.
    private var dripGuard = DripFeedGuard()
    private var lastDiskCheckBytes: Int64 = 0

    init(
        initialURL: URL,
        destinationDirectory: URL,
        handle: DownloadHandle,
        progress: (@Sendable (DownloadProgressUpdate) -> Void)?,
        rateLimiter: RateLimiter? = nil
    ) {
        self.initialURL = initialURL
        self.destinationDirectory = destinationDirectory
        self.handle = handle
        self.progress = progress
        self.rateLimiter = rateLimiter
        super.init()
    }

    /// Stores the continuation to resume when the transfer ends.
    /// Called by the engine before the task is resumed.
    func setContinuation(_ continuation: CheckedContinuation<TransferOutcome, Error>) {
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
            newRequest: request, initialURL: initialURL,
            completionHandler: completionHandler
        )
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }

        guard let http = response as? HTTPURLResponse else {
            failure = .invalidResponse("non-HTTP response")
            completionHandler(.cancel)
            return
        }
        finalURL = RedirectValidator.strippingUserinfo(
            http.url ?? dataTask.originalRequest?.url ?? initialURL
        )
        etag = http.value(forHTTPHeaderField: "ETag")

        // Only a plain 200 is a successful sequential download.
        // Redirects have already been followed by URLSession; a 206
        // here means the server sent partial content we never asked
        // for, which must never be treated as the whole file.
        guard http.statusCode == 200 else {
            if (200...299).contains(http.statusCode) {
                failure = .invalidResponse("unexpected HTTP \(http.statusCode) for sequential GET")
            } else {
                // Phase 24: capture Retry-After on the
                // handle so the queue layer can honor it
                // for its 403-once / 429-budget retry.
                handle.noteRetryAfter(
                    HTTPFailureClassifier.parseRetryAfter(
                        http.value(
                            forHTTPHeaderField: "Retry-After"
                        )
                    )
                )
                failure = .httpStatus(http.statusCode)
            }
            completionHandler(.cancel)
            return
        }

        if handle.isCancelled {
            failure = .cancelled
            completionHandler(.cancel)
            return
        }

        // Declared length: prefer the explicit header; fall back to
        // URLSession's expectedContentLength (-1 means unknown).
        if let header = http.value(forHTTPHeaderField: "Content-Length"),
           let value = Int64(header.trimmingCharacters(in: .whitespaces)),
           value >= 0 {
            declaredLength = value
        } else if http.expectedContentLength >= 0 {
            declaredLength = http.expectedContentLength
        } else {
            declaredLength = nil
        }

        // Phase 32: identity encoding was requested; a
        // content coding in the answer invalidates the
        // length/ETag semantics (see validator doc).
        if let encodingFailure = ContentEncodingValidator
            .failure(
                for: http.value(
                    forHTTPHeaderField: "Content-Encoding"
                ),
                context: "sequential GET"
            ) {
            failure = encodingFailure
            completionHandler(.cancel)
            return
        }

        // Phase 32: disk guard at response time. The
        // probe-based precheck misses unknown-length and
        // probe-failed downloads; here the declared
        // length (when known) is authoritative, and even
        // an unknown-length body must not start on a
        // volume that is already effectively full.
        if let available = Self.availableCapacity(
            at: destinationDirectory
        ) {
            let required = declaredLength ?? 0
            if required > available
                || (declaredLength == nil
                    && available < Self.diskReserveBytes) {
                failure = .insufficientSpace(
                    required: required,
                    available: available
                )
                completionHandler(.cancel)
                return
            }
        }

        filename = FilenameSanitizer.determineFilename(
            contentDisposition: http.value(forHTTPHeaderField: "Content-Disposition"),
            finalURL: finalURL ?? destinationDirectory
        )

        // Create the partial file inside the destination directory
        // so finalization is a same-volume atomic rename. The name
        // is hidden and unique; the final name is chosen later.
        let partialName = ".\(filename).fluxora-partial-\(UUID().uuidString)"
        let url = destinationDirectory.appendingPathComponent(partialName)
        do {
            // Phase 22 (M2): O_CREAT|O_EXCL|O_NOFOLLOW — a
            // pre-planted symlink at this path is a collision,
            // never a file to write through.
            fileHandle = try PartialFile.createNew(at: url)
            partialURL = url
            // Phase 24: best-effort F_PREALLOCATE for the
            // declared length (no truncate: the file must
            // grow only by bytes actually received, so a
            // crash-orphaned partial never masquerades as
            // complete-size; failure is silent).
            if let declaredLength, declaredLength > 0,
               let fileHandle {
                PartialFile.preallocateBestEffort(
                    file: fileHandle,
                    totalBytes: declaredLength
                )
            }
        } catch let error as DownloadError {
            failure = error
            completionHandler(.cancel)
            return
        } catch {
            failure = .filesystem("could not open partial file: \(error.localizedDescription)")
            completionHandler(.cancel)
            return
        }

        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        lock.lock()
        if failure != nil || finished {
            lock.unlock()
            return
        }
        if firstByteDate == nil {
            firstByteDate = Date()
        }
        // Phase 24 (write buffers): chunks are written
        // through immediately, deliberately not coalesced
        // into a larger userspace buffer. URLSession
        // already delivers sizable Data chunks; a
        // coalescing buffer would hold received-but-
        // unwritten bytes across the overlong check,
        // progress, hashing, and rate-limiter charging,
        // for a saving of a few write(2) calls into the
        // page cache — synchronize() at attempt end is
        // the expensive operation, and it is already
        // once per attempt here. See NOTES-B.md.
        do {
            try fileHandle?.write(contentsOf: data)
        } catch {
            // Phase 32: ENOSPC is resumable, not hard.
            failure = DownloadError.writeFailure(
                error,
                context: "write to partial file failed",
                required: declaredLength ?? bytesReceived
            )
            lock.unlock()
            dataTask.cancel()
            return
        }
        hasher.update(data: data)
        bytesReceived += Int64(data.count)

        // Overlong body: more bytes than declared can never be a
        // correct file. Fail fast instead of writing unbounded data.
        if let declared = declaredLength, bytesReceived > declared {
            failure = .unexpectedSize(expected: declared, received: bytesReceived)
            lock.unlock()
            dataTask.cancel()
            return
        }

        // Phase 32: unknown-length disk guard, re-checked
        // every 16 MiB written: stop with resumable
        // `.insufficientSpace` before the volume is
        // completely full (other apps, the store's WAL,
        // and finalize all still need room). Known-length
        // bodies were checked against their exact size.
        if declaredLength == nil,
           bytesReceived - lastDiskCheckBytes
               >= 16 * 1024 * 1024 {
            lastDiskCheckBytes = bytesReceived
            if let available = Self.availableCapacity(
                at: destinationDirectory
            ), available < Self.diskReserveBytes {
                failure = .insufficientSpace(
                    required: bytesReceived,
                    available: available
                )
                lock.unlock()
                dataTask.cancel()
                return
            }
        }

        // Phase 32: drip-feed guard. The request timeout
        // only bounds inactivity, so 1 byte per timeout
        // window could hold a queue slot indefinitely.
        // Skipped under an actual user rate limit (slow
        // is then intentional) and for the final chunk.
        // The limiter object itself is always injected
        // by AppModel, so testing it for nil would leave
        // this guard permanently inert; test the limit.
        if rateLimiter?.currentLimitBytesPerSecond == nil,
           declaredLength.map({ bytesReceived < $0 }) ?? true,
           dripGuard.isDripping(
               totalBytes: bytesReceived, now: Date()
           ) {
            failure = .network(
                "transfer stalled: under "
                    + "\(DripFeedGuard.minimumBytesPerWindow) "
                    + "bytes in "
                    + "\(Int(DripFeedGuard.windowSeconds))s"
            )
            lock.unlock()
            dataTask.cancel()
            return
        }

        let update = makeProgressUpdateLocked()
        let shouldReport = shouldReportProgressLocked()
        // Phase 15 throttle inputs, captured under the lock: the
        // bytes just written, and whether this chunk completed
        // the declared body (then completion is not delayed).
        let written = data.count
        let isFinalChunk = declaredLength.map {
            bytesReceived >= $0
        } ?? false
        lock.unlock()

        if shouldReport {
            progress?(update)
        }

        // Charge after writing + reporting, wait with no lock
        // held. Blocking this serial delegate queue is the
        // back-pressure: URLSession delivers no more data to
        // this task until we return. Pause/cancel cancel the
        // task and queue didCompleteWithError behind this call;
        // the wait checks the handle every 50 ms and returns
        // promptly, so they stay responsive.
        if let rateLimiter {
            if isFinalChunk {
                rateLimiter.charge(forBytes: written)
            } else {
                let handle = self.handle
                rateLimiter.waitBlocking(forBytes: written) {
                    !handle.isCancelled && !handle.isPaused
                }
            }
        }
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

        // Close the partial file before reporting, whatever
        // happened. Phase 22 (M14): a synchronize() failure at
        // attempt end is fatal — the bytes cannot be trusted
        // durable, so the transfer fails instead of finalizing
        // (an earlier, more specific failure still wins).
        if let fileHandle {
            do {
                try fileHandle.synchronize()
            } catch let syncError {
                if failure == nil, error == nil {
                    failure = DownloadError.writeFailure(
                        syncError,
                        context: "could not flush partial file",
                        required: declaredLength ?? bytesReceived
                    )
                }
            }
            try? fileHandle.close()
            self.fileHandle = nil
        }

        let continuation = self.continuation
        self.continuation = nil

        if let failure {
            let partial = partialURL
            lock.unlock()
            if let partial {
                try? FileManager.default.removeItem(at: partial)
            }
            continuation?.resume(throwing: failure)
            return
        }

        if let error {
            let partial = partialURL
            let declared = declaredLength
            let received = bytesReceived
            let wasCancelled = handle.isCancelled
                || (error as? URLError)?.code == .cancelled
            lock.unlock()
            if let partial {
                try? FileManager.default.removeItem(at: partial)
            }
            if wasCancelled {
                continuation?.resume(throwing: DownloadError.cancelled)
            } else if let declared, received < declared {
                // Connection dropped / closed early: this is a
                // truncated body, never a success.
                continuation?.resume(
                    throwing: DownloadError.truncated(expected: declared, received: received)
                )
            } else {
                continuation?.resume(
                    throwing: DownloadError.network(error.localizedDescription)
                )
            }
            return
        }

        // Transport completed. Validate the byte count against the
        // declared length before declaring success.
        if let declared = declaredLength, bytesReceived != declared {
            let partial = partialURL
            let received = bytesReceived
            lock.unlock()
            if let partial {
                try? FileManager.default.removeItem(at: partial)
            }
            if received < declared {
                continuation?.resume(
                    throwing: DownloadError.truncated(expected: declared, received: received)
                )
            } else {
                continuation?.resume(
                    throwing: DownloadError.unexpectedSize(expected: declared, received: received)
                )
            }
            return
        }

        guard let partial = partialURL, let final = finalURL else {
            lock.unlock()
            continuation?.resume(
                throwing: DownloadError.invalidResponse("transfer finished without a response")
            )
            return
        }

        let outcome = TransferOutcome(
            partialURL: partial,
            filename: filename,
            bytesReceived: bytesReceived,
            declaredLength: declaredLength,
            transferSHA256Hex: hasher.finalize()
                .map { String(format: "%02x", $0) }.joined(),
            finalURL: final,
            etag: etag
        )
        let finalUpdate = makeProgressUpdateLocked()
        lock.unlock()

        // Final progress callback always fires on success.
        progress?(finalUpdate)
        continuation?.resume(returning: outcome)
    }

    /// Phase 32: free-space floor kept in reserve for
    /// unknown-length bodies (see disk guard above).
    static let diskReserveBytes: Int64 = 32 * 1024 * 1024

    static func availableCapacity(at directory: URL) -> Int64? {
        let values = try? directory.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        )
        return values?.volumeAvailableCapacityForImportantUsage
    }

    // MARK: Progress helpers (call with lock held)

    private func makeProgressUpdateLocked() -> DownloadProgressUpdate {
        let speed: Double
        if let first = firstByteDate {
            let elapsed = Date().timeIntervalSince(first)
            speed = elapsed > 0 ? Double(bytesReceived) / elapsed : 0
        } else {
            speed = 0
        }
        return DownloadProgressUpdate(
            bytesReceived: bytesReceived,
            totalBytes: declaredLength,
            bytesPerSecond: speed.isFinite ? speed : 0
        )
    }

    /// Throttles progress callbacks to at most ~10 per second.
    private func shouldReportProgressLocked() -> Bool {
        let now = Date()
        if let last = lastProgressDate, now.timeIntervalSince(last) < 0.1 {
            return false
        }
        lastProgressDate = now
        return true
    }
}


/// Phase 32: pathological drip-feed detection shared by
/// the transfer delegates. A window opens at the first
/// byte; if a full `windowSeconds` passes with fewer
/// than `minimumBytesPerWindow` new bytes, the transfer
/// is stalled in every practical sense (~182 B/s floor —
/// far below any usable link, so legitimately slow
/// connections are untouched; user rate limiting disables
/// the guard at the call site). Pure value type with an
/// injectable clock for tests.
struct DripFeedGuard: Sendable {
    static let windowSeconds: TimeInterval = 90
    static let minimumBytesPerWindow: Int64 = 16 * 1024

    private var windowStart: Date?
    private var windowStartBytes: Int64 = 0

    mutating func isDripping(
        totalBytes: Int64,
        now: Date
    ) -> Bool {
        guard let start = windowStart else {
            windowStart = now
            windowStartBytes = totalBytes
            return false
        }
        guard now.timeIntervalSince(start)
            >= Self.windowSeconds
        else { return false }
        let gained = totalBytes - windowStartBytes
        // Roll the window either way: a transfer that
        // recovered gets a fresh window, not a debt.
        windowStart = now
        windowStartBytes = totalBytes
        return gained < Self.minimumBytesPerWindow
    }
}
