import Darwin
import Foundation

/// Phase 22 (M3): redirect revalidation for every engine
/// session (probe, sequential, segmented, resumable).
///
/// URLSession follows redirects by default with no policy: a
/// public URL could bounce the download to `file://`, to a URL
/// with embedded credentials, from https down to http, or into
/// the LAN / loopback (SSRF against local services, with the
/// response body written to disk). Every hop is now checked by
/// `validateRedirect(from:to:initial:)` in each delegate's
/// `willPerformHTTPRedirection`; a rejected hop stops the
/// redirect chain and the 3xx response itself surfaces through
/// the existing status handling (no body is ever written).
///
/// Policy:
/// - scheme must stay http or https;
/// - no userinfo (`user:pass@host`) on any hop;
/// - no https -> http downgrade;
/// - a loopback/private/link-local target is allowed only when
///   the *initial* URL was in the same class (so downloading
///   from a LAN/loopback server the user typed still works,
///   including its redirects, but a public URL can never bounce
///   inward). Classes: loopback, private, link-local, other
///   non-public (0.0.0.0/8, ::); public targets are always
///   allowed by this rule.
///
/// Phase 23 adds DNS-rebinding defense on top: before a
/// transfer starts, and again on every redirect hop to a
/// named host, the host is resolved with `getaddrinfo` and
/// every returned address is classified; a name that
/// resolves to a non-public address is blocked unless the
/// initial URL was a same-class non-public literal (the
/// user typed a LAN/loopback address themselves). A
/// user-typed *hostname* that resolves privately (e.g.
/// `nas.lan`) is therefore blocked too — indistinguishable
/// from rebinding; use the IP literal or a `.local` name.
/// Residual risk (TOCTOU): URLSession re-resolves when it
/// connects and offers no resolve-then-pin hook, so a
/// TTL-0 attacker can still flip answers between our
/// check and the connect. This shrinks the window from
/// "always" to "one race", it does not close it.
public enum RedirectValidator {
    /// Address class of a host, for the same-class rule.
    enum HostClass: Equatable {
        case loopback
        case privateNetwork
        case linkLocal
        case otherNonPublic
        case publicHost
    }

    /// True for loopback, private, link-local, and other
    /// non-public hosts: IPv4 10/8, 172.16/12, 192.168/16,
    /// 127/8, 169.254/16, 0/8; IPv6 ::1, ::, fe80::/10,
    /// fc00::/7, and IPv4-mapped forms of the above;
    /// `localhost`, `*.localhost`, and `*.local` names.
    /// Non-canonical IPv4 spellings a resolver would accept
    /// (single decimal/hex integer, e.g. `2130706433`,
    /// `0x7f000001`) are recognized too.
    public static func isPrivateOrLoopback(host: String) -> Bool {
        hostClass(host: host) != .publicHost
    }

    /// Whether one redirect hop may be followed.
    /// - Parameters:
    ///   - from: URL that answered with the redirect.
    ///   - to: proposed redirect target.
    ///   - initial: URL the user/engine originally requested;
    ///     its host class decides whether non-public targets
    ///     are acceptable at all.
    public static func validateRedirect(
        from: URL,
        to: URL,
        initial: URL
    ) -> Bool {
        guard let scheme = to.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = to.host, !host.isEmpty
        else { return false }
        if to.user != nil || to.password != nil {
            return false
        }
        if from.scheme?.lowercased() == "https",
           scheme == "http" {
            return false
        }
        let targetClass = hostClass(host: host)
        if targetClass == .publicHost {
            return true
        }
        guard let initialHost = initial.host else { return false }
        return hostClass(host: initialHost) == targetClass
    }

    /// `url` with any userinfo removed. Applied to every
    /// finalURL before it is returned or persisted, so
    /// credentials a server tried to smuggle through a
    /// redirect never land in the database or history. (The
    /// redirect itself is rejected above; this is defense in
    /// depth for URLs that arrive by other paths.)
    public static func strippingUserinfo(_ url: URL) -> URL {
        guard url.user != nil || url.password != nil,
              var components = URLComponents(
                  url: url, resolvingAgainstBaseURL: false
              )
        else { return url }
        components.user = nil
        components.password = nil
        return components.url ?? url
    }


