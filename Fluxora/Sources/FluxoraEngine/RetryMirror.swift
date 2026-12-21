import Foundation

// MARK: - Phase 24: 403/429 retry classification, mirror
// fallback policy, and DNS pre-warm.
//
// Layering (deliberate, to avoid retry storms):
//
// 1. Segment-part layer (Segmented/Resumable delegates +
//    `downloadPart`): the pre-existing transient set
//    (truncation, transport, HTTP 408/429/5xx) retries a
//    part up to `maxSegmentRetries`, resuming from written
//    bytes. Phase 24 only makes that layer honor a
//    `Retry-After` header (capped, see below) and bubble
//    up instead of sleeping when the server asks for a
//    longer wait than a worker should hold. HTTP 403 is
//    NEVER retried at this layer: with up to 16 parts in
//    flight, per-part 403 retries would be a thundering
//    herd against a server that just said "forbidden".
//
// 2. Queue/run layer (`DownloadQueue.finish`): HTTP 403
//    gets exactly ONE automatic retry of the whole
//    download after a backoff (some 403s are transient:
//    CDN signed-URL propagation, rate limiting reported
//    as 403, WAF challenge cooldown). HTTP 429 keeps the
//    pre-existing queue transient budget (`maxRetries`),
//    which already includes at least one retry; Phase 24
//    makes its delay honor `Retry-After` instead of only
//    the exponential schedule. User pause/cancel always
//    win over both: the queue checks user intent before
//    consulting this classifier, and a user-paused
//    download is never auto-retried.
//
// 3. Mirror layer (`DownloadQueue`): only after a hard
//    failure (or exhausted budgets) is a user-supplied
//    mirror URL tried, as a NEW download record. See
//    `MirrorPolicy` for why same-record reuse is unsafe.
//
// `Retry-After` reaches the queue through
// `DownloadHandle.noteRetryAfter` (delegates capture the
// header; `DownloadError.httpStatus` intentionally keeps
// its existing shape so no exhaustive switch anywhere
// breaks). Segment attempts also carry it on their
// internal attempt error for the part-level backoff.

/// Pure classification of download failures for the
/// retry layers above. No I/O; `now` is injectable so
/// HTTP-date parsing is testable.
public enum HTTPFailureClassifier {
    /// Longest `Retry-After` a segment worker will sleep
    /// through in place. Longer server-requested waits
    /// bubble to the queue, which requeues with
    /// `nextRetryAt` and frees the concurrency slot
    /// instead of parking a worker (and, in the resumable
    /// engine, its sibling parts' abort state).
    public static let maxSegmentRetryAfterDelay: TimeInterval = 30

    /// Hard cap on any honored `Retry-After`, however
    /// large the header. A hostile or broken server must
    /// not be able to park a download for hours; the
    /// queue's own `maxRetryDelay` may cap lower still.
    public static let maxRetryAfterDelay: TimeInterval = 300

    /// Decision for the queue/run layer.
    public enum QueueDecision: Sendable, Equatable {
        /// HTTP 403 and the one automatic retry has not
        /// been used yet: requeue once after `delay`.
        /// Does not consume the transient retry budget.
        case retryOnce(delay: TimeInterval)
        /// Transient failure (408/429/5xx, truncation,
        /// transport): requeue under the existing
        /// `maxRetries` budget after at least `delay`
        /// (the queue takes the max with its exponential
        /// schedule, then caps at `maxRetryDelay`).
        case transient(minimumDelay: TimeInterval)
        /// No automatic retry: wrong-range/invalid
        /// responses, checksum, filesystem, other 4xx,
        /// a second 403, cancellation, pause, ...
        case hardFailure
    }

