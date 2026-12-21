import Foundation

// MARK: - Per-host probe hint cache (Phase 20)
//
// Probing costs a round trip before the first byte — and, on a
// host without HEAD support, up to the full probe timeout waiting
// for a HEAD answer that never comes, followed by the ranged GET
// probe that actually works. Repeat downloads from the same host
// almost always behave the same way, so the engines remember two
// *strategy* facts per host and skip the doomed step next time:
//
// - `headBroken`: HEAD failed (unsupported, error status, or
//   transport) while a ranged GET probe answered. Next probe goes
//   straight to the ranged GET; HEAD is tried only if that is
//   inconclusive. A sequential download skips its metadata HEAD
//   entirely (the empty metadata it proceeds with is exactly what
//   a failed HEAD produces today).
// - `rangesProvenIgnored`: a Range request without an If-Range
//   validator was answered 200 (full body), proving the host
//   ignores ranges even if it advertises `Accept-Ranges`. Next
//   probe still fetches metadata (size/ETag/filename are
//   per-file and are never cached), but reports
//   `acceptsRanges == false`, so no segment attempt is wasted.
//   A 200 answer to a request that *did* carry If-Range proves
//   nothing (it is also the representation-changed answer) and
//   is never recorded here.
//
// Safety argument: a hint only chooses which probe to run first
// and whether to attempt segmentation. It never supplies size,
// ETag, or filename, and it never bypasses response validation:
// every segment response is still checked exactly as before
// (206, exact Content-Range, Content-Length, ETag) before any
// byte is written, and the 200/wrong-range/representation-change
// fallbacks are unchanged. A stale hint therefore costs at most
// performance, never correctness, and it self-heals: a 206 probe
// or a completed segmented run clears `rangesProvenIgnored`, a
// successful HEAD clears `headBroken`, and every entry expires
// after `ttlSeconds` regardless.
//
// Like `RateLimiter`, the cache is injected: one shared instance
// should be passed to every engine whose downloads should learn
// from each other. `nil` (the default) disables caching and
// reproduces the pre-Phase-20 probe flow exactly.
//
// Entries are keyed by the *request* URL's scheme/host/port, so
// a redirector that always forwards to the same CDN still hits.
// The hint then describes that request-host's observed behavior,
// which is the behavior the next request to it will meet.
//
// `@unchecked Sendable` justification: all mutable state is
// guarded by `lock`; the clock is a `@Sendable` closure.
public final class ProbeCache: @unchecked Sendable {
    /// Strategy facts remembered for one host. Both default to
    /// false ("no reason to deviate from the standard flow").
    public struct Hint: Sendable, Equatable {
        /// HEAD is known to fail on this host; probe with a
        /// ranged GET first.
        public var headBroken: Bool
        /// A Range request was proven ignored (200 without an
        /// If-Range validator); do not attempt segmentation.
        public var rangesProvenIgnored: Bool

        public init(
            headBroken: Bool = false,
            rangesProvenIgnored: Bool = false
        ) {
            self.headBroken = headBroken
            self.rangesProvenIgnored = rangesProvenIgnored
        }
    }

    /// Default entry lifetime: 30 minutes. Long enough to cover
    /// a batch of downloads from one host, short enough that a
    /// host which fixes HEAD/range support is retried soon even
    /// without a self-healing observation.
    public static let defaultTTLSeconds: TimeInterval = 30 * 60

    /// Bound on remembered hosts. When full, the cache clears
    /// rather than evicting selectively: hints are an
    /// optimization, and a clear only costs re-probing.
    static let maxEntries = 512

    private struct Entry {
        var hint: Hint
        var recordedAt: TimeInterval
    }

    private let lock = NSLock()
    private let ttlSeconds: TimeInterval
    private let now: @Sendable () -> TimeInterval
    private var entries: [String: Entry] = [:]

    /// Creates an empty cache. `ttlSeconds <= 0` disables
    /// retention (every lookup misses).
    public init(ttlSeconds: TimeInterval = defaultTTLSeconds) {
        self.ttlSeconds = ttlSeconds
        self.now = { ProcessInfo.processInfo.systemUptime }
    }

    /// Test-only clock injection: `now` must be monotonic seconds.
    init(
        ttlSeconds: TimeInterval,
        now: @escaping @Sendable () -> TimeInterval
    ) {
        self.ttlSeconds = ttlSeconds
        self.now = now
    }

    /// Cache key for a URL: lowercased scheme and host with the
    /// effective port (explicit, or the scheme default), so
    /// `https://example.com/` and `https://EXAMPLE.com:443/`
    /// share an entry while a different port or scheme does not.
    /// Nil for URLs without a scheme/host (never cacheable).
    static func key(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty
        else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    /// The remembered hint for `url`'s host, or nil when nothing
    /// (unexpired) is known. Expired entries are dropped.
    func hint(for url: URL) -> Hint? {
        guard let key = Self.key(for: url) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        guard ttlSeconds > 0,
              now() - entry.recordedAt < ttlSeconds
        else {
            entries[key] = nil
            return nil
        }
        return entry.hint
    }

    /// Records a HEAD outcome, merging into any existing entry
    /// and refreshing its lifetime. Only the `headBroken` fact
    /// is touched; range facts are learned separately.
    func recordHead(url: URL, succeeded: Bool) {
        update(url: url) { $0.headBroken = !succeeded }
    }

    /// Records proof that this host ignores Range requests
    /// (a 200 answer to a Range request carrying no If-Range
    /// validator). Callers must not record the ambiguous
    /// If-Range-rejection case.
    func recordRangesProvenIgnored(url: URL) {
        update(url: url) { $0.rangesProvenIgnored = true }
    }

    /// Records proof that this host honors ranges (a 206 probe
    /// answer or a completed segmented run), clearing any
    /// proven-ignored mark.
    func recordRangesProven(url: URL) {
        update(url: url) { $0.rangesProvenIgnored = false }
    }

    /// Drops any entry for `url`'s host.
    func invalidate(url: URL) {
        guard let key = Self.key(for: url) else { return }
        lock.lock()
        entries[key] = nil
        lock.unlock()
    }

    private func update(url: URL, _ mutate: (inout Hint) -> Void) {
        guard let key = Self.key(for: url), ttlSeconds > 0 else {
            return
        }
        lock.lock()
        defer { lock.unlock() }
        if entries[key] == nil, entries.count >= Self.maxEntries {
            entries.removeAll()
        }
        var entry = entries[key]
            ?? Entry(hint: Hint(), recordedAt: now())
        mutate(&entry.hint)
        entry.recordedAt = now()
        entries[key] = entry
    }
}
