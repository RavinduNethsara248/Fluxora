import Foundation

/// What to fetch from a media page (Phase 9). The actual
/// extraction/downloading is done by the external `yt-dlp`
/// tool; Fluxora only builds its argument list and reports
/// progress. No DRM circumvention, no site-specific hacks —
/// yt-dlp defaults only, for URLs the user provides.
public enum MediaFormat: String, CaseIterable, Sendable {
    /// Best available video+audio, merged to MP4.
    case bestVideo
    /// Video capped at a maximum height, merged to MP4.
    /// yt-dlp picks the best stream at or below the cap,
    /// so a 480p-only source downloaded as "720p" stays
    /// 480p (never upscaled).
    case video2160
    case video1440
    case video1080
    case video720
    case video480
    case video360
    case video240
    case video144
    /// Audio only, extracted to MP3.
    case audioMP3
    /// Audio only, extracted to M4A.
    case audioM4A

    /// Maximum video height in pixels; nil = best/audio.
    public var maxHeight: Int? {
        switch self {
        case .video2160: return 2160
        case .video1440: return 1440
        case .video1080: return 1080
        case .video720: return 720
        case .video480: return 480
        case .video360: return 360
        case .video240: return 240
        case .video144: return 144
        case .bestVideo, .audioMP3, .audioM4A: return nil
        }
    }

    /// Format for a requested height cap, if supported.
    public static func video(
        maxHeight height: Int
    ) -> MediaFormat? {
        allCases.first { $0.maxHeight == height }
    }

    public var displayName: String {
        switch self {
        case .bestVideo: return "Best video (MP4)"
        case .audioMP3: return "Audio only (MP3)"
        case .audioM4A: return "Audio only (M4A)"
        default:
            return "Video up to \(maxHeight ?? 0)p (MP4)"
        }
    }

    public var shortName: String {
        switch self {
        case .bestVideo: return "Best"
        case .audioMP3: return "MP3"
        case .audioM4A: return "M4A"
        default: return "\(maxHeight ?? 0)p"
        }
    }

    public var isAudio: Bool {
        self == .audioMP3 || self == .audioM4A
    }

    /// Whether the format normally needs ffmpeg (merging
    /// separate video/audio streams, or audio extraction).
    /// Without ffmpeg yt-dlp may still fetch a single combined
    /// format for video; audio extraction will fail.
    public var needsFFmpeg: Bool { true }

    /// yt-dlp `-f` format selector.
    var formatSelector: String {
        switch self {
        case .bestVideo:
            return "bv*[ext=mp4]+ba[ext=m4a]/bv*+ba/b"
        case .video2160, .video1440, .video1080,
             .video720, .video480, .video360,
             .video240, .video144:
            let height = maxHeight ?? 720
            // BUG-07: every alternative stays under the
            // cap. No unrestricted `/b` fallback: a source
            // with nothing at or below the cap (including
            // unknown-height formats) fails instead of
            // silently exceeding the promised maximum.
            return "bv*[height<=\(height)][ext=mp4]"
                + "+ba[ext=m4a]/bv*[height<=\(height)]+ba"
                + "/b[height<=\(height)]"
        case .audioMP3:
            return "ba/b"
        case .audioM4A:
            return "ba[ext=m4a]/ba/b"
        }
    }
}

/// One media download request: a user-provided page URL, the
/// format to fetch, and where to save it.
public struct MediaRequest: Sendable {
    public var url: URL
    public var format: MediaFormat
    public var destinationDirectory: URL
    /// Download the whole playlist instead of a single item.
    public var playlist: Bool
    /// Global speed limit (Phase 12), bytes/second.
    /// nil = unlimited.
    public var speedLimitBytesPerSecond: Int?
    /// Fast download (Phase 20): parallel fragments, plus
    /// aria2c as yt-dlp's external downloader when it is
    /// installed. Default on. A speed limit disables the
    /// external downloader (see `MediaArguments.build`).
    public var fastDownload: Bool
    /// Optional per-file size cap (Phase 32), bytes.
    /// nil = no cap (previous behavior). When set it is
    /// passed as yt-dlp `--max-filesize`; a stream larger
    /// than the cap is skipped by yt-dlp, so callers that
    /// set this must treat "finished with no file" as a
    /// possible outcome. Playlist items are capped
    /// individually, not in aggregate.
    public var maxFileSizeBytes: Int64?
    /// Phase 32: false for bridge/extension-originated
    /// requests, where a website chose the URL: private/
    /// LAN/loopback hosts are then refused before yt-dlp
    /// runs (SSRF). Default true preserves the typed-link
    /// behavior (a local media server is legitimate).
    /// NOTE: yt-dlp redirects/extractors are not policed
    /// after launch; the bridge parser additionally
    /// rejects private media hosts up front.
    public var allowPrivateHost: Bool