    /// Classifies `error` for one queue-level decision.
    ///
    /// - Parameters:
    ///   - retryAfter: parsed `Retry-After` seconds from
    ///     the failing response, if any (see
    ///     `parseRetryAfter`). Capped here at
    ///     `maxRetryAfterDelay`; negative values clamp
    ///     to zero.
    ///   - forbiddenAlreadyRetried: whether this download
    ///     already consumed its one 403 retry (queue
    ///     tracks this per record; a manual resume
    ///     resets it).
    ///   - baseDelay: queue's first-retry delay, used
    ///     when no usable `Retry-After` was sent.
    public static func queueDecision(
        error: DownloadError,
        retryAfter: TimeInterval?,
        forbiddenAlreadyRetried: Bool,
        baseDelay: TimeInterval
    ) -> QueueDecision {
        let serverDelay = retryAfter.map {
            min(max($0, 0), maxRetryAfterDelay)
        }
        switch error {
        case .httpStatus(403):
            guard !forbiddenAlreadyRetried else {
                return .hardFailure
            }
            return .retryOnce(
                delay: max(baseDelay, serverDelay ?? 0)
            )
        case .httpStatus(let status)
            where status == 408 || status == 429
                || (500...599).contains(status):
            return .transient(
                minimumDelay: serverDelay ?? 0
            )
        case .truncated, .network:
            return .transient(minimumDelay: 0)
        case .insufficientSpace:
            // Phase 32: freeing space fixes this; retry
            // under the transient budget but not
            // immediately — a full disk does not heal in
            // the base delay, and hammering it helps no
            // one. The queue caps at maxRetryDelay.
            return .transient(minimumDelay: 60)
        default:
            return .hardFailure
        }
    }

    /// Whether a terminal failure of this kind leaves the
    /// resumable record `paused` (partial + recorded
    /// progress kept, manual resume possible) instead of
    /// `failed` (partial deleted). This is the transient
    /// set plus 403: deleting recorded bytes on a first
    /// 403 would make the queue's one retry restart from
    /// zero and would destroy progress a manual resume
    /// could have used. Representation safety is
    /// unchanged: resume still revalidates size + strong
    /// ETag and restarts clean on any mismatch, so kept
    /// bytes are never combined with a different
    /// representation.
    public static func leavesResumable(
        _ error: DownloadError
    ) -> Bool {
        switch error {
        case .truncated, .network, .insufficientSpace:
            // Phase 32: ENOSPC keeps recorded progress;
            // deleting it would punish the user twice.
            return true
        case .httpStatus(let status):
            return status == 403 || status == 408
                || status == 429
                || (500...599).contains(status)
        default:
            return false
        }
    }

    /// Segment-part retry decision. Returns the delay to
    /// sleep before the next part attempt, or nil when
    /// the part must not retry in place (hard failure,
    /// 403, or a `Retry-After` longer than
    /// `maxSegmentRetryAfterDelay`, which bubbles to the
    /// queue layer). `attempt` is the 1-based attempt
    /// that just failed; the pre-Phase-24 linear backoff
    /// (0.2s, 0.4s, ...) is the floor.
    public static func segmentRetryDelay(
        error: DownloadError,
        retryAfter: TimeInterval?,
        attempt: Int
    ) -> TimeInterval? {
        switch error {
        case .truncated, .network:
            break
        case .httpStatus(let status)
            where status == 408 || status == 429
                || (500...599).contains(status):
            break
        default:
            // Includes 403 (queue-layer once-retry only)
            // and every hard failure.
            return nil
        }
        let floor = 0.2 * Double(max(attempt, 1))
        guard let retryAfter else { return floor }
        let serverDelay = max(retryAfter, 0)
        guard serverDelay <= maxSegmentRetryAfterDelay
        else { return nil }
        return max(floor, serverDelay)
    }

