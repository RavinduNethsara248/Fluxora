import Foundation

/// Parser for the `fluxora://` URL scheme (Phase 10,
/// hardened Phase 24, v1.11.0).
///
/// Format: `fluxora://add?url=<percent-encoded>[&media=1]`
///
/// Security contract: ANY website or app can trigger a
/// `fluxora://` link, so this parser is deliberately
/// strict and honors only two things — the target URL and
/// the media hint:
///
/// - Only `fluxora://add` is accepted: no path, port,
///   userinfo, or fragment on the outer URL.
/// - The whole outer URL is capped at
///   `FluxoraURL.maxLength` UTF-8 bytes (8192).
/// - Query parameters are an allowlist: exactly one `url`
///   and at most one `media` (`1`/`true`/`0`/`false`).
///   Duplicates and unknown parameters (destination,
///   auto-start, segments, …) reject the whole request
///   rather than being silently ignored, so a crafted
///   link cannot smuggle intent past review.
/// - Percent-encoding must be well-formed and decode to
///   valid UTF-8. `+` is a literal plus, not a space.
/// - The inner URL must be `http://`, `https://`, or a
///   `magnet:?` link with a valid v1 `urn:btih:` info-hash
///   (40 hex or 32 base32 characters, matching
///   `MagnetLinkParser` in FluxoraTorrent). Everything
///   else (`file:`, `javascript:`, `data:`, `ftp:`, …)
///   is rejected here, before any sheet is shown.
/// - Inner URLs with embedded credentials
///   (`https://user:pass@host/…`, including an empty
///   userinfo `https://@host/…`) are rejected: credentials
///   in a link anyone can trigger would leak into sheets,
///   history, and logs, and the engines refuse them anyway.
/// - Control characters and bidi/format characters
///   (U+202A–202E, U+2066–2069, U+200B–200F, U+061C,
///   U+2060, U+FEFF, U+00AD, U+2028/2029, C0/C1 controls)
///   are rejected raw AND percent-encoded, so the URL
///   shown in the confirmation sheet is the URL that
///   will be fetched (no Trojan-Source-style spoofing).
/// - Backslashes in the inner URL are rejected (parser
///   confusion: some parsers treat `\` as `/`).
/// - Phase 32: a magnet with more than one `xt=`
///   parameter is rejected (duplicate-topic ambiguity:
///   the sheet and aria2 must never be able to pick
///   different hashes), raw non-ASCII (IDN) hosts are
///   rejected (the punycode `xn--` spelling is what the
///   confirmation sheet can honestly show), and a
///   `media=1` request whose host is private/LAN/
///   loopback is rejected here — a website must not be
///   able to aim yt-dlp (which follows its own
///   redirects, unpoliced) at local services. Plain
///   adds to LAN hosts stay allowed: the regular
///   engine's redirect/SSRF policy governs them, and a
///   local file server is a legitimate target. The app
///   should ALSO pass `allowPrivateHost: false` on the
///   resulting media request (defense in depth).
///
/// The parser never starts anything. The app always shows
/// its normal Add/Media/Torrent confirmation sheet, and
/// downstream engine validation (host policy, redirects,
/// tracker filtering) still applies unchanged.
public struct FluxoraURLRequest: Equatable, Sendable {
    public let urlString: String
    public let mediaHint: Bool

    public init(urlString: String, mediaHint: Bool) {
        self.urlString = urlString
        self.mediaHint = mediaHint
    }

    /// True when the inner URL is a magnet link. The media
    /// hint is meaningless for magnets; routing should send
    /// magnets to the Torrent sheet regardless of the hint.
    public var isMagnet: Bool {
        urlString.lowercased().hasPrefix("magnet:?")
    }
}

public enum FluxoraURL {
    /// Maximum length of the outer `fluxora://` URL, in
    /// UTF-8 bytes. Long enough for signed CDN URLs and
    /// tracker-heavy magnets, short enough to bound abuse.
    public static let maxLength = 8192

    public static func parse(_ url: URL) -> FluxoraURLRequest? {
        parse(url.absoluteString)
    }

    public static func parse(_ string: String) -> FluxoraURLRequest? {
        guard string.utf8.count <= maxLength,
              !containsForbiddenScalar(string)
        else { return nil }

        // Outer shape: fluxora://add?<query> and nothing else.
        let prefix = "fluxora://add?"
        guard string.count > prefix.count,
              string.prefix(prefix.count).lowercased() == prefix
        else { return nil }
        let query = String(string.dropFirst(prefix.count))
        guard !query.contains("#") else { return nil }

        var inner: String?
        var mediaHint: Bool?
        for item in query.split(
            separator: "&", omittingEmptySubsequences: false
        ) {
            guard let eq = item.firstIndex(of: "=") else {
                return nil
            }
            let name = String(item[..<eq])
            let rawValue = String(item[item.index(after: eq)...])
            switch name {
            case "url":
                guard inner == nil,
                      let value = percentDecodeStrict(rawValue),
                      !value.isEmpty
                else { return nil }
                inner = value
            case "media":
                guard mediaHint == nil else { return nil }
                switch rawValue.lowercased() {
                case "1", "true": mediaHint = true
                case "0", "false": mediaHint = false
                default: return nil
                }
            default:
                // Unknown parameter: reject, never ignore.
                return nil
            }
        }
        guard let inner,
              isValidInner(inner, mediaHint: mediaHint ?? false)
        else { return nil }
        return FluxoraURLRequest(
            urlString: inner,
            mediaHint: mediaHint ?? false
        )
    }