    // MARK: DNS rebinding (Phase 23)

    /// Outcome of resolving a URL's host and classifying
    /// every answer. `resolutionFailed` is kept distinct
    /// from `blockedNonPublic` so callers can surface a
    /// transient network error (retryable, record stays
    /// resumable) instead of a hard policy rejection.
    public enum ResolvedHostDecision: Sendable, Equatable {
        case allowed
        case blockedNonPublic
        case resolutionFailed
    }

    /// True when `url` may be fetched given `initialURL`:
    /// literal/local hosts by class, named hosts only when
    /// every resolved address is public — or, when the
    /// initial URL was a non-public literal, every
    /// non-public answer is in that same class. Resolution
    /// runs off the caller's executor (getaddrinfo blocks).
    /// This is the API other fetch paths (torrent .torrent
    /// fetch, media) should call before connecting.
    public static func validateResolvedHost(
        url: URL,
        initialURL: URL
    ) async -> Bool {
        await resolvedHostDecision(
            url: url, initialURL: initialURL
        ) == .allowed
    }

    /// Phase 34 (H2): throwing pre-connect gate for
    /// transfer paths that open a fresh connection per
    /// attempt (segmented/resumable parts, retries).
    /// The probe-time gate does not cover a part
    /// connection opened minutes later after backoff:
    /// DNS may have flipped inward in between. Call at
    /// the top of every attempt, before creating the
    /// session/task. Literal/local hosts decide
    /// synchronously (no resolver, no queue hop);
    /// named hosts resolve off-executor as in
    /// `resolvedHostDecision(url:initialURL:)`.
    /// Throws `.invalidURL` for a blocked host (hard
    /// policy rejection, never retryable) and
    /// `.network` for resolution failure (transient).
    public static func requireResolvedHost(
        url: URL,
        initialURL: URL
    ) async throws {
        let decision: ResolvedHostDecision
        if let host = url.host,
           !needsResolution(host: host) {
            // Literal/local: the synchronous core never
            // invokes the resolver on this path.
            decision = resolvedHostDecision(
                url: url,
                initialURL: initialURL,
                resolver: { _ in
                    throw HostResolver.ResolutionError
                        .noAddresses(host: host)
                }
            )
        } else {
            decision = await resolvedHostDecision(
                url: url, initialURL: initialURL
            )
        }
        switch decision {
        case .allowed:
            return
        case .blockedNonPublic:
            throw DownloadError.invalidURL(
                "host \(url.host ?? "?") resolves to a "
                    + "non-public address; refusing to "
                    + "connect (use the IP literal or a "
                    + ".local name for LAN servers)"
            )
        case .resolutionFailed:
            throw DownloadError.network(
                "could not resolve host \(url.host ?? "?")"
            )
        }
    }