    /// Parses a `Retry-After` header value: either
    /// delta-seconds (non-negative integer; a fractional
    /// or signed value is rejected, not guessed) or an
    /// HTTP-date (IMF-fixdate, plus the obsolete RFC 850
    /// form recipients are required to accept). Returns
    /// seconds from `now`, clamped at zero for a date in
    /// the past, or nil when unparseable. The result is
    /// NOT capped here; callers cap (see above) so the
    /// raw server request stays visible in tests/logs.
    public static func parseRetryAfter(
        _ header: String?,
        now: Date = Date()
    ) -> TimeInterval? {
        guard let header else { return nil }
        let value = header.trimmingCharacters(
            in: .whitespaces
        )
        guard !value.isEmpty, value.count <= 64 else {
            return nil
        }
        if value.allSatisfy({ $0.isNumber }) {
            // Cap the digit count before converting so a
            // absurd value cannot overflow; anything past
            // a week is clamped by callers anyway.
            guard value.count <= 7,
                  let seconds = TimeInterval(value)
            else { return nil }
            return seconds
        }
        for format in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
        ] {
            let formatter = DateFormatter()
            formatter.locale = Locale(
                identifier: "en_US_POSIX"
            )
            formatter.timeZone = TimeZone(
                secondsFromGMT: 0
            )
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return max(
                    0, date.timeIntervalSince(now)
                )
            }
        }
        return nil
    }
}

// MARK: - Mirror / fallback policy

/// Pure policy for the optional mirror (fallback) URL.
///
/// Chosen design: the mirror runs as a NEW download
/// record (new ID, fresh probe, fresh plan, fresh
/// partial), never by rewriting the original record's
/// URL. Rewriting in place would be unsafe: the original
/// record may carry recorded segment progress, an ETag,
/// a total size, and a partial file belonging to the
/// primary's representation; pointing it at a mirror
/// risks combining bytes from two representations if
/// any revalidation path is ever weakened, and it would
/// erase the primary's failure history. A new record
/// inherits only user intent: destination directory,
/// priority, segment request, and the expected SHA-256
/// (which then proves the mirror served identical bytes
/// when the user supplied one). Without a checksum the
/// mirror's filename/size may legitimately differ; that
/// is inherent to mirrors and is the user's choice.
///
/// The mirror is tried at most once, only on hard
/// failure (including exhausted retry budgets), and
/// never after user pause/cancel. A mirror record never
/// carries its own mirror, so chains cannot form.
public enum MirrorPolicy {
    public enum Decision: Sendable, Equatable {
        case tryMirror(URL)
        case none
    }

    /// Validates a primary/mirror pair at enqueue time.
    /// Returns the mirror to store, or nil when no mirror
    /// was supplied. Throws `DownloadError.invalidURL`
    /// for a malformed mirror or one identical to the
    /// primary (a same-URL "mirror" is just a retry the
    /// classifier already owns; accepting it would
    /// double-download on failure).
    public static func validatedMirror(
        primary: URL,
        mirror: URL?
    ) throws -> URL? {
        guard let mirror else { return nil }
        try SequentialDownloadEngine.validate(url: mirror)
        guard mirror.absoluteString
                != primary.absoluteString
        else {
            throw DownloadError.invalidURL(
                "mirror URL is identical to the primary URL"
            )
        }
        return mirror
    }

    /// Phase 32: engine-side warning hook for an
    /// insecure mirror. Returns a user-facing warning
    /// when the mirror downgrades transport security
    /// (https primary -> http mirror) or would fetch an
    /// executable-type file over plain http, else nil.
    /// The queue exposes this for the Add sheet / list
    /// UI to display BEFORE the mirror ever runs; the
    /// engine never silently treats an http mirror as
    /// equivalent to an https primary. Filename is the
    /// primary's recorded name when known.
    public static func insecureMirrorWarning(
        primary: URL,
        mirror: URL,
        filename: String? = nil
    ) -> String? {
        let primaryScheme = primary.scheme?.lowercased()
        let mirrorScheme = mirror.scheme?.lowercased()
        guard mirrorScheme == "http" else { return nil }
        let executableExtensions: Set<String> = [
            "dmg", "pkg", "app", "exe", "msi", "sh",
            "command", "zip", "tar", "gz", "xz", "7z",
            "jar", "apk", "deb", "rpm",
        ]
        let name = filename ?? mirror.lastPathComponent
        let ext = (name as NSString).pathExtension
            .lowercased()
        if primaryScheme == "https" {
            return "Mirror uses plain HTTP while the "
                + "primary uses HTTPS; the mirror "
                + "download would not be encrypted or "
                + "authenticated."
        }
        if executableExtensions.contains(ext) {
            return "Mirror would download an "
                + "executable-type file (.\(ext)) over "
                + "plain HTTP without encryption or "
                + "authentication."
        }
        return nil
    }