    // MARK: - Inner URL validation

    private static func isValidInner(
        _ inner: String, mediaHint: Bool
    ) -> Bool {
        guard inner.utf8.count <= maxLength,
              !inner.contains("\\"),
              !inner.contains(where: { $0.isWhitespace }),
              !containsForbiddenScalar(inner)
        else { return false }
        // Percent-encoded control/bidi characters must not
        // sneak past the raw check. A malformed escape in
        // the inner URL is also a rejection. (Decoded
        // spaces, e.g. %20 in a filename, stay legal.)
        guard let decoded = percentDecodeStrict(inner),
              !containsForbiddenScalar(decoded)
        else { return false }

        let lowered = inner.lowercased()
        if lowered.hasPrefix("magnet:?") {
            return isValidMagnet(inner)
        }
        guard lowered.hasPrefix("http://")
                || lowered.hasPrefix("https://")
        else { return false }

        // Authority is between "://" and the first /, ?, #.
        let afterScheme = inner.drop(
            while: { $0 != ":" }
        ).dropFirst(3) // "://"
        let authority = afterScheme.prefix(
            while: { $0 != "/" && $0 != "?" && $0 != "#" }
        )
        // Any "@" in the authority means userinfo
        // (credentials), even empty. Reject.
        guard !authority.isEmpty, !authority.contains("@"),
              !authority.contains("%")
        else { return false }
        // Phase 32: judge the host as written in the raw
        // authority, NOT URLComponents.host: Foundation
        // IDNA-decodes xn-- punycode labels there
        // (xn--mnchen-3ya -> münchen), so an ASCII check
        // on the decoded host rejects exactly the honest
        // punycode spelling this parser wants to accept.
        // The returned urlString is `inner` verbatim, so
        // the xn-- form is preserved exactly. Userinfo
        // is already rejected above (the "@" check), so
        // the raw host is the authority minus port / IPv6
        // brackets. Raw non-ASCII (IDN) hosts reject;
        // control/bidi scalars are already rejected raw
        // and percent-encoded above.
        guard let rawHost = validatedRawHost(
                  String(authority)
              ),
              rawHost.unicodeScalars
                  .allSatisfy({ $0.isASCII }),
              let components = URLComponents(string: inner),
              let decodedHost = components.host,
              !decodedHost.isEmpty,
              components.user == nil,
              components.password == nil
        else { return false }
        // Phase 32 media SSRF gate (see header), on the
        // host as written. Also classify the decoded
        // host when it is pure ASCII: a punycode label
        // decoding to an all-ASCII private name/IP must
        // not slip past by being spelled xn--. A
        // non-ASCII decoded host is the normal IDN case;
        // its raw form was classified here (suffixes
        // like .local stay visible in the raw spelling).
        if mediaHint {
            guard isPublicHost(rawHost) else {
                return false
            }
            if decodedHost.unicodeScalars
                   .allSatisfy({ $0.isASCII }),
               !isPublicHost(decodedHost) {
                return false
            }
        }
        return true
    }

    /// Public-host classification for the media gate.
    /// Duplicated policy (this target is dependency-
    /// free): keep in sync with FluxoraMedia's
    /// `MediaHostSafety` / FluxoraTorrent's
    /// `TorrentHostSafety`. Hostnames are classified as
    /// written; DNS rebinding and yt-dlp redirects are
    /// residual risk the confirmation sheet mitigates.
    private static func isPublicHost(
        _ rawHost: String
    ) -> Bool {
        var host = rawHost.lowercased()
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
        let labels = host.split(separator: ".")
        if !labels.isEmpty,
           labels.allSatisfy(isNumericLabel) {
            return false
        }
        return true
    }

    private static func isNumericLabel(
        _ label: Substring
    ) -> Bool {
        if label.hasPrefix("0x") {
            let digits = label.dropFirst(2)
            return !digits.isEmpty
                && digits.allSatisfy { $0.isHexDigit }
        }
        return !label.isEmpty
            && label.allSatisfy { $0.isNumber }
    }

