import Foundation

/// Phase 24 pure helpers: persisted media/torrent jobs,
/// the bandwidth schedule, and external-tool version
/// floors. Pure and unit-tested (the app target is not
/// testable); AppModel owns all file IO, timers, and
/// process probing and calls into here for decisions.

// MARK: - Persisted media/torrent jobs (Phase 24)

/// Lifecycle of a persisted media/torrent job. `running`
/// in the file means "was running when last saved" —
/// after a relaunch that is always `interrupted` (the
/// child process died with the app), never silently
/// restarted: the user presses Resume, which re-runs
/// the same request (yt-dlp `--continue` / aria2's
/// control file make that an exact resume).
public enum PersistedJobState: String, Codable, Sendable,
    Equatable
{
    case running
    case interrupted
    case completed
    case failed
    case cancelled

    /// State a job restored from disk starts in.
    public var restored: PersistedJobState {
        self == .running ? .interrupted : self
    }
}

/// One persisted media job: everything needed to re-run
/// the same request, nothing display-transient (no
/// percent/speed/ETA — those are stale the moment they
/// are written). The URL is stored verbatim because
/// Resume needs it; the app writes the file 0600 for
/// exactly that reason (signed URLs carry tokens).
public struct PersistedMediaJob: Codable, Sendable,
    Equatable
{
    public var id: UUID
    public var urlString: String
    /// `MediaFormat.rawValue`; kept as a string so this
    /// target does not depend on FluxoraMedia. Unknown
    /// values (newer build's format) restore as the
    /// app's default format, never a crash.
    public var formatRawValue: String
    public var playlist: Bool
    /// Final destination folder (post-categorize), so
    /// Resume files into the same folder even if the
    /// categorize setting changed since.
    public var destinationPath: String
    public var title: String
    public var state: PersistedJobState
    /// Contained output path when known (completed).
    public var filePath: String?
    public var errorMessage: String?
    public var completedAt: Date?
    public var createdAt: Date

    public init(
        id: UUID,
        urlString: String,
        formatRawValue: String,
        playlist: Bool,
        destinationPath: String,
        title: String,
        state: PersistedJobState,
        filePath: String? = nil,
        errorMessage: String? = nil,
        completedAt: Date? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.urlString = urlString
        self.formatRawValue = formatRawValue
        self.playlist = playlist
        self.destinationPath = destinationPath
        self.title = title
        self.state = state
        self.filePath = filePath
        self.errorMessage = errorMessage
        self.completedAt = completedAt
        self.createdAt = createdAt
    }
}

/// One persisted torrent job. Deliberately NO seed
/// field: seeding is opt-in per download and never
/// sticky (Phase 22), so a restored/resumed torrent
/// always re-runs with seeding OFF, whatever the
/// original job had. There is no way to encode a seed
/// request in this file.
public struct PersistedTorrentJob: Codable, Sendable,
    Equatable
{
    public var id: UUID
    /// "magnet" | "torrentFile" | "remoteTorrentFile"
    /// (mirrors `TorrentSource` cases without depending
    /// on FluxoraTorrent).
    public var sourceKind: String
    /// Magnet URI verbatim, absolute .torrent path, or
    /// remote .torrent URL — i.e. the aria2 argument.
    public var sourceValue: String
    public var destinationPath: String
    public var title: String
    public var state: PersistedJobState
    public var filePath: String?
    public var errorMessage: String?
    public var completedAt: Date?
    /// Phase 15 file-picker selection; nil = all files.
    public var selectedFileIndices: [Int]?
    public var createdAt: Date

    public init(
        id: UUID,
        sourceKind: String,
        sourceValue: String,
        destinationPath: String,
        title: String,
        state: PersistedJobState,
        filePath: String? = nil,
        errorMessage: String? = nil,
        completedAt: Date? = nil,
        selectedFileIndices: [Int]? = nil,
        createdAt: Date
    ) {
        self.id = id
        self.sourceKind = sourceKind
        self.sourceValue = sourceValue
        self.destinationPath = destinationPath
        self.title = title
        self.state = state
        self.filePath = filePath
        self.errorMessage = errorMessage
        self.completedAt = completedAt
        self.selectedFileIndices = selectedFileIndices
        self.createdAt = createdAt
    }
}

/// The `jobs.json` document. Lists are newest-first,
/// matching the app's row order.
public struct PersistedJobsFile: Codable, Sendable,
    Equatable
{
    public var version: Int
    public var media: [PersistedMediaJob]
    public var torrents: [PersistedTorrentJob]

    public init(
        version: Int = JobPersistence.currentVersion,
        media: [PersistedMediaJob] = [],
        torrents: [PersistedTorrentJob] = []
    ) {
        self.version = version
        self.media = media
        self.torrents = torrents
    }
}

