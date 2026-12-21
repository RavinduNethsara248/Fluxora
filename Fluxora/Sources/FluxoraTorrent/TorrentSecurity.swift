import Darwin
import Foundation

// Phase 22 (M1/M3/M8): host classification, redirect
// revalidation, and capped streaming fetch for the torrent
// engine. Duplicated in FluxoraDiscover (independent
// targets, no shared dependency); keep the policies in sync
// with FluxoraEngine's RedirectValidator. FluxoraTorrent
// does not import FluxoraEngine (independent targets), so
// the Phase 23 resolved-host check below is implemented
// here rather than shared.
//
// Phase 23: hosts are validated as written AND, for the
// remote-.torrent fetch, as resolved (getaddrinfo): a
// public initial URL may not resolve — initially or on a
// redirect hop — to a non-public address; a non-public
// initial (user-typed LAN link) may resolve only to
// public addresses or its own class. Residual risk:
// URLSession re-resolves when connecting, so a TTL-0
// rebinding answer can still differ between this check
// and the connection (TOCTOU). This catches static
// private records and redirect-to-internal-name; it is
// not connection pinning.

/// Address class of a host, for the redirect same-class
/// rule and tracker/web-seed filtering.
public enum TorrentHostSafety {
    enum HostClass: Equatable {
        case loopback
        case privateNetwork
        case linkLocal
        case otherNonPublic
        case publicHost
    }

    /// True only for a host that is plainly public: not
    /// loopback/private/link-local/reserved, not localhost
    /// or an mDNS/internal name, and not a non-canonical
    /// numeric IP spelling.
    public static func isPublicHost(_ host: String) -> Bool {
        hostClass(host: host) == .publicHost
    }

    public static func isPrivateOrLoopbackHost(
        _ host: String
    ) -> Bool {
        hostClass(host: host) != .publicHost
    }

