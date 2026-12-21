import Foundation

/// A parsed BitTorrent magnet link (Phase 11):
/// `magnet:?xt=urn:btih:<info-hash>[&dn=<name>][&tr=<tracker>…]`.
///
/// Only v1 info-hashes are accepted: 40 hex characters or
/// 32 base32 characters (the two encodings aria2 accepts for
/// `urn:btih:`). BitTorrent v2 `urn:btmh:` links are rejected
/// with a clear error — aria2's v2 support is not relied on.
/// Fluxora never searches for torrents; the user supplies the
/// magnet link or `.torrent` file. See Docs/TORRENTS.md.
public struct MagnetLink: Sendable, Equatable {
    /// Normalized info-hash: lowercase for hex, uppercase for
    /// base32 (the canonical spelling of each encoding).
    public let infoHash: String
    /// `dn` display name, when present and non-empty.
    public let displayName: String?
    /// Kept `tr` tracker URLs, in link order. Phase 22:
    /// at most `MagnetLinkParser.maxTrackers`, and only
    /// public-host trackers (loopback/private/link-local
    /// `tr=`/`ws=` hosts are dropped so a magnet cannot
    /// make aria2 announce to, or fetch from, the LAN).
    public let trackers: [String]
    /// How many `tr=` parameters the link declared before
    /// filtering/capping. Peer-discovery policy keys off
    /// this, not `trackers`: a magnet that declared only
    /// private trackers must not gain public trackers/DHT
    /// just because its own were dropped.
    public let declaredTrackerCount: Int
    /// Canonical link text passed to aria2, rebuilt from
    /// an allowlist only (Phase 32): first `urn:btih:`
    /// `xt=`, first clean `dn=`, capped public `tr=`,
    /// capped public `ws=`, capped public `x.pe`.
    /// Unknown parameters (including `xl=`, `kt=`, and
    /// any future aria2-honored extension a crafted link
    /// might smuggle) are dropped, never preserved.
    public let rawValue: String

    public init(
        infoHash: String,
        displayName: String?,
        trackers: [String],
        rawValue: String,
        declaredTrackerCount: Int? = nil
    ) {
        self.infoHash = infoHash
        self.displayName = displayName
        self.trackers = trackers
        self.rawValue = rawValue
        self.declaredTrackerCount =
            declaredTrackerCount ?? trackers.count
    }

    /// True only for a hash-only magnet (no `tr=` at all,
    /// e.g. built from a cache-page link): the only magnet
    /// kind that may gain public trackers/DHT/PEX/LPD.
    public var isHashOnly: Bool {
        trackers.isEmpty && declaredTrackerCount == 0
    }

    /// Phase 32 warning the UI/CLI must show before a
    /// hash-only magnet starts: with no trackers of its
    /// own, Fluxora adds public trackers + DHT/PEX/LPD,
    /// which announces this info-hash publicly. For a
    /// private torrent whose hash leaked, that announce
    /// itself is the leak. Nil for magnets carrying
    /// their own trackers (discovery stays off).
    public var peerDiscoveryWarning: String? {
        guard isHashOnly else { return nil }
        return "This magnet has no trackers, so Fluxora "
            + "will announce it to public trackers and "
            + "DHT to find peers. Do not continue if this "
            + "is a private torrent."
    }

    /// Short label for lists: display name, else a truncated
    /// info-hash.
    public var displayTitle: String {
        if let displayName { return displayName }
        return "Torrent \(infoHash.prefix(8))…"
    }
}

public enum MagnetLinkError: Error, Equatable,
    CustomStringConvertible
{
    case notMagnetLink
    case missingInfoHash
    case unsupportedInfoHash
    case invalidInfoHash(String)

    public var description: String {
        switch self {
        case .notMagnetLink:
            return "Not a magnet link (it must start with "
                + "\"magnet:?\")."
        case .missingInfoHash:
            return "Magnet link has no xt=urn:btih: info-hash."
        case .unsupportedInfoHash:
            return "BitTorrent v2 (urn:btmh:) magnet links "
                + "are not supported; use a v1 magnet link "
                + "or a .torrent file."
        case .invalidInfoHash(let hash):
            return "Invalid torrent info-hash \"\(hash)\" "
                + "(expected 40 hex or 32 base32 characters)."
        }
    }
}