    public init(
        url: URL,
        format: MediaFormat,
        destinationDirectory: URL,
        playlist: Bool = false,
        speedLimitBytesPerSecond: Int? = nil,
        fastDownload: Bool = true,
        maxFileSizeBytes: Int64? = nil,
        allowPrivateHost: Bool = true
    ) {
        self.url = url
        self.format = format
        self.destinationDirectory = destinationDirectory
        self.playlist = playlist
        self.speedLimitBytesPerSecond =
            speedLimitBytesPerSecond.flatMap {
                $0 > 0 ? $0 : nil
            }
        self.fastDownload = fastDownload
        self.maxFileSizeBytes =
            maxFileSizeBytes.flatMap { $0 > 0 ? $0 : nil }
        self.allowPrivateHost = allowPrivateHost
    }
}

extension MediaRequest {
    /// Phase 23: request-layer URL validation. Throws
    /// `MediaURLValidationError` for anything yt-dlp must
    /// never be handed (non-http(s) scheme, embedded
    /// credentials, missing host, control characters).
    /// `MediaDownloader` runs this before launching;
    /// direct `MediaArguments.build` callers should too.
    public func validate() throws {
        try MediaURLValidator.validate(
            url, allowPrivateHost: allowPrivateHost
        )
    }
}

/// Why a media URL was rejected before yt-dlp saw it
/// (Phase 23). Messages are shown to the user as-is.
public enum MediaURLValidationError: Error, Equatable,
    CustomStringConvertible
{
    /// Scheme other than http/https (file, ftp, magnet, …),
    /// or no scheme at all. Carries the scheme as written.
    case unsupportedScheme(String?)
    case missingHost
    /// `https://user:pass@host/…` — credentials in a pasted
    /// link would leak into logs/history and yt-dlp's own
    /// error output; Fluxora never needs them (no cookie/
    /// auth config is loaded either).
    case embeddedCredentials
    case controlCharacters
    /// Phase 32: private/LAN/loopback host on a request
    /// that forbids them (bridge-originated media).
    case privateHost

    public var description: String {
        switch self {
        case .unsupportedScheme(let scheme):
            if let scheme, !scheme.isEmpty {
                return "Media downloads need an http(s) "
                    + "link; \"\(scheme)\" links are not "
                    + "supported."
            }
            return "Media downloads need a full http(s) "
                + "link, including https://."
        case .missingHost:
            return "That link has no host name; paste the "
                + "full http(s) link."
        case .embeddedCredentials:
            return "That link contains a username or "
                + "password. Remove them and paste the "
                + "plain http(s) link."
        case .controlCharacters:
            return "That link contains hidden control "
                + "characters; paste it again as plain text."
        case .privateHost:
            return "That link points at a private or "
                + "local-network address, which media "
                + "links from the browser may not use."
        }
    }
}

/// Pure media URL policy (Phase 23, unit-tested): http(s)
/// only, a host present, no embedded credentials, no
/// control characters anywhere in the URL text. Private/
/// LAN hosts are allowed by default — the user typed the
/// link, and a local media server is a legitimate target;
/// yt-dlp follows its own redirects from there. Phase 32:
/// `allowPrivateHost: false` (bridge-originated media,
/// where a website chose the URL) refuses loopback/
/// private/link-local/reserved hosts, including hex/
/// integer/octal IP spellings, IPv4-mapped/NAT64/6to4/
/// Teredo embeddings, localhost and .local/.internal/
/// .home.arpa names, and raw non-ASCII (IDN) hosts.
/// Hostnames are classified as written only: a public
/// name resolving to a LAN address (DNS rebinding) and
/// yt-dlp's own redirect/extractor requests cannot be
/// pinned from here — residual risk, see NOTES-A.
public enum MediaURLValidator {
    public static func validate(
        _ url: URL, allowPrivateHost: Bool = true
    ) throws {
        if let error = validationError(
            for: url, allowPrivateHost: allowPrivateHost
        ) {
            throw error
        }
    }

