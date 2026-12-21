import Darwin
import Foundation

// Phase 22 (M1/M3/M8): host classification, redirect
// revalidation, and capped streaming fetch for the discover
// client. Duplicated in FluxoraTorrent (independent
// targets, no shared dependency); keep the policies in sync
// with FluxoraEngine's RedirectValidator.
//
// Phase 23: named hosts are also resolved (getaddrinfo)
// before connecting and on every redirect hop, and a
// name resolving to a non-public address is blocked.
// Residual TOCTOU: URLSession re-resolves at connect
// time with no pinning hook, so a TTL-0 flip between
// check and connect remains possible.

/// Address class of a host, for the redirect same-class
/// rule and redirect filtering.
public enum DiscoverHostSafety {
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
        // Phase 32: raw non-ASCII (IDN) hosts fail closed.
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
        // All-numeric dotted forms that are not a strict
        // dotted quad (127.1, 0177.0.0.1, 1.2.3.4.5) are
        // inet_aton spellings some resolvers accept; fail
        // closed instead of guessing their meaning.
        let labels = host.split(separator: ".")
        if !labels.isEmpty,
           labels.allSatisfy(isNumericLabel) {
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
        // Teredo / local-use NAT64 (Phase 32 sync).
        if first == 0x2001, groups[1] == 0 {
            return .otherNonPublic
        }
        if first == 0x0064, groups[1] == 0xFF9B,
           groups[2] == 1 {
            return .otherNonPublic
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
enum DiscoverRedirectPolicy {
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
        let targetClass = DiscoverHostSafety.hostClass(host: host)
        if targetClass == .publicHost { return true }
        guard let initialHost = initial.host else {
            return false
        }
        return DiscoverHostSafety.hostClass(host: initialHost)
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
final class DiscoverCappedFetchDelegate: NSObject,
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
              DiscoverRedirectPolicy.allowsRedirect(
                  from: from, to: to, initial: initialURL
              )
        else {
            recordFailure(redirectError())
            completionHandler(nil)
            return
        }
        // Phase 23 rebinding check on named targets;
        // literal/local targets were decided above.
        guard let host = to.host,
              DiscoverHostResolver.needsResolution(host: host)
        else {
            completionHandler(request)
            return
        }
        let initial = initialURL
        let completion = DiscoverRedirectCompletion(
            request: request, handler: completionHandler
        )
        DispatchQueue.global(qos: .userInitiated).async {
            [weak self] in
            let allowed = DiscoverHostResolver
                .validateResolvedHost(
                    url: to, initialURL: initial
                )
            if !allowed {
                self?.recordFailure(
                    self?.redirectError()
                        ?? DiscoverError.badResponse(
                            "blocked redirect"
                        )
                )
            }
            completion.handler(
                allowed ? completion.request : nil
            )
        }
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

/// Phase 23: identifier validation and the auto-download
/// size cap for discovery results. Identifiers come from
/// a remote search response and are interpolated into
/// archive.org URLs, so they are confined to the
/// charset Archive identifiers actually use.
public enum DiscoverSecurity {
    /// Largest resolved file the app may enqueue without
    /// asking first (4 GiB). Above this — or when the
    /// size is unknown — the confirm flow must show the
    /// resolved name/size and get explicit approval.
    public static let maxAutoBytes: Int64 =
        4 * 1024 * 1024 * 1024

    public static func needsConfirmation(
        size: Int64?
    ) -> Bool {
        guard let size, size >= 0 else { return true }
        return size > maxAutoBytes
    }

    /// Archive identifiers: ASCII letters, digits, dot,
    /// underscore, hyphen; 1-255 characters; no `..`
    /// anywhere, no leading/trailing dot. This rejects
    /// `/`, `%`, `?`, `#`, whitespace, and control
    /// characters, so a hostile search response cannot
    /// smuggle path segments or a query into the
    /// metadata/details/download URLs built from it.
    /// (Gutenberg ids are digits and pass trivially.)
    public static func isValidIdentifier(
        _ identifier: String
    ) -> Bool {
        guard !identifier.isEmpty,
              identifier.count <= 255,
              !identifier.contains(".."),
              !identifier.hasPrefix("."),
              !identifier.hasSuffix(".")
        else { return false }
        return identifier.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "A"..."Z", "a"..."z", "0"..."9",
                 ".", "_", "-":
                return true
            default:
                return false
            }
        }
    }
}

/// Phase 23 DNS-rebinding check for the discover fetch,
/// mirroring FluxoraEngine's `RedirectValidator`
/// resolved-host policy (duplicated: independent
/// targets, no shared dependency).
enum DiscoverHostResolver {
    /// Synchronous and blocking (getaddrinfo): call on a
    /// background queue. Discover initials are fixed
    /// public https hosts, so any non-public answer
    /// blocks; resolution failure also blocks
    /// (fail-closed — the fetch would fail anyway).
    static func validateResolvedHost(
        url: URL,
        initialURL: URL
    ) -> Bool {
        validateResolvedHost(
            url: url, initialURL: initialURL,
            resolver: resolve
        )
    }

    /// Core with injectable resolver for tests.
    static func validateResolvedHost(
        url: URL,
        initialURL: URL,
        resolver: @Sendable (String) throws -> [String]
    ) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil
        else { return false }
        let initialClass = initialURL.host.map {
            DiscoverHostSafety.hostClass(host: $0)
        } ?? .publicHost
        if !needsResolution(host: host) {
            let targetClass = DiscoverHostSafety
                .hostClass(host: host)
            return targetClass == .publicHost
                || targetClass == initialClass
        }
        guard let addresses = try? resolver(host),
              !addresses.isEmpty
        else { return false }
        return addresses.allSatisfy { address in
            let addressClass = DiscoverHostSafety
                .hostClass(host: address)
            return addressClass == .publicHost
                || addressClass == initialClass
        }
    }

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
            return false
        }
        let labels = host.split(separator: ".")
        if !labels.isEmpty,
           labels.allSatisfy(
               DiscoverHostSafety.isNumericLabel
           ) {
            return false
        }
        // A strict dotted quad is a literal; anything
        // else with a dot is a name. (Non-quad numeric
        // forms were excluded just above.)
        if labels.count == 4,
           labels.allSatisfy({ label in
               !label.isEmpty
                   && label.allSatisfy { $0.isNumber }
                   && !(label.count > 1
                       && label.hasPrefix("0"))
                   && (UInt16(label) ?? 256) <= 255
           }) {
            return false
        }
        return true
    }

    /// getaddrinfo answers as IP literal strings,
    /// deduplicated, capped at 64. Blocking.
    static func resolve(host: String) throws -> [String] {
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
            throw DiscoverError.badResponse(
                "could not resolve \(host)"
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
                text = inet_ntop(
                    AF_INET, &sin.sin_addr, &buffer,
                    socklen_t(buffer.count)
                ) != nil ? String(cString: buffer) : nil
            case AF_INET6:
                var sin6 = sockaddr.withMemoryRebound(
                    to: sockaddr_in6.self, capacity: 1
                ) { $0.pointee }
                var buffer = [CChar](
                    repeating: 0,
                    count: Int(INET6_ADDRSTRLEN)
                )
                text = inet_ntop(
                    AF_INET6, &sin6.sin6_addr, &buffer,
                    socklen_t(buffer.count)
                ) != nil ? String(cString: buffer) : nil
            default:
                text = nil
            }
            if let text, !addresses.contains(text) {
                addresses.append(text)
            }
        }
        guard !addresses.isEmpty else {
            throw DiscoverError.badResponse(
                "could not resolve \(host)"
            )
        }
        return addresses
    }
}

/// `@unchecked Sendable` justification: URLSession's
/// redirect completion handler may be called exactly
/// once from any queue; the box only carries it (and
/// the immutable request) to the resolver queue.
private struct DiscoverRedirectCompletion:
    @unchecked Sendable
{
    let request: URLRequest
    let handler: (URLRequest?) -> Void
}