    /// Async decision; see `validateResolvedHost`.
    public static func resolvedHostDecision(
        url: URL,
        initialURL: URL
    ) async -> ResolvedHostDecision {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: resolvedHostDecision(
                        url: url,
                        initialURL: initialURL,
                        resolver: HostResolver.resolve
                    )
                )
            }
        }
    }

    /// Synchronous core with an injectable resolver
    /// (tests pass canned answers; production passes
    /// `HostResolver.resolve`). Blocking: never call on
    /// the main actor or a cooperative-pool thread.
    public static func resolvedHostDecision(
        url: URL,
        initialURL: URL,
        resolver: @Sendable (String) throws -> [String]
    ) -> ResolvedHostDecision {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil
        else { return .blockedNonPublic }

        let initialClass = initialURL.host.map {
            hostClass(host: $0)
        } ?? .publicHost

        // Literal / localhost / .local hosts need no DNS:
        // the written class is the connected class.
        if !needsResolution(host: host) {
            let targetClass = hostClass(host: host)
            if targetClass == .publicHost
                || targetClass == initialClass {
                return .allowed
            }
            return .blockedNonPublic
        }

        let addresses: [String]
        do {
            addresses = try resolver(host)
        } catch {
            return .resolutionFailed
        }
        guard !addresses.isEmpty else {
            return .resolutionFailed
        }
        for address in addresses {
            let addressClass = hostClass(host: address)
            if addressClass == .publicHost {
                continue
            }
            // A non-public answer is acceptable only when
            // the user started from a same-class literal.
            // A named initial host classifies public here,
            // so a name resolving inward always blocks —
            // including on the initial URL itself.
            if addressClass != initialClass {
                return .blockedNonPublic
            }
        }
        return .allowed
    }

    /// Whether `host` is a DNS name whose answers must be
    /// checked (as opposed to an IP literal or a
    /// localhost/mDNS name classified as written).
    static func needsResolution(host rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") {
            host = String(host.dropLast())
        }
        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host.hasSuffix(".local")
            || host.hasSuffix(".internal")
            || host.hasSuffix(".home.arpa") {
            return false
        }
        if host.contains(":") {
            return false // IPv6 literal (or malformed: the
            // classifier fails closed on it)
        }
        if parseIPv4(host) != nil {
            return false
        }
        // Numeric spellings the classifier fails closed on
        // must not reach the resolver either: getaddrinfo
        // would happily interpret 0177.0.0.1 as loopback.
        let labels = host.split(separator: ".")
        if !labels.isEmpty, labels.allSatisfy(isNumericLabel) {
            return false
        }
        return true
    }

    // MARK: Host classification

    static func hostClass(host rawHost: String) -> HostClass {
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        // Strip an IPv6 zone identifier (fe80::1%25en0 / %en0).
        if let percent = host.firstIndex(of: "%") {
            host = String(host[host.startIndex..<percent])
        }
        if host.hasSuffix(".") {
            host = String(host.dropLast())
        }
        if host == "localhost" || host.hasSuffix(".localhost") {
            return .loopback
        }
        if host.hasSuffix(".local")
            || host.hasSuffix(".internal")
            || host.hasSuffix(".home.arpa") {
            return .privateNetwork
        }
        if let ipv4 = parseIPv4(host) {
            return ipv4Class(ipv4)
        }
        if host.contains(":") {
            return ipv6Class(host)
        }
        // Phase 23: all-numeric dotted forms that are not a
        // strict dotted quad (127.1, 0177.0.0.1, 0x7f.0.0.1,
        // 1.2.3.4.5) are inet_aton spellings some resolvers
        // accept with a different meaning than they appear
        // to have; fail closed instead of guessing.
        let labels = host.split(separator: ".")
        if !labels.isEmpty, labels.allSatisfy(isNumericLabel) {
            return .otherNonPublic
        }
        return .publicHost
    }

    private static func ipv4Class(
        _ octets: (UInt8, UInt8, UInt8, UInt8)
    ) -> HostClass {
        let (a, b) = (octets.0, octets.1)
        if a == 127 { return .loopback }
        if a == 10 { return .privateNetwork }
        if a == 172, (16...31).contains(b) {
            return .privateNetwork
        }
        if a == 192, b == 168 { return .privateNetwork }
        if a == 100, (64...127).contains(b) {
            return .privateNetwork // CGNAT shared space
        }
        if a == 169, b == 254 { return .linkLocal }
        // 0/8, 192.0.0/24 + TEST-NET-1 (192.0.2/24),
        // TEST-NET-2 (198.51.100/24), TEST-NET-3
        // (203.0.113/24), benchmarking 198.18/15,
        // multicast/reserved 224/4+ (Phase 23: aligned
        // with FluxoraDiscover's classifier).
        if a == 0
            || (a == 192 && b == 0
                && (octets.2 == 0 || octets.2 == 2))
            || (a == 198 && b == 51 && octets.2 == 100)
            || (a == 203 && b == 0 && octets.2 == 113)
            || (a == 198 && (18...19).contains(b))
            || a >= 224 {
            return .otherNonPublic
        }
        return .publicHost
    }

    /// Decimal or 0x-hex label, as inet_aton accepts.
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

    /// Parses dotted-quad IPv4, plus the single-integer forms
    /// (decimal or 0x-hex) that inet_aton-style resolvers
    /// accept as a whole address. Returns nil for names.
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
                      // Leading zero = octal to inet_aton
                      // (0177 == 127); reject the spelling
                      // and let the numeric-host rule fail
                      // closed on it.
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
        } else if host.count > 1, host.hasPrefix("0"),
                  host.allSatisfy({ $0.isNumber }) {
            // Phase 34 (H1): a leading zero makes the
            // single integer OCTAL to inet_aton-style
            // resolvers (01200000001 == 10.0.0.1), while
            // decimal parsing reads a public address
            // (1200000001 == 71.139.202.1). Reject the
            // spelling; the all-numeric-host rule then
            // fails closed (.otherNonPublic, no DNS),
            // exactly like dotted 0177.0.0.1. (The
            // 127.0.0.1 spelling 017700000001 already
            // overflowed UInt32 decimal and failed
            // closed; shorter private forms did not.)
            value = nil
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

    private static func ipv6Class(_ host: String) -> HostClass {
        // IPv4-mapped/compatible tail: ::ffff:127.0.0.1.
        if let lastColon = host.lastIndex(of: ":") {
            let tail = String(host[host.index(after: lastColon)...])
            if tail.contains("."), let ipv4 = parseIPv4(tail) {
                let head = String(host[host.startIndex..<lastColon])
                if head == "::ffff" || head == "::" || head == ":"
                    || head.isEmpty
                    // Phase 34 (H1): IPv4-translated
                    // ::ffff:0:a.b.c.d (SIIT) embeds too.
                    || head == "::ffff:0" {
                    return ipv4Class(ipv4)
                }
                // NAT64 64:ff9b::a.b.c.d embeds the target;
                // Phase 34 (H1): so does local-use NAT64
                // 64:ff9b:1::a.b.c.d (RFC 6052 /48).
                if head == "64:ff9b::" || head == "64:ff9b:"
                    || head == "64:ff9b:1::"
                    || head == "64:ff9b:1:" {
                    return ipv4Class(ipv4)
                }
            }
        }
        guard let groups = parseIPv6Groups(host) else {
            // Unparseable colon host: treat as non-public so a
            // redirect to it needs a same-class initial URL
            // (which it will not have). Fail closed.
            return .otherNonPublic
        }
        if groups == [0, 0, 0, 0, 0, 0, 0, 1] {
            return .loopback
        }
        if groups.allSatisfy({ $0 == 0 }) {
            return .otherNonPublic
        }
        let first = groups[0]
        if (0xFE80...0xFEBF).contains(first) {
            return .linkLocal
        }
        if first & 0xFE00 == 0xFC00 {
            return .privateNetwork // unique-local fc00::/7
        }
        if first & 0xFF00 == 0xFF00 {
            return .otherNonPublic // multicast
        }
        if first == 0x2001, groups[1] == 0x0DB8 {
            return .otherNonPublic // documentation
        }
        if first == 0x0100, groups[1] == 0, groups[2] == 0,
           groups[3] == 0 {
            return .otherNonPublic // discard-only 100::/64
        }
        // 6to4 2002::/16 embeds an IPv4 in groups 1-2.
        if first == 0x2002 {
            return ipv4Class((
                UInt8(groups[1] >> 8), UInt8(groups[1] & 0xFF),
                UInt8(groups[2] >> 8), UInt8(groups[2] & 0xFF)
            ))
        }
        // Embedded-IPv4 forms in pure hex groups
        // (Phase 34, H1: the hex spellings previously
        // classified public — ::7f00:1, ::ffff:0:7f00:1
        // and 64:ff9b:1::7f00:1 are all 127.0.0.1 to a
        // translator/stack that honors them):
        // - mapped ::ffff:0:0/96
        // - translated ::ffff:0:0:0/96 (SIIT)
        // - compatible ::/96 (deprecated, still honored
        //   by some stacks; ::1/:: handled above)
        // - NAT64 well-known 64:ff9b::/96
        let mapped = groups[0..<5].allSatisfy { $0 == 0 }
            && groups[5] == 0xFFFF
        let translated = groups[0..<4].allSatisfy { $0 == 0 }
            && groups[4] == 0xFFFF && groups[5] == 0
        let compatible = groups[0..<6].allSatisfy { $0 == 0 }
        let nat64 = groups[0] == 0x0064 && groups[1] == 0xFF9B
            && groups[2..<6].allSatisfy { $0 == 0 }
        if mapped || translated || compatible || nat64 {
            return ipv4Class((
                UInt8(groups[6] >> 8), UInt8(groups[6] & 0xFF),
                UInt8(groups[7] >> 8), UInt8(groups[7] & 0xFF)
            ))
        }
        // Local-use NAT64 64:ff9b:1::/48: the prefix
        // length is operator-chosen, so the embedded
        // IPv4 may sit at bits 48-80 (groups 3-4, the
        // RFC 6052 /48 layout) or in the low 32 bits as
        // written. Fail closed on either reading: a
        // non-public candidate in either position
        // classifies the host as that candidate.
        if groups[0] == 0x0064, groups[1] == 0xFF9B,
           groups[2] == 0x0001 {
            let low = ipv4Class((
                UInt8(groups[6] >> 8), UInt8(groups[6] & 0xFF),
                UInt8(groups[7] >> 8), UInt8(groups[7] & 0xFF)
            ))
            if low != .publicHost { return low }
            return ipv4Class((
                UInt8(groups[3] >> 8), UInt8(groups[3] & 0xFF),
                UInt8(groups[4] >> 8), UInt8(groups[4] & 0xFF)
            ))
        }
        return .publicHost
    }

    /// Expands an IPv6 literal to its eight 16-bit groups,
    /// handling one `::` compression. Nil when malformed.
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
            // A second "::" is malformed.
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

/// Phase 22 (M12): strong-ETag checks. A strong ETag is a
/// quoted string not prefixed with `W/`; only strong ETags may
/// validate a resume (weak validators promise only semantic
/// equivalence, so combining recorded bytes with a fresh fetch
/// under a weak ETag could mix representations).
enum ETagValidator {
    static func isStrong(_ etag: String?) -> Bool {
        guard let etag, etag.count >= 2,
              etag.hasPrefix("\""), etag.hasSuffix("\"")
        else { return false }
        return true
    }

    /// Resume may trust recorded bytes only when the recorded
    /// ETag is strong and the probe reports the identical
    /// strong ETag. Anything else (missing, weak, changed,
    /// probe silent) means restart from scratch.
    static func resumeValidatorsMatch(
        recorded: String?,
        probe: String?
    ) -> Bool {
        guard isStrong(recorded), isStrong(probe) else {
            return false
        }
        return recorded == probe
    }
}

/// Phase 23: `getaddrinfo` wrapper. Blocking; callers
/// run it on a background queue (see
/// `RedirectValidator.resolvedHostDecision(url:initialURL:)`).
/// Uses the system resolver, so /etc/hosts and mDNS
/// answers are classified exactly as URLSession would
/// connect to them.
public enum HostResolver {
    public enum ResolutionError: Error, Sendable {
        case failed(host: String, code: Int32)
        case noAddresses(host: String)
    }

    /// All A/AAAA answers for `host` as IP literal
    /// strings, deduplicated, capped at 64. Throws on
    /// resolution failure or an empty answer set.
    public static func resolve(
        host: String
    ) throws -> [String] {
        var hints = addrinfo(
            ai_flags: 0,
            ai_family: AF_UNSPEC,
            ai_socktype: SOCK_STREAM,
            ai_protocol: IPPROTO_TCP,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &result)
        guard status == 0, let first = result else {
            throw ResolutionError.failed(
                host: host, code: status
            )
        }
        defer { freeaddrinfo(result) }

        var addresses: [String] = []
        var node: UnsafeMutablePointer<addrinfo>? = first
        while let current = node, addresses.count < 64 {
            node = current.pointee.ai_next
            guard let sockaddr = current.pointee.ai_addr
            else { continue }
            let text: String?
            switch current.pointee.ai_family {
            case AF_INET:
                var sin = sockaddr.withMemoryRebound(
                    to: sockaddr_in.self, capacity: 1
                ) { $0.pointee }
                var buffer = [CChar](
                    repeating: 0,
                    count: Int(INET_ADDRSTRLEN)
                )
                let converted = inet_ntop(
                    AF_INET, &sin.sin_addr, &buffer,
                    socklen_t(buffer.count)
                )
                text = converted != nil
                    ? String(cString: buffer) : nil
            case AF_INET6:
                var sin6 = sockaddr.withMemoryRebound(
                    to: sockaddr_in6.self, capacity: 1
                ) { $0.pointee }
                var buffer = [CChar](
                    repeating: 0,
                    count: Int(INET6_ADDRSTRLEN)
                )
                let converted = inet_ntop(
                    AF_INET6, &sin6.sin6_addr, &buffer,
                    socklen_t(buffer.count)
                )
                text = converted != nil
                    ? String(cString: buffer) : nil
            default:
                text = nil
            }
            if let text, !addresses.contains(text) {
                addresses.append(text)
            }
        }
        guard !addresses.isEmpty else {
            throw ResolutionError.noAddresses(host: host)
        }
        return addresses
    }
}

/// Minimal redirect-policy delegate for sessions that otherwise
/// need no delegate (the HEAD probe). The transfer delegates
/// implement the same check inline so their existing behavior
/// is preserved.
final class RedirectValidatingDelegate:
    NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let initialURL: URL

    init(initialURL: URL) {
        self.initialURL = initialURL
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        redirectDecision(
            response: response, task: task,
            newRequest: request, initialURL: initialURL,
            completionHandler: completionHandler
        )
    }
}