    public static func isValid(
        _ url: URL, allowPrivateHost: Bool = true
    ) -> Bool {
        validationError(
            for: url, allowPrivateHost: allowPrivateHost
        ) == nil
    }

    public static func validationError(
        for url: URL, allowPrivateHost: Bool = true
    ) -> MediaURLValidationError? {
        // Control characters (incl. DEL and C1) can smuggle
        // terminal escapes / line breaks into logs and the
        // progress parser; a real pasted link never has
        // them unencoded.
        if url.absoluteString.unicodeScalars.contains(
            where: {
                $0.value < 0x20
                    || ($0.value >= 0x7F && $0.value <= 0x9F)
            }
        ) {
            return .controlCharacters
        }
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return .unsupportedScheme(url.scheme)
        }
        guard let host = url.host, !host.isEmpty else {
            return .missingHost
        }
        if url.user != nil || url.password != nil {
            return .embeddedCredentials
        }
        if !allowPrivateHost {
            // Phase 34 (E7): url.host IDNA-decodes
            // xn-- labels to Unicode, which
            // isPublicHost then rejects as non-ASCII:
            // a public punycode host was refused as
            // private. Classify the host as written
            // in the authority instead. A percent in
            // the raw host fails closed (encoded
            // hosts are never legitimate here).
            guard let raw = rawHost(in: url),
                  !raw.contains("%"),
                  MediaHostSafety.isPublicHost(raw)
            else { return .privateHost }
        }
        return nil
    }

    /// Host exactly as written in the URL authority
    /// (between "://" and the first "/?#", userinfo
    /// stripped at the last "@", brackets/port
    /// stripped), or nil when there is none. Unlike
    /// `url.host`, this does not IDNA-decode
    /// punycode labels.
    static func rawHost(in url: URL) -> String? {
        let text = url.absoluteString
        guard let schemeEnd = text.range(of: "://")
        else { return nil }
        var authority = text[schemeEnd.upperBound...]
        if let end = authority.firstIndex(where: {
            $0 == "/" || $0 == "?" || $0 == "#"
        }) { authority = authority[..<end] }
        if let at = authority.lastIndex(of: "@") {
            authority = authority[
                authority.index(after: at)...]
        }
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]")
            else { return nil }
            return String(authority[
                authority.index(after: authority.startIndex)
                    ..< close])
        }
        if let colon = authority.firstIndex(of: ":") {
            authority = authority[..<colon]
        }
        return authority.isEmpty ? nil : String(authority)
    }
}