    private static func isPublicIPv4(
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

    private static func isPublicIPv6(
        _ host: String
    ) -> Bool {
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
            return false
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
        if first == 0x2001, groups[1] == 0 { return false }
        if first == 0x0064, groups[1] == 0xFF9B,
           groups[2] == 1 { return false }
        if first == 0x2002 {
            return isPublicIPv4((
                UInt8(groups[1] >> 8), UInt8(groups[1] & 0xFF),
                UInt8(groups[2] >> 8), UInt8(groups[2] & 0xFF)
            ))
        }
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

    /// Authority = host[:port] or [IPv6][:port]. Checked
    /// manually because URLComponents silently drops a
    /// non-numeric port instead of failing. Percent signs
    /// (zone IDs, encoded hosts) are already rejected by
    /// the caller. Returns the host exactly as written
    /// (port and IPv6 brackets stripped) for the caller's
    /// ASCII / public-host checks — see isValidInner for
    /// why the decoded URLComponents.host must not be
    /// used for those.
    private static func validatedRawHost(
        _ authority: String
    ) -> String? {
        var hostPart = authority[...]
        var portPart: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]"),
                  close > authority.index(after: authority.startIndex)
            else { return nil }
            hostPart = authority[
                authority.index(after: authority.startIndex)
                    ..< close
            ]
            let rest = authority[authority.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":") else { return nil }
                portPart = rest.dropFirst()
            }
        } else if let colon = authority.firstIndex(of: ":") {
            hostPart = authority[..<colon]
            portPart = authority[authority.index(after: colon)...]
            // A second colon means a bare (unbracketed)
            // IPv6 literal or garbage: reject.
            guard !portPart!.contains(":") else { return nil }
        }
        guard !hostPart.isEmpty else { return nil }
        if let portPart {
            guard !portPart.isEmpty,
                  portPart.allSatisfy({ $0.isNumber }),
                  let port = Int(portPart),
                  (1...65535).contains(port)
            else { return nil }
        }
        return String(hostPart)
    }

    /// Magnet shape check mirroring FluxoraTorrent's
    /// `MagnetLinkParser` acceptance (v1 btih only), kept
    /// dependency-free here. Tracker/display-name policy
    /// stays downstream; this only proves the link carries
    /// exactly the kind of info-hash the torrent engine
    /// accepts, and no other `xt=` topic.
    private static func isValidMagnet(_ inner: String) -> Bool {
        let query = inner.dropFirst("magnet:?".count)
        guard !query.isEmpty else { return false }
        var sawBtih = false
        var xtCount = 0
        for item in query.split(
            separator: "&", omittingEmptySubsequences: false
        ) {
            guard let eq = item.firstIndex(of: "=") else {
                return false
            }
            let name = String(item[..<eq]).lowercased()
            let rawValue = String(item[item.index(after: eq)...])
            guard name == "xt" else { continue }
            // Phase 32: exactly one xt= topic, period.
            xtCount += 1
            guard xtCount == 1 else { return false }
            guard let value = percentDecodeStrict(rawValue)
            else { return false }
            let topic = value.lowercased()
            guard topic.hasPrefix("urn:btih:") else {
                // btmh (v2) or any other xt topic: reject.
                return false
            }
            let hash = String(value.dropFirst("urn:btih:".count))
            guard isValidInfoHash(hash) else { return false }
            sawBtih = true
        }
        return sawBtih
    }

    private static func isValidInfoHash(_ hash: String) -> Bool {
        if hash.count == 40 {
            return hash.allSatisfy { $0.isHexDigit }
        }
        if hash.count == 32 {
            // Base32 alphabet A-Z2-7 (either case).
            return hash.allSatisfy {
                ("A"..."Z").contains($0)
                    || ("a"..."z").contains($0)
                    || ("2"..."7").contains($0)
            }
        }
        return false
    }

    // MARK: - Character / encoding helpers

    /// C0/C1 controls, DEL, and bidi/format characters
    /// that can make a displayed URL lie about its target.
    private static func containsForbiddenScalar(
        _ string: String
    ) -> Bool {
        string.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x00...0x1F, 0x7F...0x9F,
                 0x00AD, 0x061C,
                 0x200B...0x200F,
                 0x2028, 0x2029,
                 0x202A...0x202E,
                 0x2060, 0x2066...0x2069,
                 0xFEFF:
                return true
            default:
                return false
            }
        }
    }

    /// Strict percent-decoding: every `%` must be followed
    /// by two hex digits and the result must be valid
    /// UTF-8. `+` stays a literal plus.
    private static func percentDecodeStrict(
        _ string: String
    ) -> String? {
        let bytes = Array(string.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%") {
                guard i + 2 < bytes.count,
                      let hi = hexValue(bytes[i + 1]),
                      let lo = hexValue(bytes[i + 2])
                else { return nil }
                out.append(hi << 4 | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(bytes: out, encoding: .utf8)
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"):
            return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"):
            return byte - UInt8(ascii: "A") + 10
        default:
            return nil
        }
    }
}