/// Codec + policy for `jobs.json`. File IO (atomic
/// write, permissions, location) is AppModel's; every
/// decision that can be wrong is here and tested.
public enum JobPersistence {
    public static let currentVersion = 1
    /// Combined media + torrent cap. Oldest jobs fall
    /// off first; a running job is never the oldest in
    /// practice (it was created recently), and if it
    /// somehow is, dropping it only loses its Resume
    /// entry — the partial file stays on disk.
    public static let maxJobs = 100
    /// Decode ceiling: 100 jobs with long magnets fit
    /// far under this; anything bigger is not our file.
    public static let maxFileBytes = 2 * 1024 * 1024
    /// Per-field ceilings applied on decode (a hand- or
    /// tool-edited file must not flood the UI or memory).
    static let maxURLLength = 8192
    static let maxTitleLength = 512
    static let maxErrorLength = 1024

    /// Encodes after capping. Sorted keys + ISO 8601
    /// dates so the file is diffable by eye.
    public static func encode(
        _ file: PersistedJobsFile
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(capped(file))
    }

    /// Decodes tolerantly: corrupt JSON, an unknown
    /// format version, or an oversize file all yield
    /// nil (the app starts with no restored jobs and
    /// the next save replaces the file — never a crash,
    /// never a launch blocker). Individually invalid
    /// entries are dropped, valid siblings kept.
    public static func decode(
        _ data: Data
    ) -> PersistedJobsFile? {
        guard data.count <= maxFileBytes else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(
            PersistedJobsFile.self, from: data
        ), file.version == currentVersion else {
            return nil
        }
        return capped(sanitized(file))
    }

    /// Keeps the `maxJobs` newest jobs across both
    /// lists (by `createdAt`), preserving each list's
    /// existing relative order.
    public static func capped(
        _ file: PersistedJobsFile
    ) -> PersistedJobsFile {
        let total = file.media.count + file.torrents.count
        guard total > maxJobs else { return file }
        // Rank every job newest-first; ties keep list
        // order via the sequence number.
        var ranked: [(date: Date, seq: Int, isMedia: Bool,
                      index: Int)] = []
        for (index, job) in file.media.enumerated() {
            ranked.append((job.createdAt, index, true, index))
        }
        for (index, job) in file.torrents.enumerated() {
            ranked.append((
                job.createdAt,
                file.media.count + index, false, index
            ))
        }
        ranked.sort {
            $0.date != $1.date
                ? $0.date > $1.date : $0.seq < $1.seq
        }
        var keepMedia: Set<Int> = []
        var keepTorrents: Set<Int> = []
        for entry in ranked.prefix(maxJobs) {
            if entry.isMedia {
                keepMedia.insert(entry.index)
            } else {
                keepTorrents.insert(entry.index)
            }
        }
        return PersistedJobsFile(
            version: file.version,
            media: file.media.enumerated()
                .filter { keepMedia.contains($0.offset) }
                .map(\.element),
            torrents: file.torrents.enumerated()
                .filter { keepTorrents.contains($0.offset) }
                .map(\.element)
        )
    }

    /// Drops entries that cannot be re-run or shown
    /// safely and truncates over-long display fields.
    /// Destination must be an absolute path (a relative
    /// one would resolve against whatever cwd the app
    /// happens to have — never guess).
    static func sanitized(
        _ file: PersistedJobsFile
    ) -> PersistedJobsFile {
        let media = file.media.compactMap {
            job -> PersistedMediaJob? in
            guard isUsable(
                value: job.urlString,
                destinationPath: job.destinationPath
            ) else { return nil }
            var job = job
            job.title = truncated(
                job.title, to: maxTitleLength
            )
            job.errorMessage = job.errorMessage.map {
                truncated($0, to: maxErrorLength)
            }
            return job
        }
        let torrents = file.torrents.compactMap {
            job -> PersistedTorrentJob? in
            guard ["magnet", "torrentFile",
                   "remoteTorrentFile"]
                .contains(job.sourceKind),
                isUsable(
                    value: job.sourceValue,
                    destinationPath: job.destinationPath
                )
            else { return nil }
            var job = job
            job.title = truncated(
                job.title, to: maxTitleLength
            )
            job.errorMessage = job.errorMessage.map {
                truncated($0, to: maxErrorLength)
            }
            if let indices = job.selectedFileIndices {
                let cleaned = Array(Set(
                    indices.filter { $0 > 0 }
                )).sorted()
                job.selectedFileIndices =
                    cleaned.isEmpty ? nil : cleaned
            }
            return job
        }
        return PersistedJobsFile(
            version: file.version,
            media: media, torrents: torrents
        )
    }