    /// Whether a finished download may spawn its mirror.
    ///
    /// - Parameters:
    ///   - queueDecision: classifier outcome for the
    ///     failure; anything still retryable must retry
    ///     the primary first.
    ///   - transientBudgetExhausted: true when a
    ///     transient failure has no queue retries left.
    ///   - userInitiated: user pause/cancel (including
    ///     pause-unsupported, which is a user action).
    ///   - mirror: stored mirror URL, if any.
    ///   - alreadyTriedMirror: this record already
    ///     spawned a mirror once.
    public static func decision(
        queueDecision: HTTPFailureClassifier.QueueDecision,
        transientBudgetExhausted: Bool,
        userInitiated: Bool,
        mirror: URL?,
        alreadyTriedMirror: Bool,
        primaryResumable: Bool = false,
        blockedByInsufficientSpace: Bool = false
    ) -> Decision {
        // Phase 32: never spawn a mirror while the
        // primary is still resumable (paused with a plan
        // / recorded progress). The user can resume the
        // primary; a mirror running alongside it would
        // download the same file twice and race the
        // final name. Mirrors are for hard failures.
        // Phase 34 (H5): insufficient space blocks
        // explicitly — the mirror writes to the same
        // full destination, so spawning it only fails
        // the same way (and burns the one mirror try).
        guard let mirror, !alreadyTriedMirror,
              !userInitiated, !primaryResumable,
              !blockedByInsufficientSpace
        else { return .none }
        switch queueDecision {
        case .hardFailure:
            return .tryMirror(mirror)
        case .transient where transientBudgetExhausted:
            return .tryMirror(mirror)
        case .retryOnce, .transient:
            return .none
        }
    }

    /// Phase 34 (H5): whether the primary actually has
    /// resumable progress worth protecting from a
    /// mirror spawn. `state == .paused` alone is NOT
    /// enough: every `leavesResumable` failure
    /// (exhausted transient budget, second 403, ...)
    /// persists `.paused`, so the old state-only check
    /// made the mirror unreachable for exactly the
    /// failures it exists for. A paused record with
    /// no recorded bytes (failed at byte 0, sequential
    /// fallback, probe failure) loses nothing to a
    /// mirror; a paused record with a plan, a partial,
    /// and recorded bytes keeps the primary instead.
    public static func hasResumableProgress(
        isPaused: Bool,
        recordedBytes: Int64,
        hasPlan: Bool,
        hasPartial: Bool
    ) -> Bool {
        isPaused && recordedBytes > 0 && hasPlan && hasPartial
    }

    /// Phase 34 (L1): duplicate guard for a mirror
    /// spawn. The caller has already established the
    /// existing record is a different download in the
    /// same destination directory. Filename alone no
    /// longer blocks: an unrelated completed file that
    /// merely shares the primary's filename must not
    /// suppress the mirror. A duplicate is:
    /// - active (queued/paused/downloading/verifying)
    ///   with the mirror's URL, or with a matching
    ///   checksum; or
    /// - completed with a matching checksum, or with
    ///   both the primary's filename AND the mirror's
    ///   URL (the same fetch already finished).
    /// Checksums compare case-insensitively; a missing
    /// checksum on either side never matches.
    public static func isMirrorDuplicate(
        existingURL: String,
        existingFilename: String,
        existingIsActive: Bool,
        existingIsCompleted: Bool,
        existingChecksum: String?,
        mirrorURL: URL,
        primaryFilename: String,
        expectedSHA256: String?
    ) -> Bool {
        let checksumMatch: Bool
        if let expectedSHA256, let existingChecksum,
           !expectedSHA256.isEmpty, !existingChecksum.isEmpty {
            checksumMatch = expectedSHA256.lowercased()
                == existingChecksum.lowercased()
        } else {
            checksumMatch = false
        }
        let sameURL = existingURL == mirrorURL.absoluteString
        if existingIsActive {
            return sameURL || checksumMatch
        }
        if existingIsCompleted {
            return checksumMatch
                || (sameURL
                    && existingFilename == primaryFilename)
        }
        return false
    }
}

