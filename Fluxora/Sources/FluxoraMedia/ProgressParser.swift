import Foundation

/// Events from a media download, parsed from yt-dlp output
/// (Phase 9). `finished`/`failed`/`cancelled` are terminal and
/// are synthesized by `MediaDownloader`, not the line parser.
public enum MediaEvent: Sendable, Equatable {
    /// `[download] 42.3% of 10.00MiB at 1.23MiB/s ETA 00:05`,
    /// or an aria2 summary line when aria2c is the external
    /// downloader (Phase 20). Size/speed/ETA are the tool's
    /// own formatted strings.
    case progress(
        percent: Double,
        total: String?,
        speed: String?,
        eta: String?
    )
    /// `[download] Destination: <path>` — a stream file started.
    case destination(path: String)
    /// `[Merger] Merging formats into "<path>"`.
    case merging(path: String)
    /// `[ExtractAudio] Destination: <path>`.
    case extractingAudio(path: String)
    /// File was already fully downloaded; nothing to do.
    case alreadyDownloaded(path: String?)
    /// An `ERROR: ...` line from yt-dlp.
    case error(message: String)
    /// Process exited 0. `filePath` is the last known output
    /// path (merger/extraction/destination), when seen.
    case finished(filePath: String?)
    /// Process failed; message is the last ERROR line or the
    /// tail of stderr.
    case failed(message: String)
    /// Cancelled by the user (process terminated).
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .finished, .failed, .cancelled: return true
        default: return false
        }
    }
}

/// Pure parser for yt-dlp stdout lines (unit-tested), plus
/// the aria2c lines yt-dlp passes through when aria2c is the
/// external downloader (Phase 20). Unknown lines return nil
/// and are ignored by callers.
public enum MediaProgressParser {
    public static func parse(line: String) -> MediaEvent? {
        // aria2 redraws its progress line with carriage
        // returns; a chunk split only on "\n" can therefore
        // hold several updates. Keep the newest segment.
        let segment = line.split(
            separator: "\r", omittingEmptySubsequences: true
        ).last.map(String.init) ?? line
        let trimmed = segment.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("ERROR:") {
            let message = trimmed.dropFirst("ERROR:".count)
                .trimmingCharacters(in: .whitespaces)
            return .error(
                message: sanitizedMessage(message)
            )
        }
        // Phase 23 (stdout path spoofing): a reported path
        // is untrusted text — a crafted title/filename can
        // embed terminal escapes or bidi controls, and the
        // app later treats the path as the finished file.
        // Paths with control/bidi characters (or absurd
        // length) are rejected whole (nil); containment
        // inside the destination folder is checked by the
        // app with PathContainment. The download itself
        // is unaffected; only path tracking is lost.
        if let path = value(
            after: "[download] Destination: ", in: trimmed
        ) {
            return isAcceptableReportedPath(path)
                ? .destination(path: path) : nil
        }
        if let raw = value(
            after: "[Merger] Merging formats into ", in: trimmed
        ) {
            let path = unquote(raw)
            return isAcceptableReportedPath(path)
                ? .merging(path: path) : nil
        }
        if let path = value(
            after: "[ExtractAudio] Destination: ", in: trimmed
        ) {
            return isAcceptableReportedPath(path)
                ? .extractingAudio(path: path) : nil
        }
        if trimmed.hasSuffix("has already been downloaded") {
            var path: String?
            if trimmed.hasPrefix("[download] ") {
                let rest = trimmed.dropFirst("[download] ".count)
                let suffix = " has already been downloaded"
                if rest.hasSuffix(suffix) {
                    path = String(rest.dropLast(suffix.count))
                }
            }
            if let path, !isAcceptableReportedPath(path) {
                return nil
            }
            return .alreadyDownloaded(path: path)
        }
        if trimmed.hasPrefix("[download]"),
           let progress = parseProgress(trimmed) {
            return progress
        }
        // aria2c external-downloader output (Phase 20).
        if trimmed.hasPrefix("FILE:") {
            var path = trimmed.dropFirst("FILE:".count)
                .trimmingCharacters(in: .whitespaces)
            // yt-dlp has aria2 write the `.part` file and
            // renames it on completion; report the final
            // name so `finished(filePath:)` stays correct
            // for single-format downloads with no merger.
            if path.hasSuffix(".part") {
                path = String(path.dropLast(".part".count))
            }
            return isAcceptableReportedPath(path)
                ? .destination(path: path) : nil
        }
        if trimmed.hasPrefix("[#") {
            return parseAria2Progress(trimmed)
        }
        return nil
    }