public enum MagnetLinkParser {
    /// Phase 22 canonical cap: at most this many `tr=`
    /// trackers are kept (first public ones win).
    public static let maxTrackers = 20

    /// Quick check used for UI routing: does this text look
    /// like a magnet link at all (valid or not)?
    public static func looksLikeMagnetLink(
        _ text: String
    ) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .hasPrefix("magnet:?")
    }

    /// Parses and validates a magnet link (unit-tested).
    public static func parse(
        _ text: String
    ) throws -> MagnetLink {
        let trimmed = text.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard looksLikeMagnetLink(trimmed) else {
            throw MagnetLinkError.notMagnetLink
        }
        // Parse the query manually: URLComponents is fine for
        // magnet URIs, but manual parsing keeps percent-decoding
        // behavior explicit and identical in tests.
        let query = trimmed.dropFirst("magnet:?".count)
        var infoHash: String?
        var sawUnsupportedHash = false
        var displayName: String?
        var trackers: [String] = []
        var declaredTrackerCount = 0
        var keptPairs: [String] = []
        var keptWebSeeds = 0
        var keptPeerHints = 0
        var keptDisplayName = false
        for pair in query.split(separator: "&") {
            // Phase 32 allowlist: a pair with no `=` is
            // not a modeled parameter; drop it.
            guard let equals = pair.firstIndex(of: "=") else {
                continue
            }
            let key = pair[..<equals].lowercased()
            let rawValue = String(pair[pair.index(after: equals)...])
            let value = rawValue.removingPercentEncoding
                ?? rawValue
            switch key {
            case "xt":
                let lowered = value.lowercased()
                if lowered.hasPrefix("urn:btih:") {
                    // Phase 23 (duplicate-xt): the FIRST
                    // btih wins — for `infoHash` AND for the
                    // canonical link handed to aria2. Later
                    // xt= pairs (any case, any hash, btmh or
                    // other urns) are dropped from the
                    // canonical form, so aria2 can never
                    // pick a different hash than the one
                    // Fluxora validated and displays.
                    if infoHash == nil {
                        infoHash = String(
                            value.dropFirst("urn:btih:".count)
                        )
                        keptPairs.append(String(pair))
                    }
                } else if lowered.hasPrefix("urn:btmh:") {
                    sawUnsupportedHash = true
                }
                // Non-btih xt= (btmh, sha1, …) is never
                // kept in the canonical link.
            case "dn":
                let name = sanitizedDisplayName(
                    value.replacingOccurrences(
                        of: "+", with: " "
                    )
                )
                // A dn= carrying control characters is
                // dropped from the canonical link too;
                // only the first clean one is preserved
                // (Phase 32: no duplicate-parameter
                // ambiguity for aria2 either).
                if !keptDisplayName,
                   !value.unicodeScalars.contains(where: {
                       $0.value < 0x20 || $0.value == 0x7F
                   }) {
                    keptPairs.append(String(pair))
                    keptDisplayName = true
                }
                if displayName == nil, !name.isEmpty {
                    displayName = name
                }
            case "tr":
                declaredTrackerCount += 1
                // Cap + public-host filter (Phase 22). The
                // pair is dropped from the canonical link
                // too, so aria2 never sees it.
                if trackers.count < maxTrackers,
                   isAcceptableTracker(value) {
                    trackers.append(value)
                    keptPairs.append(String(pair))
                }
            case "ws":
                // Web seed: http(s) on a public host only,
                // capped like trackers (Phase 32).
                if keptWebSeeds < maxTrackers,
                   isAcceptableWebSeed(value) {
                    keptPairs.append(String(pair))
                    keptWebSeeds += 1
                }
            case "x.pe":
                // Peer hint host:port — drop LAN hints,
                // capped (Phase 32).
                if keptPeerHints < maxTrackers,
                   isAcceptablePeerHint(value) {
                    keptPairs.append(String(pair))
                    keptPeerHints += 1
                }
            default:
                // Phase 32: unknown parameters are
                // DROPPED. Preserving them let a crafted
                // magnet hand aria2 parameters Fluxora
                // never reviewed.
                continue
            }
        }
        guard let hash = infoHash else {
            throw sawUnsupportedHash
                ? MagnetLinkError.unsupportedInfoHash
                : MagnetLinkError.missingInfoHash
        }
        return MagnetLink(
            infoHash: try normalize(infoHash: hash),
            displayName: displayName,
            trackers: trackers,
            rawValue: "magnet:?"
                + keptPairs.joined(separator: "&"),
            declaredTrackerCount: declaredTrackerCount
        )
    }

    /// Display-name cleanup (Phase 23): control and bidi
    /// characters removed (a percent-encoded newline in
    /// `dn=` must not spoof UI rows/logs), whitespace
    /// trimmed, length capped. Pure/unit-tested.
    static let maxDisplayNameCharacters = 200

    static func sanitizedDisplayName(
        _ raw: String
    ) -> String {
        let cleaned = String(String.UnicodeScalarView(
            raw.unicodeScalars.filter { scalar in
                scalar.value >= 0x20
                    && !(scalar.value >= 0x7F && scalar.value <= 0x9F)
                    && !(scalar.value >= 0x202A && scalar.value <= 0x202E)
                    && !(scalar.value >= 0x2066 && scalar.value <= 0x2069)
            }
        )).trimmingCharacters(in: .whitespaces)
        return String(
            cleaned.prefix(maxDisplayNameCharacters)
        )
    }

    /// Tracker URL policy (Phase 22, pure/unit-tested):
    /// udp/http/https/ws/wss, a public host, no credentials.
    static func isAcceptableTracker(_ value: String) -> Bool {
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              ["udp", "http", "https", "ws", "wss"]
                  .contains(scheme),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil
        else { return false }
        return TorrentHostSafety.isPublicHost(host)
    }

    static func isAcceptableWebSeed(_ value: String) -> Bool {
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil
        else { return false }
        return TorrentHostSafety.isPublicHost(host)
    }

    /// `x.pe` is `host:port` (or `[v6]:port`); keep only
    /// public hosts.
    static func isAcceptablePeerHint(_ value: String) -> Bool {
        let host: String
        if value.hasPrefix("["),
           let close = value.firstIndex(of: "]") {
            host = String(
                value[value.index(after: value.startIndex)..<close]
            )
        } else if let colon = value.lastIndex(of: ":") {
            host = String(value[..<colon])
        } else {
            host = value
        }
        guard !host.isEmpty else { return false }
        return TorrentHostSafety.isPublicHost(host)
    }

    /// Validates and normalizes an info-hash: 40 hex chars
    /// (lowercased) or 32 base32 chars A–Z2–7 (uppercased).
    static func normalize(infoHash hash: String) throws -> String {
        if hash.count == 40,
           hash.allSatisfy({ $0.isHexDigit }) {
            return hash.lowercased()
        }
        if hash.count == 32,
           hash.allSatisfy({
               ($0 >= "A" && $0 <= "Z")
                   || ($0 >= "a" && $0 <= "z")
                   || ($0 >= "2" && $0 <= "7")
           }) {
            return hash.uppercased()
        }
        throw MagnetLinkError.invalidInfoHash(hash)
    }
}