    private static func isUsable(
        value: String, destinationPath: String
    ) -> Bool {
        !value.isEmpty
            && value.utf8.count <= maxURLLength
            && destinationPath.hasPrefix("/")
            && !value.unicodeScalars.contains {
                $0.value < 0x20 || $0.value == 0x7F
            }
    }

    private static func truncated(
        _ text: String, to limit: Int
    ) -> String {
        text.count <= limit
            ? text : String(text.prefix(limit))
    }
}

// MARK: - Bandwidth schedule (Phase 24)

/// "Cap speed between these hours" (e.g. overnight on
/// a metered connection). Hours are local wall-clock
/// hours 0...23; the window is [start, end) and may
/// wrap midnight (22 -> 6). Start == end is an empty
/// window (never active), not "all day" — an all-day
/// cap is what the plain speed limit already is.
///
/// The schedule can only TIGHTEN the global speed
/// limit, never loosen it: the effective cap is the
/// lower of the two. Turning the schedule on can
/// therefore never surprise the user with more
/// bandwidth than their standing limit allows.
public struct BandwidthSchedule: Codable, Sendable,
    Equatable
{
    public var enabled: Bool
    public var startHour: Int
    public var endHour: Int
    /// `SpeedLimit.rawValue`; `.off` means no cap.
    public var capRawValue: Int

    public init(
        enabled: Bool = false,
        startHour: Int = 22,
        endHour: Int = 6,
        cap: SpeedLimit = .kb512
    ) {
        self.enabled = enabled
        self.startHour = Self.clampedHour(startHour)
        self.endHour = Self.clampedHour(endHour)
        self.capRawValue = cap.rawValue
    }

    public var cap: SpeedLimit {
        SpeedLimit.fromPersisted(capRawValue)
    }

    static func clampedHour(_ hour: Int) -> Int {
        min(max(hour, 0), 23)
    }

    /// True when the schedule cap applies at `hour`
    /// (normalized into 0...23, so callers may pass a
    /// raw calendar component unchecked).
    public func isCapActive(hour: Int) -> Bool {
        guard enabled, cap != .off,
              startHour != endHour
        else { return false }
        let hour = ((hour % 24) + 24) % 24
        if startHour < endHour {
            return hour >= startHour && hour < endHour
        }
        // Overnight window, e.g. 22 -> 6.
        return hour >= startHour || hour < endHour
    }

    /// Effective bytes/second cap at `hour` given the
    /// standing global limit: the lower of the two
    /// when the schedule is active, else the global
    /// limit unchanged. Nil = unlimited.
    public func effectiveLimitBytesPerSecond(
        hour: Int, base: SpeedLimit
    ) -> Int? {
        guard isCapActive(hour: hour),
              let scheduleCap = cap.bytesPerSecond
        else { return base.bytesPerSecond }
        guard let baseCap = base.bytesPerSecond else {
            return scheduleCap
        }
        return min(baseCap, scheduleCap)
    }
}

// MARK: - External tool version floors (Phase 24)

/// One stale-tool warning for the banner/Settings.
/// Advisory only: Fluxora never auto-updates tools and
/// never blocks a download for an old version — the
/// engines' own gates (e.g. yt-dlp fast-mode version
/// check) still decide what actually runs.
public struct ToolVersionWarning: Sendable, Equatable,
    Identifiable
{
    /// Display name, e.g. "yt-dlp".
    public var toolName: String
    /// Version parsed from the tool's banner.
    public var foundVersion: String
    /// Advisory floor, e.g. "2024.01.01".
    public var floorVersion: String
    /// Homebrew formula, e.g. "yt-dlp" / "aria2".
    public var brewFormula: String

    public var id: String { toolName }

    public var message: String {
        "\(toolName) \(foundVersion) is older than "
            + "\(floorVersion). Downloads may fail on "
            + "newer sites; consider updating."
    }

    public var upgradeCommand: String {
        "brew upgrade \(brewFormula)"
    }

    public init(
        toolName: String,
        foundVersion: String,
        floorVersion: String,
        brewFormula: String
    ) {
        self.toolName = toolName
        self.foundVersion = foundVersion
        self.floorVersion = floorVersion
        self.brewFormula = brewFormula
    }
}