    static func hostClass(host rawHost: String) -> HostClass {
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
        // Phase 32: raw non-ASCII (IDN) hosts fail closed;
        // the punycode `xn--` spelling is the reviewable
        // one a tracker should carry.
        guard !host.isEmpty,
              host.unicodeScalars.allSatisfy({ $0.isASCII })
        else { return .otherNonPublic }
        if host == "localhost"
            || host.hasSuffix(".localhost") {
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
        // All-numeric/hex dotted forms that are not a
        // strict dotted quad (127.1, 0177.0.0.1,
        // 0x7f.0.0.1, 1.2.3.4.5) are inet_aton spellings
        // some resolvers accept; fail closed instead of
        // guessing their meaning (Phase 32: hex labels
        // included — previously `0x7f.0.0.1` classified
        // public).
        let labels = host.split(separator: ".")
        if !labels.isEmpty,
           labels.allSatisfy(isNumericLabel) {
            return .otherNonPublic
        }
        return .publicHost
    }

    /// Decimal or 0x-hex label, as inet_aton accepts.
    static func isNumericLabel(_ label: Substring) -> Bool {
        if label.hasPrefix("0x") {
            let digits = label.dropFirst(2)
            return !digits.isEmpty
                && digits.allSatisfy { $0.isHexDigit }
        }
        return !label.isEmpty
            && label.allSatisfy { $0.isNumber }
    }

    /// True for an IP literal (v4 dotted/integer spelling
    /// or anything containing `:` for v6): resolution
    /// cannot change its class, so the resolved-host
    /// check may skip DNS for it.
    static func isIPLiteral(_ host: String) -> Bool {
        host.contains(":") || parseIPv4(
            host.lowercased()
                .trimmingCharacters(in: .whitespaces)
        ) != nil
    }

    static func ipv4Class(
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
        // multicast/reserved 224/4+.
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

    /// Strict dotted quad, plus single-integer decimal/hex
    /// forms (2130706433, 0x7f000001). Leading-zero octets
    /// are rejected here and caught by the all-numeric
    /// fail-closed rule in `hostClass`.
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

    private static func ipv6Class(_ host: String) -> HostClass {
        // IPv4-embedded tail: ::ffff:127.0.0.1, ::127.0.0.1.
        if let lastColon = host.lastIndex(of: ":") {
            let tail = String(
                host[host.index(after: lastColon)...]
            )
            if tail.contains("."), let ipv4 = parseIPv4(tail) {
                let head = String(
                    host[host.startIndex..<lastColon]
                )
                if head == "::ffff" || head == "::"
                    || head.isEmpty {
                    return ipv4Class(ipv4)
                }
                // NAT64 64:ff9b::a.b.c.d embeds the target.
                if head == "64:ff9b::" || head == "64:ff9b:" {
                    return ipv4Class(ipv4)
                }
            }
        }
        guard let groups = parseIPv6Groups(host) else {
            return .otherNonPublic // fail closed
        }
        return ipv6Class(groups: groups)
    }

    /// Classifies 8 parsed IPv6 groups (also used for
    /// getaddrinfo results, Phase 23).
    static func ipv6Class(groups: [UInt16]) -> HostClass {
        guard groups.count == 8 else {
            return .otherNonPublic // fail closed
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
        // Teredo 2001:0000::/32 and local-use NAT64
        // 64:ff9b:1::/48 embed/obscure an IPv4 target
        // (Phase 32).
        if first == 0x2001, groups[1] == 0 {
            return .otherNonPublic
        }
        if first == 0x0064, groups[1] == 0xFF9B,
           groups[2] == 1 {
            return .otherNonPublic
        }
        // 6to4 2002::/16 embeds an IPv4 in groups 1-2
        // (Phase 32; previously classified public, so a
        // tracker at 2002:7f00:1:: reached loopback).
        if first == 0x2002 {
            return ipv4Class((
                UInt8(groups[1] >> 8), UInt8(groups[1] & 0xFF),
                UInt8(groups[2] >> 8), UInt8(groups[2] & 0xFF)
            ))
        }
        // ::ffff:a.b.c.d in pure hex groups, NAT64, and
        // deprecated IPv4-compatible ::a.b.c.d.
        let mapped = groups[0..<5].allSatisfy { $0 == 0 }
            && groups[5] == 0xFFFF
        let compatible = groups[0..<6].allSatisfy { $0 == 0 }
        let nat64 = groups[0] == 0x0064 && groups[1] == 0xFF9B
            && groups[2..<6].allSatisfy { $0 == 0 }
        if mapped || compatible || nat64 {
            return ipv4Class((
                UInt8(groups[6] >> 8), UInt8(groups[6] & 0xFF),
                UInt8(groups[7] >> 8), UInt8(groups[7] & 0xFF)
            ))
        }
        return .publicHost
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

/// Phase 22 (M3): redirect hop revalidation, mirroring
/// FluxoraEngine's RedirectValidator policy.
enum TorrentRedirectPolicy {
    static func allowsRedirect(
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
        let targetClass = TorrentHostSafety.hostClass(host: host)
        if targetClass == .publicHost { return true }
        guard let initialHost = initial.host else {
            return false
        }
        return TorrentHostSafety.hostClass(host: initialHost)
            == targetClass
    }

    /// Initial URL sanity for a user-supplied fetch: http(s),
    /// a host, and no embedded credentials. A private/LAN
    /// initial host is allowed (the user typed it); the
    /// redirect rule then keeps hops in the same class.
    static func isAcceptableInitial(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return false }
        return url.user == nil && url.password == nil
    }

    /// Phase 23: `allowsRedirect` plus the resolved-host
    /// check. The redirect target's name is resolved
    /// synchronously (getaddrinfo) on the session's
    /// delegate queue — this session serves one fetch, so
    /// blocking its queue for one lookup is acceptable;
    /// IP literals skip DNS entirely. An unresolvable
    /// target fails closed (URLSession would fail the
    /// hop anyway). `allowsRedirect` itself stays pure
    /// so its policy tests need no network.
    static func allowsResolvedRedirect(
        from: URL,
        to: URL,
        initial: URL
    ) -> Bool {
        guard allowsRedirect(from: from, to: to, initial: initial),
              let host = to.host,
              let initialHost = initial.host
        else { return false }
        if TorrentHostSafety.isIPLiteral(host) {
            return true
        }
        let classes = TorrentHostResolver
            .resolvedClasses(forHost: host)
        return TorrentResolvedHostPolicy.allows(
            resolvedClasses: classes,
            initialClass: TorrentHostSafety.hostClass(
                host: initialHost
            )
        )
    }
}

/// Phase 23 pure resolved-host policy (unit-tested):
/// every resolved address must be public, or in the same
/// class as the initial URL's host (the redirect
/// same-class rule applied to DNS answers). A public
/// initial therefore blocks any private/loopback answer;
/// a user-typed LAN initial keeps working. An empty
/// answer list never allows (Phase 32: initial check
/// fails closed too).
enum TorrentResolvedHostPolicy {
    static func allows(
        resolvedClasses: [TorrentHostSafety.HostClass],
        initialClass: TorrentHostSafety.HostClass
    ) -> Bool {
        guard !resolvedClasses.isEmpty else { return false }
        return resolvedClasses.allSatisfy {
            $0 == .publicHost || $0 == initialClass
        }
    }
}

/// Phase 23: getaddrinfo resolution + classification.
/// Blocking; callers run it off the main/cooperative
/// threads (initial check) or on the dedicated fetch
/// session's delegate queue (redirect hops).
enum TorrentHostResolver {
    /// Seconds the initial-URL resolved check may take
    /// before failing closed (below).
    static let initialResolveTimeoutSeconds: TimeInterval = 5

    /// Address classes a host name resolves to, in
    /// resolver order (duplicates possible). Empty on
    /// resolver failure.
    static func resolvedClasses(
        forHost host: String
    ) -> [TorrentHostSafety.HostClass] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0,
              let first = result
        else { return [] }
        defer { freeaddrinfo(first) }
        var classes: [TorrentHostSafety.HostClass] = []
        var pointer: UnsafeMutablePointer<addrinfo>? = first
        while let current = pointer {
            if let address = current.pointee.ai_addr {
                if current.pointee.ai_family == AF_INET {
                    let sin = address.withMemoryRebound(
                        to: sockaddr_in.self, capacity: 1
                    ) { $0.pointee }
                    // s_addr bytes are network order; on
                    // little-endian Macs the low byte is
                    // the first octet.
                    let raw = sin.sin_addr.s_addr
                    classes.append(
                        TorrentHostSafety.ipv4Class((
                            UInt8(raw & 0xFF),
                            UInt8((raw >> 8) & 0xFF),
                            UInt8((raw >> 16) & 0xFF),
                            UInt8((raw >> 24) & 0xFF)
                        ))
                    )
                } else if current.pointee.ai_family
                    == AF_INET6 {
                    let sin6 = address.withMemoryRebound(
                        to: sockaddr_in6.self, capacity: 1
                    ) { $0.pointee }
                    var addr6 = sin6.sin6_addr
                    let bytes = withUnsafeBytes(
                        of: &addr6
                    ) { Array($0) }
                    if bytes.count == 16 {
                        var groups: [UInt16] = []
                        for index in stride(
                            from: 0, to: 16, by: 2
                        ) {
                            groups.append(
                                UInt16(bytes[index]) << 8
                                    | UInt16(bytes[index + 1])
                            )
                        }
                        classes.append(
                            TorrentHostSafety.ipv6Class(
                                groups: groups
                            )
                        )
                    }
                }
            }
            pointer = current.pointee.ai_next
        }
        return classes
    }

    /// Resolved-host check for the initial fetch URL.
    /// Runs getaddrinfo on a background queue with a
    /// timeout. Phase 32: fails CLOSED on resolver
    /// failure/timeout (empty answer) — a name that
    /// cannot be verified is not fetched; the user can
    /// retry. (Previously fail-open, which let a
    /// rebinding name through exactly when DNS behaved
    /// unusually.) IP literals skip DNS (written class
    /// already validated). Residual TOCTOU: URLSession
    /// re-resolves at connect time; no pinning hook.
    static func allowsInitialResolvedHost(
        _ url: URL
    ) async -> Bool {
        guard let host = url.host, !host.isEmpty,
              !TorrentHostSafety.isIPLiteral(host)
        else { return true }
        let initialClass = TorrentHostSafety.hostClass(
            host: host
        )
        return await withCheckedContinuation { continuation in
            let box = TorrentResumeOnceBox<Bool>(continuation)
            DispatchQueue.global(qos: .utility).async {
                let classes = resolvedClasses(forHost: host)
                box.resume(
                    TorrentResolvedHostPolicy.allows(
                        resolvedClasses: classes,
                        initialClass: initialClass
                    )
                )
            }
            DispatchQueue.global().asyncAfter(
                deadline: .now()
                    + initialResolveTimeoutSeconds
            ) {
                // Fail closed on timeout (see above); the
                // abandoned lookup finishes on its own.
                box.resume(false)
            }
        }
    }
}

/// Phase 22 (M8): streaming fetch with a hard byte cap and
/// redirect revalidation. The body is accumulated chunk by
/// chunk and the task is cancelled the moment the cap is
/// exceeded, so a hostile or broken server cannot make the
/// app buffer an unbounded response.
///
/// `@unchecked Sendable` justification: delegate callbacks
/// arrive on the session's serial delegate queue, and every
/// shared field is additionally guarded by `lock`; the
/// continuation is resumed exactly once (`resumed` gate).
final class TorrentCappedFetchDelegate: NSObject,
    URLSessionDataDelegate, @unchecked Sendable
{
    struct Result: Sendable {
        let data: Data
        let statusCode: Int?
    }

    private let initialURL: URL
    private let maxBytes: Int
    private let capError: @Sendable () -> Error
    private let redirectError: @Sendable () -> Error

    private let lock = NSLock()
    private var data = Data()
    private var statusCode: Int?
    private var failure: Error?
    private var task: URLSessionDataTask?
    private var continuation:
        CheckedContinuation<Result, Error>?
    private var resumed = false

    init(
        initialURL: URL,
        maxBytes: Int,
        capError: @escaping @Sendable () -> Error,
        redirectError: @escaping @Sendable () -> Error
    ) {
        self.initialURL = initialURL
        self.maxBytes = maxBytes
        self.capError = capError
        self.redirectError = redirectError
        super.init()
    }

    func run(
        request: URLRequest,
        configuration: URLSessionConfiguration
    ) async throws -> Result {
        let session = URLSession(
            configuration: configuration,
            delegate: self,
            delegateQueue: nil
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<
                    Result, Error
                >) in
                lock.lock()
                self.continuation = continuation
                let dataTask = session.dataTask(with: request)
                task = dataTask
                lock.unlock()
                dataTask.resume()
            }
        } onCancel: {
            self.lock.lock()
            let running = self.task
            self.lock.unlock()
            running?.cancel()
        }
    }

    private func recordFailure(_ error: Error) {
        lock.lock()
        if failure == nil { failure = error }
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let from = response.url
            ?? task.currentRequest?.url ?? initialURL
        guard let to = request.url,
              TorrentRedirectPolicy.allowsResolvedRedirect(
                  from: from, to: to, initial: initialURL
              )
        else {
            recordFailure(redirectError())
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (
            URLSession.ResponseDisposition
        ) -> Void
    ) {
        lock.lock()
        statusCode = (response as? HTTPURLResponse)?.statusCode
        lock.unlock()
        if response.expectedContentLength > Int64(maxBytes) {
            recordFailure(capError())
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive chunk: Data
    ) {
        lock.lock()
        data.append(chunk)
        let overCap = data.count > maxBytes
        if overCap {
            // Free the buffer; the fetch is failing anyway.
            data = Data()
        }
        lock.unlock()
        if overCap {
            recordFailure(capError())
            dataTask.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        session.finishTasksAndInvalidate()
        lock.lock()
        guard !resumed else {
            lock.unlock()
            return
        }
        resumed = true
        let pending = continuation
        continuation = nil
        let recordedFailure = failure
        let result = Result(data: data, statusCode: statusCode)
        lock.unlock()
        if let recordedFailure {
            pending?.resume(throwing: recordedFailure)
        } else if let error {
            pending?.resume(throwing: error)
        } else {
            pending?.resume(returning: result)
        }
    }
}