/// What the user asked to download: a magnet link or a local
/// `.torrent` file. User-supplied only — no tracker/index
/// searching anywhere in Fluxora.
public enum TorrentSource: Sendable, Equatable {
    case magnet(MagnetLink)
    case torrentFile(URL)
    /// http(s) link to a `.torrent` file (e.g.
    /// `https://torrage.info/torrent.php?h=<infohash>`).
    /// aria2c fetches it and follows it into the torrent
    /// (`--follow-torrent=true`).
    case remoteTorrentFile(URL)

    /// Short label for lists.
    public var displayTitle: String {
        switch self {
        case .magnet(let link):
            return link.displayTitle
        case .torrentFile(let url):
            return url.deletingPathExtension().lastPathComponent
        case .remoteTorrentFile(let url):
            if let hash = TorrentFileLinkDetector
                .infoHash(in: url) {
                return "Torrent \(hash.prefix(8))…"
            }
            return url.deletingPathExtension()
                .lastPathComponent
        }
    }

    /// The argument handed to aria2c: the magnet URI verbatim,
    /// or the `.torrent` file's absolute path.
    public var aria2Argument: String {
        switch self {
        case .magnet(let link):
            return link.rawValue
        case .torrentFile(let url):
            return url.path
        case .remoteTorrentFile(let url):
            return url.absoluteString
        }
    }

