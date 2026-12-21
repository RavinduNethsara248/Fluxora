import Foundation

/// One torrent download request (Phase 11): a user-supplied
/// magnet link or `.torrent` file, where to save it, and how
/// long to seed afterwards. The actual peer protocol work is
/// done by the external `aria2c` tool; Fluxora only builds
/// its argument list and reports progress.
public struct TorrentRequest: Sendable {
    public var source: TorrentSource
    public var destinationDirectory: URL
    /// Minutes to keep seeding (uploading) after the download
    /// completes. Default 0 = do not seed: aria2c exits as
    /// soon as the download finishes. Seeding is opt-in
    /// because it uses upload bandwidth/data and keeps the
    /// user's IP visible to peers (see Docs/TORRENTS.md).
    public var seedMinutes: Int
    /// Global speed limit (Phase 12), bytes/second.
    /// nil = unlimited. Download only; seeding stays
    /// governed by seedMinutes (off by default).
    public var speedLimitBytesPerSecond: Int?
    /// Files to download, by aria2's 1-based file index
    /// (Phase 15, from `--show-files`). nil = all files
    /// (the default, and what batch add uses). A non-nil
    /// list is normalized in init: positive indices only,
    /// de-duplicated, sorted ascending. An empty list is
    /// kept empty (callers must not start a download with
    /// nothing selected); argument building then omits
    /// `--select-file`, exactly as for nil.
    public var selectedFileIndices: [Int]?

    public init(
        source: TorrentSource,
        destinationDirectory: URL,
        seedMinutes: Int = 0,
        speedLimitBytesPerSecond: Int? = nil,
        selectedFileIndices: [Int]? = nil
    ) {
        self.source = source
        self.destinationDirectory = destinationDirectory
        self.seedMinutes = max(seedMinutes, 0)
        self.speedLimitBytesPerSecond =
            speedLimitBytesPerSecond.flatMap {
                $0 > 0 ? $0 : nil
            }
        self.selectedFileIndices = selectedFileIndices.map {
            Array(Set($0.filter { $0 > 0 })).sorted()
        }
    }
}

/// Pure aria2c argument construction (unit-tested).
public enum TorrentArguments {
    /// Peer discovery: DHT, local peer discovery and peer
    /// exchange, plus well-known public trackers. Phase 22
    /// (M1): these are added ONLY for a hash-only magnet
    /// (no `tr=` of its own, e.g. built from a cache-page
    /// link), which otherwise sits at 0 peers for a long
    /// time. A magnet with its own trackers, a `.torrent`
    /// file, and a remote `.torrent` link get no added
    /// trackers and discovery explicitly disabled (below),
    /// so a private torrent is never announced to public
    /// trackers/DHT. Trackers only introduce peers; they
    /// do not host content.
    static let peerDiscoveryArguments: [String] = [
        "--enable-dht=true",
        "--enable-peer-exchange=true",
        "--bt-enable-lpd=true",
        "--bt-tracker="
            + "udp://tracker.opentrackr.org:1337/announce,"
            + "udp://open.tracker.cl:1337/announce,"
            + "udp://tracker.openbittorrent.com:6969/announce,"
            + "udp://exodus.desync.com:6969/announce,"
            + "udp://tracker.torrent.eu.org:451/announce,"
            + "udp://open.stealth.si:80/announce",
    ]

    /// Explicit discovery-off flags for every non-hash-only
    /// source (Phase 22, M1). Merely omitting the enable
    /// flags would not suffice: aria2 defaults DHT and peer
    /// exchange to on.
    static let disabledDiscoveryArguments: [String] = [
        "--enable-dht=false",
        "--enable-peer-exchange=false",
        "--bt-enable-lpd=false",
    ]

    /// Discovery arguments for a source (pure/unit-tested):
    /// public trackers + DHT/PEX/LPD only for a hash-only
    /// magnet; explicit off, and no `--bt-tracker`, for
    /// magnets with `tr=`, `.torrent` files, and remote
    /// `.torrent` links.
    public static func discoveryArguments(
        for source: TorrentSource
    ) -> [String] {
        if case .magnet(let link) = source, link.isHashOnly {
            return peerDiscoveryArguments
        }
        return disabledDiscoveryArguments
    }

    /// Same gate for the metadata-only fetch, which holds
    /// a `MagnetLink` rather than a full source.
    static func discoveryArguments(
        forMagnet link: MagnetLink
    ) -> [String] {
        link.isHashOnly
            ? peerDiscoveryArguments
            : disabledDiscoveryArguments
    }