/// Version parsing/comparison for `yt-dlp --version`
/// ("2026.12.12"), `aria2c --version` ("aria2 version
/// 1.37.0"), and `ffmpeg --version` ("ffmpeg version
/// 7.1.1 Copyright …"). Floors are deliberately
/// conservative stale-tool nudges, not feature
/// requirements: roughly "older than this is likely
/// to break against current sites/tools".
public enum ToolVersionCheck {
    public static let ytDlpFloor = "2024.01.01"
    public static let aria2Floor = "1.36.0"
    public static let ffmpegFloor = "6.0"

    /// Warnings for whichever banners were probed.
    /// A nil banner (tool missing or probe failed)
    /// produces NO warning: absence already has its
    /// own install UI, and a failed probe must not
    /// cry wolf. An unparseable banner likewise.
    public static func warnings(
        ytDlpBanner: String?,
        aria2Banner: String?,
        ffmpegBanner: String?
    ) -> [ToolVersionWarning] {
        var warnings: [ToolVersionWarning] = []
        if let warning = warning(
            banner: ytDlpBanner, toolName: "yt-dlp",
            floor: ytDlpFloor, brewFormula: "yt-dlp"
        ) { warnings.append(warning) }
        if let warning = warning(
            banner: aria2Banner, toolName: "aria2c",
            floor: aria2Floor, brewFormula: "aria2"
        ) { warnings.append(warning) }
        if let warning = warning(
            banner: ffmpegBanner, toolName: "ffmpeg",
            floor: ffmpegFloor, brewFormula: "ffmpeg"
        ) { warnings.append(warning) }
        return warnings
    }

    static func warning(
        banner: String?,
        toolName: String,
        floor: String,
        brewFormula: String
    ) -> ToolVersionWarning? {
        guard let banner,
              let found = parseVersion(from: banner),
              isBelow(found, floor: floor)
        else { return nil }
        return ToolVersionWarning(
            toolName: toolName,
            foundVersion: found
                .map(String.init).joined(separator: "."),
            floorVersion: floor,
            brewFormula: brewFormula
        )
    }

    /// First dotted-numeric version in a banner, as
    /// numeric components. Handles a leading "n"
    /// (ffmpeg git builds, "n7.1") and a trailing
    /// pre-release suffix ("1.37.0-rc1" -> [1, 37, 0];
    /// a release candidate of the floor version still
    /// counts as below it only via components, which
    /// is the conservative direction). A bare integer
    /// with no dot is not a version here (avoids
    /// matching years/counts in banner prose) — except
    /// that every real banner for these three tools
    /// is dotted.
    public static func parseVersion(
        from banner: String
    ) -> [Int]? {
        for token in banner.split(
            whereSeparator: { $0.isWhitespace }
        ) {
            var candidate = String(token)
            // Strip surrounding punctuation/brackets.
            while let first = candidate.first,
                  !first.isNumber, first != "n",
                  first != "v" {
                candidate.removeFirst()
            }
            if candidate.hasPrefix("n")
                || candidate.hasPrefix("v") {
                candidate.removeFirst()
            }
            // Drop a pre-release/build suffix.
            if let cut = candidate.firstIndex(
                where: { $0 == "-" || $0 == "+" }
            ) {
                candidate = String(candidate[..<cut])
            }
            while let last = candidate.last,
                  !last.isNumber {
                candidate.removeLast()
            }
            guard candidate.contains(".") else {
                continue
            }
            let parts = candidate.split(separator: ".")
            guard parts.count >= 2,
                  parts.allSatisfy({
                      !$0.isEmpty
                          && $0.allSatisfy(\.isNumber)
                  })
            else { continue }
            let components = parts.compactMap {
                Int($0)
            }
            guard components.count == parts.count else {
                continue
            }
            return components
        }
        return nil
    }

    /// Component-wise compare; missing components are
    /// zero ("6.0" == "6.0.0", "1.36" is not below
    /// "1.36.0").
    public static func isBelow(
        _ version: [Int], floor: String
    ) -> Bool {
        guard let floorComponents = parseVersion(
            from: floor
        ) else { return false }
        let count = max(
            version.count, floorComponents.count
        )
        for index in 0..<count {
            let found = index < version.count
                ? version[index] : 0
            let required = index < floorComponents.count
                ? floorComponents[index] : 0
            if found != required {
                return found < required
            }
        }
        return false
    }

    /// Convenience: is this banner's version below
    /// `floor`? Nil when the banner has no parseable
    /// version (unknown — caller stays quiet).
    public static func isBelowFloor(
        banner: String, floor: String
    ) -> Bool? {
        guard let version = parseVersion(from: banner)
        else { return nil }
        return isBelow(version, floor: floor)
    }
}