/// Phase 32 host classification for the media SSRF gate.
/// Duplicated policy (independent targets): keep in sync
/// with FluxoraTorrent's `TorrentHostSafety` and
/// FluxoraDiscover's `DiscoverHostSafety`.
public enum MediaHostSafety {
    public static func isPublicHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
            .trimmingCharacters(in: .whitespaces)
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let percent = host.firstIndex(of: "%") {
            host = String(host[host.startIndex..<percent])
        }
        while host.hasSuffix(".") {
            host = String(host.dropLast())
        }
        guard !host.isEmpty,
              host.unicodeScalars.allSatisfy({ $0.isASCII })
        else { return false }
        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".local")
            || host.hasSuffix(".internal")
            || host.hasSuffix(".home.arpa") {
            return false
        }
        if let ipv4 = parseIPv4(host) {
            return isPublicIPv4(ipv4)
        }
        if host.contains(":") {
            return isPublicIPv6(host)
        }
        // inet_aton spellings (127.1, 0177.0.0.1,
        // 0x7f.0.0.1): all-numeric/hex labels that are
        // not a strict dotted quad fail closed.
        let labels = host.split(separator: ".")
        if !labels.isEmpty,
           labels.allSatisfy(isNumericLabel) {
            return false
        }
        return true
    }

    static func isNumericLabel(_ label: Substring) -> Bool {
        if label.hasPrefix("0x") {
            let digits = label.dropFirst(2)
            return !digits.isEmpty
                && digits.allSatisfy { $0.isHexDigit }
        }
        return !label.isEmpty
            && label.allSatisfy { $0.isNumber }
    }

    static func isPublicIPv4(
        _ octets: (UInt8, UInt8, UInt8, UInt8)
    ) -> Bool {
        let (a, b) = (octets.0, octets.1)
        if a == 127 || a == 10 || a == 0 || a >= 224 {
            return false
        }
        if a == 172, (16...31).contains(b) { return false }
        if a == 192, b == 168 { return false }
        if a == 100, (64...127).contains(b) { return false }
        if a == 169, b == 254 { return false }
        if a == 192, b == 0,
           octets.2 == 0 || octets.2 == 2 { return false }
        if a == 198, b == 51, octets.2 == 100 {
            return false
        }
        if a == 203, b == 0, octets.2 == 113 {
            return false
        }
        if a == 198, (18...19).contains(b) { return false }
        return true
    }

    private static func parseIPv4(
        _ host: String
    ) -> (UInt8, UInt8, UInt8, UInt8)? {
        if host.contains(".") {
            let parts = host.split(
                separator: ".", omittingEmptySubsequences: false
            )
            guard parts.count == 4 else { return nil }
            var octets: [UInt8] = []
            for part in parts {
                guard !part.isEmpty,
                      part.allSatisfy({ $0.isNumber }),
                      !(part.count > 1 && part.hasPrefix("0")),
                      let value = UInt16(part), value <= 255
                else { return nil }
                octets.append(UInt8(value))
            }
            return (octets[0], octets[1], octets[2], octets[3])
        }
        let value: UInt32?
        if host.hasPrefix("0x") {
            value = UInt32(host.dropFirst(2), radix: 16)
        } else if !host.isEmpty,
                  host.allSatisfy({ $0.isNumber }) {
            value = UInt32(host)
        } else {
            value = nil
        }
        guard let value else { return nil }
        return (
            UInt8((value >> 24) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8(value & 0xFF)
        )
    }

    private static func isPublicIPv6(_ host: String) -> Bool {
        if let lastColon = host.lastIndex(of: ":") {
            let tail = String(
                host[host.index(after: lastColon)...]
            )
            if tail.contains("."), let ipv4 = parseIPv4(tail) {
                let head = String(
                    host[host.startIndex..<lastColon]
                )
                if head == "::ffff" || head == "::"
                    || head.isEmpty
                    || head == "64:ff9b::"
                    || head == "64:ff9b:" {
                    return isPublicIPv4(ipv4)
                }
            }
        }
        guard let groups = parseIPv6Groups(host) else {
            return false // fail closed
        }
        if groups == [0, 0, 0, 0, 0, 0, 0, 1] {
            return false
        }
        if groups.allSatisfy({ $0 == 0 }) { return false }
        let first = groups[0]
        if (0xFE80...0xFEBF).contains(first) { return false }
        if first & 0xFE00 == 0xFC00 { return false }
        if first & 0xFF00 == 0xFF00 { return false }
        if first == 0x2001, groups[1] == 0x0DB8 {
            return false
        }
        if first == 0x0100, groups[1] == 0, groups[2] == 0,
           groups[3] == 0 { return false }
        // Teredo 2001:0000::/32 and local-use NAT64
        // 64:ff9b:1::/48 embed/obscure an IPv4 target.
        if first == 0x2001, groups[1] == 0 { return false }
        if first == 0x0064, groups[1] == 0xFF9B,
           groups[2] == 1 { return false }
        // 6to4 2002::/16 embeds an IPv4 in groups 1-2.
        if first == 0x2002 {
            return isPublicIPv4((
                UInt8(groups[1] >> 8), UInt8(groups[1] & 0xFF),
                UInt8(groups[2] >> 8), UInt8(groups[2] & 0xFF)
            ))
        }
        // IPv4-mapped, NAT64, and deprecated IPv4-
        // compatible (::a.b.c.d in pure hex groups).
        let mapped = groups[0..<5].allSatisfy { $0 == 0 }
            && groups[5] == 0xFFFF
        let compatible = groups[0..<6].allSatisfy { $0 == 0 }
        let nat64 = groups[0] == 0x0064
            && groups[1] == 0xFF9B
            && groups[2..<6].allSatisfy { $0 == 0 }
        if mapped || compatible || nat64 {
            return isPublicIPv4((
                UInt8(groups[6] >> 8), UInt8(groups[6] & 0xFF),
                UInt8(groups[7] >> 8), UInt8(groups[7] & 0xFF)
            ))
        }
        return true
    }

    private static func parseIPv6Groups(
        _ host: String
    ) -> [UInt16]? {
        func parseSide(_ side: Substring) -> [UInt16]? {
            if side.isEmpty { return [] }
            var groups: [UInt16] = []
            for part in side.split(
                separator: ":", omittingEmptySubsequences: false
            ) {
                guard !part.isEmpty, part.count <= 4,
                      let value = UInt16(part, radix: 16)
                else { return nil }
                groups.append(value)
            }
            return groups
        }
        if let compression = host.range(of: "::") {
            let head = host[host.startIndex..<compression.lowerBound]
            let tail = host[compression.upperBound..<host.endIndex]
            guard !tail.contains("::"),
                  let headGroups = parseSide(head),
                  let tailGroups = parseSide(tail),
                  headGroups.count + tailGroups.count < 8
            else { return nil }
            let zeros = [UInt16](
                repeating: 0,
                count: 8 - headGroups.count - tailGroups.count
            )
            return headGroups + zeros + tailGroups
        }
        guard let groups = parseSide(Substring(host)),
              groups.count == 8
        else { return nil }
        return groups
    }
}