// MARK: - DNS pre-warm

/// Resolve-only DNS pre-warming for URLs the user has
/// explicitly added, so the system resolver cache is hot
/// when the transfer (or its Phase 23 rebinding gate)
/// resolves the host moments later — most useful when
/// the download queues behind others.
///
/// Safety contract, deliberately narrow:
/// - Resolution only: no socket, no HTTP request, no
///   TLS. Answers are discarded; nothing here returns
///   addresses, so no caller can mistake a pre-warm for
///   validation. Transfer start still runs the full
///   Phase 23 `RedirectValidator` gate and URLSession
///   still re-resolves at connect (TOCTOU note there).
/// - Only hosts that need DNS are warmed: IP literals,
///   `localhost`, `*.local`, `*.internal`,
///   `*.home.arpa`, and non-canonical numeric spellings
///   are skipped (same `needsResolution` rule as the
///   rebinding gate, so a spelling the gate fails
///   closed on is never handed to the resolver here
///   either). Invalid schemes and credentialed URLs
///   are skipped.
/// - Call this on explicit user action (Add sheet
///   submit / enqueue), never on typing, hover, or
///   clipboard sighting: a DNS query reveals the host
///   to the resolver, and the user has not committed
///   to the download until they add it.
/// - Failures are swallowed. Pre-warm is an
///   optimization; it must never fail an enqueue.
public enum DNSPrewarm {
    /// Maximum distinct hosts warmed per call; batch
    /// adds beyond this warm the rest when their own
    /// enqueue/transfer arrives.
    public static let maxHostsPerCall = 8

    /// Hosts worth warming for `urls`, deduplicated in
    /// first-seen order (case-insensitive), capped at
    /// `maxHostsPerCall`. Pure; the testable core.
    public static func hostsToWarm(
        urls: [URL]
    ) -> [String] {
        var seen: Set<String> = []
        var hosts: [String] = []
        for url in urls {
            guard hosts.count < maxHostsPerCall else {
                break
            }
            guard let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  url.user == nil, url.password == nil,
                  let host = url.host, !host.isEmpty,
                  RedirectValidator.needsResolution(
                      host: host
                  )
            else { continue }
            let key = host.lowercased()
            guard seen.insert(key).inserted else {
                continue
            }
            hosts.append(host)
        }
        return hosts
    }

    /// Fire-and-forget pre-warm on a background queue.
    /// Returns immediately; safe to call from the main
    /// actor (AppModel Add-sheet submit) or the queue
    /// actor (enqueue).
    public static func prewarmInBackground(urls: [URL]) {
        let hosts = hostsToWarm(urls: urls)
        guard !hosts.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for host in hosts {
                _ = try? HostResolver.resolve(host: host)
            }
        }
    }

    /// Awaitable pre-warm with an injectable resolver
    /// (tests). Resolves sequentially off the caller's
    /// executor; errors are swallowed per host. The
    /// production path is `prewarmInBackground`.
    public static func prewarm(
        urls: [URL],
        resolver: @escaping @Sendable (String) throws
            -> [String] = HostResolver.resolve
    ) async {
        let hosts = hostsToWarm(urls: urls)
        guard !hosts.isEmpty else { return }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                for host in hosts {
                    _ = try? resolver(host)
                }
                continuation.resume()
            }
        }
    }
}
