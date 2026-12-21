import Foundation

/// Phase 14 batch add: pure extraction of download links
/// from pasted text. Lives in FluxoraOrganize (like the
/// Phase 12 helpers) because the app target is not
/// unit-testable and this parser must be.
///
/// Extraction is deliberately permissive about surrounding
/// junk (prose, markdown, one-per-line lists) and strict
/// about what counts as a link:
/// - web links must start with http:// or https:// and
///   have a non-empty host (embedded credentials are kept:
///   the app/CLI validator rejects them with a reason, so
///   the user sees why that link was skipped);
/// - magnet links must start with magnet:? and carry an
///   xt= parameter (full magnet validation stays in
///   FluxoraTorrent, which this module does not import).
/// Anything else (ftp:, bare domains, www.… without a
/// scheme, plain words) is ignored, never guessed at.
///
/// Duplicates are removed preserving first occurrence:
/// web links compare by scheme/host lowercased plus the
/// rest verbatim, magnets by their xt value lowercased
/// (so the same torrent with a different display name
/// still dedupes).
public struct ExtractedLink: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case web
        case magnet
    }

    public let kind: Kind
    /// The link as pasted, with surrounding punctuation
    /// trimmed. Web links keep their original casing.
    public let value: String

    public init(kind: Kind, value: String) {
        self.kind = kind
        self.value = value
    }
}

public enum LinkExtractor {
    /// All links in `text`, in order, duplicates removed.
    ///
    /// Phase 22 (M5/M6): single linear scan of the original
    /// string. The previous implementation searched a
    /// `lowercased()` copy and used its indices on the
    /// original; characters whose lowercase form has a
    /// different length (e.g. "İ" -> "i̇") shifted every later
    /// index, corrupting or losing links after them. Here
    /// prefixes are matched case-insensitively in place, one
    /// character at a time, so indices always belong to
    /// `text` and the scan is O(n) with a bounded (<= 8
    /// character) lookahead per position.
    public static func extractLinks(
        from text: String
    ) -> [ExtractedLink] {
        var results: [ExtractedLink] = []
        var seenKeys: Set<String> = []
        var index = text.startIndex

        while index < text.endIndex {
            guard let kind = linkKind(at: index, in: text)
            else {
                index = text.index(after: index)
                continue
            }
            // Consume until whitespace or a delimiter that
            // cannot be part of a pasted link.
            var end = index
            while end < text.endIndex {
                let character = text[end]
                if character.isWhitespace
                    || character == "<" || character == ">"
                    || character == "\"" || character == "'"
                    || character == "`" || character == "|"
                    || character == "\\" {
                    break
                }
                end = text.index(after: end)
            }
            let raw = String(text[index..<end])
            index = end

            let value = trimTrailingPunctuation(raw)
            guard let link = validated(value, kind: kind)
            else { continue }
            let key = dedupeKey(for: link)
            if seenKeys.insert(key).inserted {
                results.append(link)
            }
        }
        return results
    }

    /// Link kind whose prefix starts at `index`
    /// (case-insensitive), or nil. Prefixes are pure ASCII;
    /// comparing each character's lowercase form keeps
    /// non-ASCII characters from ever matching (their
    /// lowercase is never a single ASCII letter), which is
    /// exactly the old index-corruption case.
    private static func linkKind(
        at index: String.Index,
        in text: String
    ) -> ExtractedLink.Kind? {
        // Longest first so "https://" wins over any shorter
        // overlapping prefix at the same position.
        for (prefix, kind) in [
            ("https://", ExtractedLink.Kind.web),
            ("magnet:?", ExtractedLink.Kind.magnet),
            ("http://", ExtractedLink.Kind.web),
        ] where matches(prefix, at: index, in: text) {
            return kind
        }
        return nil
    }

    private static func matches(
        _ prefix: String,
        at index: String.Index,
        in text: String
    ) -> Bool {
        var cursor = index
        for expected in prefix {
            guard cursor < text.endIndex,
                  text[cursor].lowercased() == String(expected)
            else { return false }
            cursor = text.index(after: cursor)
        }
        return true
    }

    /// Strips sentence/markdown punctuation glued to the
    /// end of a pasted link: "…/file.zip)." -> "…/file.zip".
    /// A closing bracket is stripped only while brackets
    /// are unbalanced, so a URL legitimately containing
    /// "(1)" keeps it.
    ///
    /// Phase 22 (M6): bracket counts are computed once and
    /// maintained while trimming, so a paste ending in tens
    /// of thousands of closing brackets is linear instead
    /// of recounting the whole string per bracket.
    static func trimTrailingPunctuation(
        _ value: String
    ) -> String {
        let characters = Array(value)
        var end = characters.count
        let sentencePunctuation: Set<Character> = [
            ".", ",", ";", ":", "!", "?", "…",
        ]
        let pairs: [(open: Character, close: Character)] = [
            ("(", ")"), ("[", "]"), ("{", "}"),
        ]
        var opens: [Character: Int] = [:]
        var closes: [Character: Int] = [:]
        for character in characters {
            for pair in pairs {
                if character == pair.open {
                    opens[pair.open, default: 0] += 1
                } else if character == pair.close {
                    closes[pair.close, default: 0] += 1
                }
            }
        }
        while end > 0 {
            let last = characters[end - 1]
            if sentencePunctuation.contains(last) {
                end -= 1
                continue
            }
            guard let pair = pairs.first(
                where: { $0.close == last }
            ), (closes[pair.close] ?? 0)
                > (opens[pair.open] ?? 0)
            else { break }
            closes[pair.close, default: 0] -= 1
            end -= 1
        }
        return String(characters[..<end])
    }

    private static func validated(
        _ value: String,
        kind: ExtractedLink.Kind
    ) -> ExtractedLink? {
        switch kind {
        case .web:
            guard let url = URL(string: value),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = url.host, !host.isEmpty
            else { return nil }
            return ExtractedLink(kind: .web, value: value)
        case .magnet:
            // Require an xt parameter; whether the hash
            // itself is well-formed is FluxoraTorrent's
            // call (the app reports its error per link).
            let lowered = value.lowercased()
            guard lowered.hasPrefix("magnet:?"),
                  lowered.contains("xt=")
            else { return nil }
            return ExtractedLink(kind: .magnet, value: value)
        }
    }

    private static func dedupeKey(
        for link: ExtractedLink
    ) -> String {
        switch link.kind {
        case .web:
            guard let url = URL(string: link.value),
                  let scheme = url.scheme,
                  let host = url.host
            else { return "web:" + link.value }
            // Lowercase scheme/host only; path and query
            // are case-sensitive on many servers.
            var key = "web:" + scheme.lowercased()
                + "://" + host.lowercased()
            if let port = url.port {
                key += ":\(port)"
            }
            key += url.path
            if let query = url.query {
                key += "?" + query
            }
            return key
        case .magnet:
            // Key on the xt value (the info hash) so the
            // same torrent pasted with different dn/tr
            // parameters dedupes.
            for parameter in link.value
                .dropFirst("magnet:?".count)
                .split(separator: "&") {
                let pair = parameter.split(
                    separator: "=", maxSplits: 1
                )
                if pair.count == 2,
                   pair[0].lowercased() == "xt" {
                    return "magnet:"
                        + pair[1].lowercased()
                }
            }
            return "magnet:" + link.value.lowercased()
        }
    }
}