    /// Parses user input: a magnet link, or a path to an
    /// existing `.torrent` file (`~` is expanded). Injectable
    /// file manager for tests.
    public static func parse(
        _ input: String,
        fileManager: FileManager = .default
    ) throws -> TorrentSource {
        let trimmed = input.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if MagnetLinkParser.looksLikeMagnetLink(trimmed) {
            return .magnet(try MagnetLinkParser.parse(trimmed))
        }
        if let url = URL(string: trimmed),
           TorrentFileLinkDetector.isTorrentFileLink(url) {
            // Cache-page links (torrent.php?h=<hash>) hide
            // the .torrent behind JS tokens, but the hash
            // alone is enough: build the magnet link and
            // let aria2/DHT fetch metadata from peers.
            if let hash = TorrentFileLinkDetector
                .infoHash(in: url) {
                return .magnet(try MagnetLinkParser.parse(
                    "magnet:?xt=urn:btih:\(hash)"
                ))
            }
            return .remoteTorrentFile(url)
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        guard url.pathExtension.lowercased() == "torrent" else {
            throw TorrentSourceError.notMagnetOrTorrentFile
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(
            atPath: url.path, isDirectory: &isDirectory
        ), !isDirectory.boolValue else {
            throw TorrentSourceError.torrentFileNotFound(url.path)
        }
        return .torrentFile(url)
    }
}

public enum TorrentSourceError: Error, Equatable,
    CustomStringConvertible
{
    case notMagnetOrTorrentFile
    case torrentFileNotFound(String)

    public var description: String {
        switch self {
        case .notMagnetOrTorrentFile:
            return "Enter a magnet link or choose a "
                + ".torrent file."
        case .torrentFileNotFound(let path):
            return "No .torrent file at \(path)."
        }
    }
}


/// Recognizes http(s) links that serve a `.torrent` file
/// rather than regular content: a `.torrent` path, or the
/// common `torrent.php?h=<infohash>` endpoint shape. The
/// regular downloader would save these as a useless small
/// file (e.g. `torrent.php`), so the app routes them to
/// the Torrent sheet and aria2c follows them.
public enum TorrentFileLinkDetector {
    public static func isTorrentFileLink(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil,
              url.user == nil, url.password == nil
        else { return false }
        if url.pathExtension.lowercased() == "torrent" {
            return true
        }
        let page = url.lastPathComponent.lowercased()
        if page == "torrent.php" || page == "download.php" {
            return infoHash(in: url) != nil
        }
        return false
    }

    /// The `h=` info-hash query value, when it is a valid
    /// 40-hex or 32-base32 BitTorrent v1 hash.
    public static func infoHash(in url: URL) -> String? {
        guard let components = URLComponents(
            url: url, resolvingAgainstBaseURL: false
        ) else { return nil }
        for item in components.queryItems ?? []
        where item.name.lowercased() == "h" {
            guard let value = item.value else { continue }
            let hash = value.uppercased()
            let hex = hash.count == 40 && hash.allSatisfy {
                $0.isHexDigit
            }
            let base32 = hash.count == 32 && hash.allSatisfy {
                ("A"..."Z").contains($0)
                    || ("2"..."7").contains($0)
            }
            if hex || base32 { return hash }
        }
        return nil
    }
}
