import Foundation

/// Phase 32: inspection of a `.torrent` file's embedded
/// trackers, which previously were handed to aria2
/// unexamined — a crafted `.torrent` could announce to
/// (or fetch web seeds from) LAN/loopback addresses,
/// bypassing the magnet `tr=` public-host filter.
///
/// Pure bencode walk with hard caps: only the top-level
/// `announce`, `announce-list`, `url-list` (web seeds)
/// and `info.private` fields are read; everything else
/// is skipped structurally. Malformed input yields nil
/// (callers fail closed for remote-fetched files; see
/// `TorrentDownloader`).
public struct TorrentMetadata: Sendable, Equatable {
    /// Embedded tracker URLs (`announce` +
    /// `announce-list` tiers), in file order, capped.
    public let trackers: [String]
    /// Embedded web-seed URLs (`url-list`), capped.
    public let webSeeds: [String]
    /// `info.private == 1`: DHT/PEX must stay off (the
    /// argument builder already keeps discovery off for
    /// `.torrent` sources; this is for display/warning).
    public let isPrivate: Bool
    /// True when the file declared more endpoints than
    /// the inspection cap: the uninspected remainder
    /// must not reach aria2, so callers refuse.
    public let hasExcessEndpoints: Bool

    public init(
        trackers: [String],
        webSeeds: [String],
        isPrivate: Bool,
        hasExcessEndpoints: Bool = false
    ) {
        self.trackers = trackers
        self.webSeeds = webSeeds
        self.isPrivate = isPrivate
        self.hasExcessEndpoints = hasExcessEndpoints
    }

    /// Trackers/web seeds whose host is not plainly
    /// public (same policy as magnet `tr=`/`ws=`).
    public var nonPublicEndpoints: [String] {
        (trackers + webSeeds).filter {
            !MagnetLinkParser.isAcceptableTracker($0)
                && !MagnetLinkParser.isAcceptableWebSeed($0)
        }
    }

    /// User-facing warning when embedded endpoints point
    /// at the LAN/loopback, else nil.
    public var endpointWarning: String? {
        if hasExcessEndpoints {
            return "This .torrent declares an implausible "
                + "number of tracker/web-seed addresses; "
                + "Fluxora will not start it."
        }
        let bad = nonPublicEndpoints
        guard !bad.isEmpty else { return nil }
        return "This .torrent contains tracker/web-seed "
            + "addresses on a private or local network "
            + "(\(bad.count)); Fluxora will not start it."
    }
}

public enum TorrentMetadataInspector {
    /// Caps so a hostile file cannot make the walk
    /// allocate unboundedly (file itself is already
    /// capped at 10 MiB by `TorrentFileSizeValidator`).
    static let maxEndpoints = 100
    static let maxDepth = 32
    static let maxStringBytes = 8_192

    /// Parses `data` as torrent metadata, or nil when it
    /// is not a well-formed bencoded dictionary with an
    /// `info` dictionary.
    public static func inspect(
        _ data: Data
    ) -> TorrentMetadata? {
        var parser = BencodeParser(bytes: [UInt8](data))
        guard let top = parser.parseValue(depth: 0),
              parser.atEnd,
              case .dictionary(let fields) = top,
              case .dictionary(let info)? = fields["info"]
        else { return nil }
        var trackers: [String] = []
        if case .string(let announce)? = fields["announce"],
           !announce.isEmpty {
            trackers.append(announce)
        }
        if case .list(let tiers)? =
            fields["announce-list"] {
            for tier in tiers {
                switch tier {
                case .string(let url):
                    trackers.append(url)
                case .list(let urls):
                    for case .string(let url) in urls {
                        trackers.append(url)
                    }
                default:
                    continue
                }
            }
        }
        var webSeeds: [String] = []
        switch fields["url-list"] {
        case .string(let url)?:
            webSeeds.append(url)
        case .list(let urls)?:
            for case .string(let url) in urls {
                webSeeds.append(url)
            }
        default:
            break
        }
        var isPrivate = false
        if case .integer(let flag)? = info["private"] {
            isPrivate = flag != 0
        }
        return TorrentMetadata(
            trackers: Array(
                trackers.prefix(maxEndpoints)
            ),
            webSeeds: Array(
                webSeeds.prefix(maxEndpoints)
            ),
            isPrivate: isPrivate,
            hasExcessEndpoints: trackers.count
                > maxEndpoints
                || webSeeds.count > maxEndpoints
        )
    }