    /// Longest reported path accepted (Phase 23). Real
    /// destination paths are far below this.
    static let maxReportedPathCharacters = 4_096

    /// Whether a path reported on stdout may be trusted
    /// as a file path (Phase 23, pure/unit-tested):
    /// non-empty, bounded, and free of control characters
    /// (C0/C1/DEL, incl. ESC and tab) and bidi controls
    /// (U+202A–202E, U+2066–2069) that could spoof the
    /// displayed name. A filename genuinely containing a
    /// tab loses path tracking, nothing more.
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
    /// (Phase 23): the message is kept for diagnosis, but
    /// cannot carry terminal escapes into the UI/logs.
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

    /// Parses an aria2 summary line, e.g.
    /// `[#abc123 10MiB/100MiB(10%) CN:8 DL:5MiB ETA:18s]`.
    /// `DL:` is a per-second rate with or without a `/s`
    /// suffix depending on aria2 version; it is normalized
    /// to `…/s` to match yt-dlp's own speed strings. Lines
    /// without a `(nn%)` (total not yet known) return nil
    /// rather than a fabricated 0%.
    private static func parseAria2Progress(
        _ line: String
    ) -> MediaEvent? {
        let inner = line.trimmingCharacters(
            in: CharacterSet(charactersIn: "[]")
        )
        let tokens = inner.split(
            whereSeparator: { $0.isWhitespace }
        ).map(String.init)
        guard tokens.count >= 2, tokens[0].hasPrefix("#")
        else { return nil }

        // Second token: "10MiB/100MiB(10%)".
        let sizes = tokens[1]
        guard let slash = sizes.firstIndex(of: "/")
        else { return nil }
        var rest = String(sizes[sizes.index(after: slash)...])
        guard let open = rest.firstIndex(of: "(")
        else { return nil }
        let percentText = rest[rest.index(after: open)...]
            .trimmingCharacters(
                in: CharacterSet(charactersIn: "%)")
            )
        guard let percent = Double(percentText)
        else { return nil }
        rest = String(rest[..<open])
        let total = (rest.isEmpty || rest == "0B")
            ? nil : rest

        func value(after prefix: String) -> String? {
            for token in tokens where token.hasPrefix(prefix) {
                let value = String(token.dropFirst(prefix.count))
                return value.isEmpty ? nil : value
            }
            return nil
        }
        var speed = value(after: "DL:")
        if let raw = speed {
            if raw == "0B" || raw == "0B/s" {
                speed = nil
            } else if !raw.hasSuffix("/s") {
                speed = raw + "/s"
            }
        }
        return .progress(
            percent: min(max(percent, 0), 100),
            total: total,
            speed: speed,
            eta: value(after: "ETA:")
        )
    }

    private static func value(
        after prefix: String,
        in line: String
    ) -> String? {
        guard line.hasPrefix(prefix) else { return nil }
        let rest = line.dropFirst(prefix.count)
            .trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    private static func unquote(_ text: String) -> String {
        if text.count >= 2, text.hasPrefix("\""),
           text.hasSuffix("\"") {
            return String(text.dropFirst().dropLast())
        }
        return text
    }

    /// Parses `[download]  42.3% of ~10.00MiB at 1.23MiB/s
    /// ETA 00:05` and variants (`of` size may be `~`-prefixed,
    /// speed/ETA may be `Unknown`, fragment suffixes ignored).
    private static func parseProgress(
        _ line: String
    ) -> MediaEvent? {
        guard let percentRange = line.range(of: "%") else {
            return nil
        }
        // Number immediately before '%'.
        let before = line[..<percentRange.lowerBound]
        let numberText = before.split(
            whereSeparator: { $0.isWhitespace }
        ).last.map(String.init)
        guard let numberText,
              let percent = Double(numberText)
        else { return nil }

        let tokens = line.split(
            whereSeparator: { $0.isWhitespace }
        ).map(String.init)
        func token(after keyword: String) -> String? {
            guard let index = tokens.firstIndex(of: keyword),
                  index + 1 < tokens.count
            else { return nil }
            return tokens[index + 1]
        }
        var total = token(after: "of")
        if let value = total, value.hasPrefix("~") {
            total = String(value.dropFirst())
        }
        var speed = token(after: "at")
        if speed == "Unknown" { speed = nil }
        var eta = token(after: "ETA")
        if eta == "Unknown" { eta = nil }
        return .progress(
            percent: min(max(percent, 0), 100),
            total: total,
            speed: speed,
            eta: eta
        )
    }
}