    public static func build(
        request: TorrentRequest
    ) -> [String] {
        var arguments: [String] = [
            // Predictable behavior regardless of any user
            // ~/.aria2/aria2.conf (mirrors yt-dlp
            // --ignore-config in the media engine).
            "--no-conf=true",
            "--dir=\(request.destinationDirectory.path)",
            // Resume partial downloads on re-add. For torrents
            // aria2 also keeps a `.aria2` control file next to
            // the data, which is what makes resume exact.
            "--continue=true",
            // Don't preallocate the full file size up front
            // (sparse allocation; kinder to nearly-full disks).
            "--file-allocation=none",
            // One progress summary per second for parsing;
            // no ANSI colors in piped output.
            "--summary-interval=1",
            // The summary lines are the parseable progress;
            // the interactive readout would only add
            // carriage-return spam to the pipe.
            "--show-console-readout=false",
            "--enable-color=false",
            "--console-log-level=notice",
            "--bt-max-peers=50",
            // A downloaded .torrent file (remote source)
            // is followed into the torrent it describes.
            "--follow-torrent=true",
            // Phase 23: never follow a metalink into
            // further downloads the user did not ask for,
            // and never drop a saved-metadata
            // `<infohash>.torrent` into the destination
            // folder (the metadata-fetch flow in
            // TorrentFileList is the one place saving
            // metadata is explicitly wanted).
            "--follow-metalink=false",
            "--bt-save-metadata=false",
            // Phase 34: never overwrite, explicitly.
            // aria2's defaults already refuse an
            // untracked existing file, but defaults are
            // not a contract (and --no-conf only covers
            // the config file): pin both flags.
            // --auto-file-renaming=false is deliberate:
            // renaming to "name.1.ext" would silently
            // duplicate a completed download, break the
            // name the .aria2 control file resumes
            // against, and leave the user guessing which
            // copy is which. Refusing (exit 13, mapped
            // to a friendly message by
            // TorrentFailureMessage) is the honest
            // outcome; resume of a tracked partial via
            // its control file is unaffected.
            "--allow-overwrite=false",
            "--auto-file-renaming=false",
        ]
        arguments += discoveryArguments(for: request.source)
        if let limit = request.speedLimitBytesPerSecond {
            arguments.append(
                "--max-download-limit=\(limit)"
            )
        }
        if let selected = request.selectedFileIndices,
           !selected.isEmpty {
            // Phase 15 file picker: download only these
            // 1-based indices (from --show-files). Note
            // aria2 may still fetch pieces shared with
            // neighbouring unselected files; that is by
            // design in aria2, not a bug. nil/empty means
            // all files, so the option is omitted.
            arguments.append(
                "--select-file="
                    + selected.map(String.init)
                        .joined(separator: ",")
            )
        }
        if request.seedMinutes > 0 {
            // Seed for the requested time; ratio 0.0 means
            // "no ratio limit", so time alone governs.
            arguments += [
                "--seed-time=\(request.seedMinutes)",
                "--seed-ratio=0.0",
            ]
        } else {
            // --seed-time=0 disables seeding: exit on complete.
            arguments.append("--seed-time=0")
        }
        // Magnet URI verbatim, or absolute .torrent path.
        // Neither can be mistaken for an option (magnet links
        // start with "magnet:", paths are absolute).
        arguments.append(request.source.aria2Argument)
        return arguments
    }
}

/// Phase 34: user-facing failure text for an aria2c
/// exit, pure and unit-tested. `TorrentDownloader`'s
/// stream state delegates here (see NOTES-E hunk);
/// exit 13 is checked FIRST because aria2 also emits
/// an ERROR line for it, and the raw line ("...File
/// already exists...") does not tell the user what
/// Fluxora did or what to do next.
public enum TorrentFailureMessage {
    public static func message(
        exitCode: Int32,
        lastError: String?,
        stderrTail: String
    ) -> String {
        // aria2 exit 13: file already existed. With
        // --allow-overwrite=false +
        // --auto-file-renaming=false (Phase 34) this
        // is the designed refusal for a completed file
        // already in the destination, not a failure
        // of the torrent itself.
        if exitCode == 13 {
            return "A file with that name already "
                + "exists in the destination folder, "
                + "so nothing was downloaded and the "
                + "existing file was left unchanged. "
                + "Move or rename it, or choose a "
                + "different folder, then add the "
                + "torrent again."
        }
        if let lastError { return lastError }
        let tail = stderrTail
            .split(whereSeparator: { $0.isNewline })
            .map(String.init)
            .filter { !$0.isEmpty }
            .suffix(3)
            .joined(separator: "\n")
        if !tail.isEmpty { return tail }
        return "aria2c exited with code \(exitCode). "
            + "The torrent may have no reachable peers; "
            + "re-adding it resumes from the partial data."
    }
}