/// Pure yt-dlp argument construction (unit-tested).
public enum MediaArguments {
    /// Parallel fragment/connection count for fast downloads
    /// (Phase 20), used for both yt-dlp's own fragment
    /// concurrency and aria2c's `-x`/`-s`.
    public static let fastConnectionCount = 8

    /// Playlist safety cap (Phase 22): a playlist download
    /// fetches at most this many items, so one pasted link
    /// cannot queue an unbounded channel/archive.
    public static let maxPlaylistItems = 100

    /// `aria2` is the discovered aria2c executable, if any.
    /// Phase 22 (H2/M11): it is passed to yt-dlp by absolute
    /// path (never resolved through PATH), and only when
    /// `ytDlpVersion` meets `YtDlpVersionPolicy`'s floor —
    /// nil/unparseable/below-floor keeps concurrent
    /// fragments but no external downloader. When aria2 is
    /// used, DASH/HLS stay on yt-dlp's native downloader
    /// (`--downloader dash,m3u8:native`): aria2 cannot
    /// handle fragmented manifests correctly.
    public static func build(
        request: MediaRequest,
        ffmpeg: URL? = nil,
        aria2: URL? = nil,
        ytDlpVersion: String? = nil
    ) -> [String] {
        var arguments: [String] = [
            // Predictable behavior regardless of any user
            // yt-dlp config file (also means no cookie/auth
            // config is picked up — see Docs/MEDIA.md).
            "--ignore-config",
            // Phase 23: never read ~/.netrc credentials,
            // even if a future config change re-enables
            // config files. (HOME is also isolated to an
            // empty tool-home — see ToolDiscovery — which
            // is what keeps user yt-dlp plugins and config
            // directories out; --plugin-dirs only ADDS a
            // directory, it cannot disable the defaults,
            // and passing it an empty string may error.)
            "--no-netrc",
            // Resume partial downloads on re-add.
            "--continue",
            // Phase 32: never overwrite a finished file
            // (Fluxora's never-overwrite invariant);
            // partial `.part` resume above still applies.
            "--no-overwrites",
            // One progress update per line for parsing.
            "--newline",
            "-f", request.format.formatSelector,
        ]
        switch request.format {
        case .bestVideo, .video2160, .video1440,
             .video1080, .video720, .video480,
             .video360, .video240, .video144:
            arguments += ["--merge-output-format", "mp4"]
        case .audioMP3:
            arguments += [
                "-x", "--audio-format", "mp3",
                "--audio-quality", "0",
            ]
        case .audioM4A:
            arguments += ["-x", "--audio-format", "m4a"]
        }
        if request.playlist {
            arguments += [
                "--yes-playlist",
                "--playlist-end",
                String(maxPlaylistItems),
            ]
        } else {
            arguments.append("--no-playlist")
        }
        if let limit = request.speedLimitBytesPerSecond {
            // yt-dlp accepts a plain byte count here.
            arguments += ["--limit-rate", String(limit)]
        }
        if let cap = request.maxFileSizeBytes {
            // Phase 32 optional per-file cap; yt-dlp
            // accepts a plain byte count here too.
            arguments += ["--max-filesize", String(cap)]
        }
        if request.fastDownload {
            // Parallel fragments (HLS/DASH segments and,
            // where the server allows, range requests).
            // --limit-rate still governs this path.
            arguments += [
                "--concurrent-fragments",
                String(fastConnectionCount),
            ]
            // aria2c as external downloader for plain
            // HTTP(S) files: 8 connections per server/file,
            // 1MiB minimum split. Skipped when a speed limit
            // is set: yt-dlp's --limit-rate does not govern
            // an external downloader, and honoring the limit
            // matters more than the extra speed.
            if let aria2,
               request.speedLimitBytesPerSecond == nil,
               YtDlpVersionPolicy
                   .supportsExternalDownloader(
                       version: ytDlpVersion
                   ) {
                arguments += [
                    // Absolute path: no PATH lookup (M11).
                    "--external-downloader", aria2.path,
                    // Fragmented protocols stay native (H2);
                    // aria2 only takes plain http(s) files.
                    "--downloader", "dash,m3u8:native",
                    // Modern yt-dlp form: "NAME:ARGS" (older
                    // releases took plain ARGS). The summary
                    // interval/console level make aria2 print
                    // the `[#gid …]` progress lines that
                    // MediaProgressParser understands.
                    "--external-downloader-args",
                    "aria2c:-x \(fastConnectionCount)"
                        + " -s \(fastConnectionCount)"
                        + " -k 1M --summary-interval=1"
                        + " --console-log-level=notice"
                        // Phase 23: the aria2 yt-dlp spawns
                        // must not pick up ~/.aria2/aria2.conf
                        // (dir/seed/limits residue), follow a
                        // metalink into extra downloads, or
                        // drop a saved-metadata .torrent next
                        // to the media file.
                        + " --no-conf=true"
                        + " --follow-metalink=false"
                        + " --bt-save-metadata=false"
                        // Phase 32 (H1, hard rule): this
                        // aria2 must never enter BitTorrent
                        // mode. An extractor/redirect URL
                        // serving a .torrent would otherwise
                        // be followed (aria2 default
                        // follow-torrent=true) and seeded
                        // to ratio 1.0 with DHT/PEX/LPD on,
                        // bypassing the seeding-off rule.
                        + " --follow-torrent=false"
                        + " --seed-time=0"
                        + " --enable-dht=false"
                        + " --enable-peer-exchange=false"
                        + " --bt-enable-lpd=false",
                ]
            }
        }
        if let ffmpeg {
            arguments += ["--ffmpeg-location", ffmpeg.path]
        }
        // Keep Unicode titles (e.g. Sinhala) — deliberately no
        // --restrict-filenames. yt-dlp sanitizes path separators.
        let template = request.playlist
            ? "%(playlist_title)s/"
                + "%(playlist_index)02d - %(title)s.%(ext)s"
            : "%(title)s.%(ext)s"
        let output = request.destinationDirectory
            .appendingPathComponent(template).path
        arguments += ["-o", output]
        // `--` guards against a URL being read as an option.
        arguments += ["--", request.url.absoluteString]
        return arguments
    }
}