    /// Convenience: read + inspect a local file. Nil on
    /// unreadable/malformed (size cap is the caller's
    /// `TorrentFileSizeValidator` job, run first).
    public static func inspect(
        fileAt url: URL
    ) -> TorrentMetadata? {
        guard let data = try? Data(contentsOf: url),
              data.count
                  <= TorrentFileSizeValidator.maxBytes
        else { return nil }
        return inspect(data)
    }
}

/// Minimal bencode value. Strings that are not valid
/// UTF-8 or exceed the cap become `.opaque` (skipped
/// structurally, never surfaced) — piece hashes are
/// binary and must not fail the walk.
private enum BencodeValue {
    case integer(Int64)
    case string(String)
    case opaque
    case list([BencodeValue])
    case dictionary([String: BencodeValue])
}

private struct BencodeParser {
    let bytes: [UInt8]
    var index = 0
    /// Total values walked; bounds retained structure
    /// for a hostile 10 MiB file (fail closed past it).
    var valueCount = 0
    static let maxValues = 200_000

    var atEnd: Bool { index == bytes.count }

    mutating func parseValue(
        depth: Int
    ) -> BencodeValue? {
        valueCount += 1
        guard depth <= TorrentMetadataInspector.maxDepth,
              valueCount <= Self.maxValues,
              index < bytes.count
        else { return nil }
        switch bytes[index] {
        case UInt8(ascii: "i"):
            return parseInteger()
        case UInt8(ascii: "l"):
            index += 1
            var items: [BencodeValue] = []
            while index < bytes.count,
                  bytes[index] != UInt8(ascii: "e") {
                guard let item = parseValue(
                    depth: depth + 1
                ) else { return nil }
                items.append(item)
            }
            guard index < bytes.count else { return nil }
            index += 1 // consume 'e'
            return .list(items)
        case UInt8(ascii: "d"):
            index += 1
            var fields: [String: BencodeValue] = [:]
            while index < bytes.count,
                  bytes[index] != UInt8(ascii: "e") {
                guard case .string(let key)? =
                        parseValue(depth: depth + 1),
                      let value = parseValue(
                          depth: depth + 1
                      )
                else { return nil }
                // Duplicate keys are malformed bencode
                // and a parser-differential risk (aria2
                // might read the other `announce`):
                // refuse the whole file.
                guard fields[key] == nil else {
                    return nil
                }
                fields[key] = value
            }
            guard index < bytes.count else { return nil }
            index += 1 // consume 'e'
            return .dictionary(fields)
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return parseString()
        default:
            return nil
        }
    }

    private mutating func parseInteger() -> BencodeValue? {
        // i<digits>e, optional leading '-'; no leading
        // zeros except "0" itself, no "-0".
        index += 1
        let start = index
        if index < bytes.count,
           bytes[index] == UInt8(ascii: "-") {
            index += 1
        }
        let digitsStart = index
        while index < bytes.count,
              bytes[index] >= UInt8(ascii: "0"),
              bytes[index] <= UInt8(ascii: "9") {
            index += 1
        }
        guard index > digitsStart,
              index < bytes.count,
              bytes[index] == UInt8(ascii: "e"),
              index - start <= 19
        else { return nil }
        let text = String(
            bytes: bytes[start..<index], encoding: .ascii
        )
        index += 1 // consume 'e'
        guard let text, let value = Int64(text) else {
            return nil
        }
        return .integer(value)
    }

    private mutating func parseString() -> BencodeValue? {
        let start = index
        while index < bytes.count,
              bytes[index] >= UInt8(ascii: "0"),
              bytes[index] <= UInt8(ascii: "9") {
            index += 1
        }
        guard index > start, index - start <= 9,
              index < bytes.count,
              bytes[index] == UInt8(ascii: ":"),
              let lengthText = String(
                  bytes: bytes[start..<index],
                  encoding: .ascii
              ),
              let length = Int(lengthText),
              length >= 0
        else { return nil }
        index += 1 // consume ':'
        guard length <= bytes.count - index else {
            return nil
        }
        let slice = bytes[index..<(index + length)]
        index += length
        guard length
                <= TorrentMetadataInspector.maxStringBytes,
              let text = String(
                  bytes: Array(slice), encoding: .utf8
              )
        else { return .opaque }
        return .string(text)
    }
}