extension URLSessionTaskDelegate {
    /// Shared redirect decision for the engine's transfer
    /// delegates: follow `request` only when the hop passes
    /// `RedirectValidator` as written *and* (Phase 23) the
    /// target host's resolved addresses pass the rebinding
    /// check. Literal/local targets decide synchronously,
    /// preserving fixture timing; named targets resolve on
    /// a background queue and answer the completion
    /// handler from there, which URLSession permits.
    func redirectDecision(
        response: HTTPURLResponse,
        task: URLSessionTask,
        newRequest request: URLRequest,
        initialURL: URL,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let from = response.url
            ?? task.currentRequest?.url ?? initialURL
        guard let to = request.url,
              RedirectValidator.validateRedirect(
                  from: from, to: to, initial: initialURL
              )
        else {
            completionHandler(nil)
            return
        }
        guard let host = to.host,
              RedirectValidator.needsResolution(host: host)
        else {
            // Literal/local target: the class check above
            // already decided it.
            completionHandler(request)
            return
        }
        let completion = RedirectCompletion(
            request: request, handler: completionHandler
        )
        DispatchQueue.global(qos: .userInitiated).async {
            let decision = RedirectValidator
                .resolvedHostDecision(
                    url: to, initialURL: initialURL,
                    resolver: HostResolver.resolve
                )
            completion.handler(
                decision == .allowed ? completion.request : nil
            )
        }
    }
}

/// `@unchecked Sendable` justification: URLSession's
/// redirect completion handler may be called exactly
/// once from any queue; the box only carries it (and
/// the immutable request) to the resolver queue.
private struct RedirectCompletion: @unchecked Sendable {
    let request: URLRequest
    let handler: (URLRequest?) -> Void
}
