import Foundation

/// Events from a torrent download, parsed from aria2c output
/// (Phase 11). `finished`/`failed`/`cancelled` are terminal
/// and are synthesized by `TorrentDownloader`, not the line
/// parser.
public enum TorrentEvent: Sendable, Equatable {
    /// `[#2089b0 1.2GiB/3.4GiB(35%) CN:12 SD:3 DL:5.2MiB
    /// UL:10KiB ETA:7m30s]` — aria2's own formatted strings.
    /// `percent` is nil while magnet metadata is still being
    /// fetched (total unknown, shown as `0B/0B`).
    case progress(
        percent: Double?,
        downloaded: String?,
        total: String?,
        peers: Int?,
        seeds: Int?,
        downloadSpeed: String?,
        uploadSpeed: String?,
        eta: String?
    )
    /// `FILE: <path>` from a progress summary — a file in the
    /// torrent (the root path for single-file torrents).
    case file(path: String)
    /// `[NOTICE] Download complete: <path>`. With seeding
    /// enabled the process keeps running after this; the
    /// terminal event is still `finished` at process exit.
    case downloadComplete(path: String)
    /// An aria2 error line (`[ERROR] …`, `Download aborted…`,
    /// `Exception: …`).
    case error(message: String)
    /// Process exited 0. `filePath` is the last known output
    /// path (complete/FILE line), when seen.
    case finished(filePath: String?)
    /// Process failed; message is the last error line or the
    /// tail of stderr.
    case failed(message: String)
    /// Cancelled by the user (process terminated). aria2's
    /// `.aria2` control file remains, so re-adding resumes.
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .finished, .failed, .cancelled: return true
        default: return false
        }
    }
}

/// Pure parser for aria2c stdout lines (unit-tested).
/// Unknown lines return nil and are ignored by callers, so
/// aria2 version differences degrade to coarser progress,
/// never to a false success (terminal state comes from the
/// process exit code).
public enum TorrentProgressParser {
    public static func parse(line: String) -> TorrentEvent? {
        let trimmed = line.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmed.isEmpty else { return nil }

        // Notice/error lines may carry a timestamp prefix:
        // "2026-12-18 17:00:00.000+05:30 [NOTICE] …".
        // Phase 23 (stdout path spoofing): reported paths
        // are untrusted text (torrent file names are
        // attacker-controlled); a path with control/bidi
        // characters or absurd length is rejected whole
        // (nil). Containment inside the destination
        // folder is checked by the app with
        // PathContainment. Downloading is unaffected.
        if let range = trimmed.range(of: "Download complete: ") {
            let path = trimmed[range.upperBound...]
                .trimmingCharacters(in: .whitespaces)
            if isAcceptableReportedPath(path) {
                return .downloadComplete(path: path)
            }
            return nil
        }
        if trimmed.hasPrefix("FILE:") {
            let path = trimmed.dropFirst("FILE:".count)
                .trimmingCharacters(in: .whitespaces)
            // Magnet metadata pseudo-file, not a real name.
            if path.contains("[METADATA]") { return nil }
            return isAcceptableReportedPath(path)
                ? .file(path: path) : nil
        }
        if trimmed.contains("[ERROR]")
            || trimmed.contains("Download aborted")
            || trimmed.hasPrefix("Exception:") {
            return .error(
                message: sanitizedMessage(trimmed)
            )
        }
        if trimmed.hasPrefix("[#") {
            return parseProgress(trimmed)
        }
        return nil
    }

    /// Longest reported path accepted (Phase 23).
    static let maxReportedPathCharacters = 4_096

    /// Whether a path reported on stdout may be trusted
    /// as a file path (Phase 23, pure/unit-tested):
    /// non-empty, bounded, no control characters
    /// (C0/C1/DEL) and no bidi controls
    /// (U+202A–202E, U+2066–2069). Mirrors FluxoraMedia's
    /// `MediaProgressParser.isAcceptableReportedPath`.
    static func isAcceptableReportedPath(
        _ path: String
    ) -> Bool {
        guard !path.isEmpty,
              path.count <= maxReportedPathCharacters
        else { return false }
        return !path.unicodeScalars.contains { scalar in
            scalar.value < 0x20
                || (scalar.value >= 0x7F && scalar.value <= 0x9F)
                || (scalar.value >= 0x202A && scalar.value <= 0x202E)
                || (scalar.value >= 0x2066 && scalar.value <= 0x2069)
        }
    }

    /// Error text with control/bidi characters removed
    /// (Phase 23), kept for diagnosis.
    static func sanitizedMessage(_ message: String) -> String {
        String(String.UnicodeScalarView(
            message.unicodeScalars.filter { scalar in
                scalar.value >= 0x20
                    && !(scalar.value >= 0x7F && scalar.value <= 0x9F)
                    && !(scalar.value >= 0x202A && scalar.value <= 0x202E)
                    && !(scalar.value >= 0x2066 && scalar.value <= 0x2069)
            }
        ))
    }

    /// Parses `[#gid downloaded/total(percent%) CN:n SD:n
    /// DL:speed UL:speed ETA:time]`. Any field may be absent
    /// (no ETA while seeding or fetching metadata).
    private static func parseProgress(
        _ line: String
    ) -> TorrentEvent? {
        let inner = line
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let tokens = inner.split(
            whereSeparator: { $0.isWhitespace }
        ).map(String.init)
        guard tokens.count >= 2, tokens[0].hasPrefix("#")
        else { return nil }

        var downloaded: String?
        var total: String?
        var percent: Double?
        // Second token: "1.2GiB/3.4GiB(35%)" or "0B/0B".
        let sizes = tokens[1]
        if let slash = sizes.firstIndex(of: "/") {
            downloaded = String(sizes[..<slash])
            var rest = String(sizes[sizes.index(after: slash)...])
            if let open = rest.firstIndex(of: "(") {
                let percentText = rest[rest.index(after: open)...]
                    .trimmingCharacters(
                        in: CharacterSet(charactersIn: "%)")
                    )
                percent = Double(percentText)
                rest = String(rest[..<open])
            }
            total = rest
            // Metadata phase: aria2 reports 0B/0B before the
            // torrent's size is known — not a real 0%.
            if total == "0B" {
                total = nil
                downloaded = nil
                percent = nil
            }
        }

        func value(after prefix: String) -> String? {
            for token in tokens where token.hasPrefix(prefix) {
                let value = String(token.dropFirst(prefix.count))
                return value.isEmpty ? nil : value
            }
            return nil
        }
        func speed(_ raw: String?) -> String? {
            guard let raw, raw != "0B" else { return nil }
            return raw + "/s"
        }
        return .progress(
            percent: percent.map { min(max($0, 0), 100) },
            downloaded: downloaded,
            total: total,
            peers: value(after: "CN:").flatMap(Int.init),
            seeds: value(after: "SD:").flatMap(Int.init),
            downloadSpeed: speed(value(after: "DL:")),
            uploadSpeed: speed(value(after: "UL:")),
            eta: value(after: "ETA:")
        )
    }
}
