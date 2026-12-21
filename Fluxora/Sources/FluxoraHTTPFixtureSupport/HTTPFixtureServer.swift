import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Scenarios

/// A scenario defines how the fixture server answers requests for one
/// exact path. One configurable scenario expresses the behavior of many
/// HTTP-*/RANGE-*/RESUME-*/NET-*/ERROR-*/REDIRECT-*/DATA-* test
/// scenarios (Docs/HTTP_SCENARIOS.md) rather than one endpoint per case.
///
/// Request ordinals below are 1-based per path: the first request a
/// scenario receives has ordinal 1.
public struct FixtureScenario: Sendable {
    public enum Behavior: Sendable {
        /// Standards-compliant serving, including byte ranges.
        case normal
        /// Range requests are ignored (200 full body) and range
        /// support is not advertised.
        case rangeIgnored
        /// Range requests are ignored (200 full body) even though
        /// `Accept-Ranges: bytes` is advertised. Deliberately
        /// inconsistent fixture.
        case rangeAdvertisedButIgnored
        /// Ranges work (206) but `Accept-Ranges` is not advertised.
        case rangeSupportedNotAdvertised
        /// Deliberately invalid: Content-Range start and end are both
        /// one greater than the slice actually sent.
        case wrongRangeStart
        /// Deliberately invalid: Content-Range end is one less than
        /// the slice actually sent.
        case wrongRangeEnd
        /// Deliberately invalid: Content-Range total is one greater
        /// than the real fixture size.
        case wrongTotalSize
        /// Deliberately invalid: 206 response with no Content-Range.
        case partialMissingContentRange
        /// Always answer with this HTTP status and an empty body.
        case httpError(Int)
        /// Always answer 429 with a Retry-After header.
        case rateLimited(retryAfter: RetryAfter)
        /// Answer 429 with Retry-After for the first `n` requests,
        /// then serve normally.
        case rateLimitedFirst(n: Int, retryAfter: RetryAfter)
        /// Redirect to another path on this same loopback server.
        /// `toPath` must be a path ("/target"); absolute URLs are
        /// refused so fixtures can never point off-loopback.
        case redirect(status: Int, toPath: String)
        /// Representation change: requests with ordinal <= afterRequests
        /// serve `fixture.version`; later requests serve version + 1
        /// at the same size (and therefore a different ETag).
        case versionSwitch(afterRequests: Int)
        /// Representation change: requests with ordinal <= afterRequests
        /// serve `fixture.size`; later requests serve `newSize` bytes
        /// of the same seed/version stream.
        case sizeSwitch(afterRequests: Int, newSize: Int64)
        /// Last-Modified changes after `afterRequests` requests;
        /// content itself is unchanged.
        case lastModifiedSwitch(afterRequests: Int, first: String, second: String)
        /// Deliberately invalid: Content-Length declares
        /// size + extraBytes, only size bytes are sent, then the
        /// connection closes (truncated body).
        case declaredLengthGreater(extraBytes: Int64)
        /// 200 with an HTML body and text/html content type instead
        /// of the fixture bytes.
        case htmlInsteadOfContent
        /// Body streamed in `chunkSize` pieces with `delayMS` between
        /// pieces. If `disconnectAfterBytes` is set, the connection
        /// closes once at least that many body bytes were sent.
        case streaming(chunkSize: Int, delayMS: Int, disconnectAfterBytes: Int64?)
        /// Headers declare the full size, `afterBytes` body bytes are
        /// sent, then the connection closes (premature disconnect).
        case disconnect(afterBytes: Int64)
        /// Range-aware truncation: a range request gets 206 with
        /// Content-Length equal to the range length but only
        /// `afterBytes` of the range body, then close. Without a
        /// Range header this behaves like `disconnect`.
        case truncatedPartial(afterBytes: Int64)
        /// A partial header block is sent (no terminating blank line)
        /// and the connection closes.
        case closeBeforeHeaders
        /// Sleep `delayMS`, then serve normally (slow first response).
        case delayed(delayMS: Int)
        /// Headers and `afterBytes` body bytes are sent, the server
        /// sleeps `delayMS` mid-transfer, then sends the rest.
        case stall(afterBytes: Int64, delayMS: Int)
        /// Exactly the first `n` requests fail with the given status;
        /// request n + 1 onwards serve normally.
        case failFirst(n: Int, with: Int)
        /// Every request fails with the given status.
        case alwaysFail(Int)
        /// Programmable status sequence by request ordinal. A status
        /// of 200 means "serve normally". Once the sequence is
        /// exhausted its last element repeats.
        case statusSequence([Int])
        /// No Content-Length and no chunked encoding; the body is
        /// delimited by closing the connection.
        case unknownLength
        /// Transfer-Encoding: chunked with correct framing.
        case chunked
        /// HEAD requests get 501; GET serves normally.
        case headUnsupported
        /// 410 Gone (expired download URL).
        case expired
        /// Deliberately inconsistent: a Content-Encoding header is
        /// sent but the body is plain, unencoded fixture bytes.
        case unexpectedEncoding(String)
        /// Bytes at the given absolute fixture offsets are flipped
        /// (XOR 0xFF). Range-aware: only positions inside the served
        /// slice affect the response.
        case corruptedBytes(positions: [Int64])
    }

    public struct RetryAfter: Sendable {
        public enum Kind: Sendable {
            case seconds(Int)
            case date(Date)
        }
        public let kind: Kind
        public init(seconds: Int) { kind = .seconds(seconds) }
        public init(date: Date) { kind = .date(date) }

        /// The header value: delay-seconds, or an IMF-fixdate.
        public var value: String {
            switch kind {
            case .seconds(let seconds):
                return String(seconds)
            case .date(let date):
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(identifier: "GMT")
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
                return formatter.string(from: date)
            }
        }
    }

    /// Exact request path this scenario answers, e.g. "/file".
    /// Query strings are stripped before matching.
    public let path: String
    public var fixture: FixtureDescriptor
    public var behavior: Behavior
    /// Explicit strong ETag override (including quotes).
    public var etag: String?
    /// Weak ETag to send instead of a strong one, e.g. `W/"abc"`.
    public var weakETag: String?
    /// Send no ETag header at all.
    public var omitETag: Bool
    public var lastModified: String?
    /// Download filename; emitted as RFC 5987 `filename*` plus an
    /// ASCII fallback `filename`.
    public var filename: String?
    public var contentType: String?

    public init(path: String, fixture: FixtureDescriptor, behavior: Behavior = .normal) {
        self.path = path
        self.fixture = fixture
        self.behavior = behavior
        self.omitETag = false
    }

    /// Strong ETag derived from a served fixture identity. Because it
    /// embeds seed, version and size, any representation change
    /// produces a different ETag.
    public func effectiveETag(for served: FixtureDescriptor) -> String {
        etag ?? "\"etag-\(served.seed)-v\(served.version)-\(served.size)\""
    }
}

// MARK: - Request journal

/// One observed request, as seen server-side.
///
/// `bodyBytesSubmitted` counts body bytes handed to the socket by the
/// server (headers are never included). Bytes confirmed received by
/// the client are observed by the test itself; the two are never
/// conflated.
public struct JournalEntry: Sendable, Hashable {
    public let sequence: Int
    public let path: String
    public let method: String
    public let range: String?
    public let ifRange: String?
    /// Response status, or 0 when no complete response was sent
    /// (e.g. closeBeforeHeaders).
    public let statusCode: Int
    public let servedVersion: Int
    public let bodyBytesSubmitted: Int64
    public let behavior: String
}

/// Bounded, thread-safe request journal (test-only).
///
/// `@unchecked Sendable` justification: every piece of mutable state
/// is accessed only while holding `lock`. Sequence numbers are
/// assigned inside the lock, so they are unique and monotonic.
public final class RequestJournal: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [JournalEntry] = []
    private let capacity: Int
    private var requestCounts: [String: Int] = [:]
    private var nextSequence = 1
    private var activeRequests = 0
    private var peakConcurrency = 0

    public init(capacity: Int = 10_000) {
        self.capacity = max(1, capacity)
    }

    /// Registers the start of a request for `path` and returns its
    /// 1-based ordinal for that path.
    @discardableResult
    func beginRequest(path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let ordinal = (requestCounts[path] ?? 0) + 1
        requestCounts[path] = ordinal
        activeRequests += 1
        peakConcurrency = max(peakConcurrency, activeRequests)
        return ordinal
    }

    func endRequest() {
        lock.lock()
        defer { lock.unlock() }
        activeRequests = max(0, activeRequests - 1)
    }

    /// Appends an entry, assigning its sequence number atomically.
    func record(
        path: String,
        method: String,
        range: String?,
        ifRange: String?,
        statusCode: Int,
        servedVersion: Int,
        bodyBytesSubmitted: Int64,
        behavior: String
    ) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(JournalEntry(
            sequence: nextSequence,
            path: path,
            method: method,
            range: range,
            ifRange: ifRange,
            statusCode: statusCode,
            servedVersion: servedVersion,
            bodyBytesSubmitted: bodyBytesSubmitted,
            behavior: behavior
        ))
        nextSequence += 1
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
    }

    public var all: [JournalEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func requests(for path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return requestCounts[path] ?? 0
    }

    public var observedPeakConcurrency: Int {
        lock.lock()
        defer { lock.unlock() }
        return peakConcurrency
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
        requestCounts.removeAll()
        nextSequence = 1
        activeRequests = 0
        peakConcurrency = 0
    }
}

// MARK: - Server

public enum FixtureServerError: Error, CustomStringConvertible {
    case socketCreationFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case getsocknameFailed(Int32)
    case readinessTimeout

    public var description: String {
        switch self {
        case .socketCreationFailed(let code): return "socket() failed, errno \(code)"
        case .bindFailed(let code): return "bind() failed, errno \(code)"
        case .listenFailed(let code): return "listen() failed, errno \(code)"
        case .getsocknameFailed(let code): return "getsockname() failed, errno \(code)"
        case .readinessTimeout: return "accept loop did not start in time"
        }
    }
}

/// A deterministic loopback-only HTTP/1.1 fixture server built on
/// POSIX sockets.
///
/// Why POSIX sockets: byte-precise fixtures (early close, partial
/// headers, truncation, stalls) need direct control over the raw
/// bytes written and over connection teardown, and the dependency
/// budget is zero. POSIX sockets provide that with no external
/// packages.
///
/// Security / isolation properties:
/// - Binds only 127.0.0.1 (never 0.0.0.0, never IPv6), port 0
///   (OS-assigned; the actual port is read back with getsockname,
///   so there is no check-then-bind race).
/// - Readiness is deterministic: `listen` has succeeded and the
///   accept loop is running before `init` returns. No sleeps.
/// - No filesystem access: all content comes from `FixtureGenerator`.
/// - Redirects can only target paths on this same server.
/// - Bounded connection count (semaphore), bounded request header
///   size, bounded journal, socket send/receive timeouts.
/// - Each connection is handled on its own queue slot, so a stalled
///   or slow fixture never blocks other connections.
/// - Every response uses `Connection: close` semantics, so tests
///   never depend on keep-alive state.
/// - `stop()` is idempotent, closes the listener and every active
///   connection. File-descriptor ownership is claimed through a
///   registry so a descriptor is closed exactly once even when
///   `stop()` races a finishing connection handler.
///
/// `@unchecked Sendable` justification: mutable state (`stopped`,
/// the descriptor registry) is only touched under `stateLock`;
/// `scenarios`, `boundPort` and `journal` are immutable after init
/// (the journal has its own lock).
public final class HTTPFixtureServer: @unchecked Sendable {
    public let journal = RequestJournal()
    public let boundAddress = "127.0.0.1"
    public let boundPort: Int

    private let scenarios: [FixtureScenario]
    private let connectionSlots: DispatchSemaphore
    private let stateLock = NSLock()
    private var stopped = false
    private var openFDs: Set<Int32> = []
    private let listenerFD: Int32

    /// Socket timeout applied to every accepted connection. Generous
    /// enough for stall fixtures, small enough that a wedged test
    /// fails instead of hanging forever.
    private static let socketTimeoutSeconds = 10
    private static let maxHeaderBytes = 65_536
    private static let streamChunkBytes = 16 * 1024

    public init(scenarios: [FixtureScenario], maxConnections: Int = 64) throws {
        self.scenarios = scenarios
        self.connectionSlots = DispatchSemaphore(value: max(1, maxConnections))

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FixtureServerError.socketCreationFailed(errno) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // OS-assigned ephemeral port
        // 127.0.0.1 in network byte order. Never 0.0.0.0.
        addr.sin_addr = in_addr(s_addr: UInt32(bigEndian: 0x7F00_0001))

        let bindResult = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            close(fd)
            throw FixtureServerError.bindFailed(code)
        }
        guard listen(fd, 128) == 0 else {
            let code = errno
            close(fd)
            throw FixtureServerError.listenFailed(code)
        }

        var localAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &localAddr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &addrLen)
            }
        }
        guard nameResult == 0 else {
            let code = errno
            close(fd)
            throw FixtureServerError.getsocknameFailed(code)
        }

        self.listenerFD = fd
        self.boundPort = Int(UInt16(bigEndian: localAddr.sin_port))
        openFDs.insert(fd)

        // The listening socket is already accepting (backlog) at this
        // point; wait only for the accept loop to confirm it is
        // running so readiness never depends on a sleep.
        // Dedicated thread, not a GCD queue: the accept loop blocks
        // in poll() for the server's whole lifetime, and under
        // parallel test execution dozens of servers would exhaust
        // the GCD worker pool and starve new servers' readiness.
        let ready = DispatchSemaphore(value: 0)
        let acceptThread = Thread { [self] in
            ready.signal()
            acceptLoop()
        }
        acceptThread.name = "FluxoraHTTPFixture.accept"
        acceptThread.start()
        if ready.wait(timeout: .now() + .seconds(5)) == .timedOut {
            stop()
            throw FixtureServerError.readinessTimeout
        }
    }

    public var baseURL: URL {
        // Force-unwrap is safe: boundAddress is a literal and
        // boundPort is a valid port number from getsockname.
        URL(string: "http://\(boundAddress):\(boundPort)")!
    }

    public func url(forPath path: String) -> URL {
        let suffix = path.hasPrefix("/") ? path : "/" + path
        return URL(string: "http://\(boundAddress):\(boundPort)\(suffix)")!
    }

    /// Stops accepting, closes the listener and every active
    /// connection. Idempotent and safe to call from any thread.
    public func stop() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        stopped = true
        let fds = openFDs
        stateLock.unlock()

        // Shutdown only, never close here. Each FD is closed
        // solely by its owning thread (accept thread for the
        // listener, connection handler for client sockets, via
        // closeFD). Closing from stop() would let the OS reuse
        // the descriptor number for another test's socket while
        // the owner still polls/recvs/sends on it, stealing or
        // corrupting connections meant for other servers under
        // parallel test load (observed as transient HEAD
        // failures, wrong-server bytes, and pause errors).
        // shutdown() wakes blocked poll/recv/send with an error,
        // so owners exit promptly and close their own FDs.
        for fd in fds {
            shutdown(fd, SHUT_RDWR)
        }
    }

    deinit { stop() }

    private var isStopped: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopped
    }

    // MARK: File-descriptor ownership

    private func registerFD(_ fd: Int32) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if stopped { return false }
        openFDs.insert(fd)
        return true
    }

    /// Closes `fd` iff this call claims ownership of it. Whoever
    /// removes the descriptor from the registry is the one who
    /// closes it, so double-close (and closing a reused descriptor
    /// number) cannot happen.
    private func closeFD(_ fd: Int32) {
        stateLock.lock()
        let claimed = openFDs.remove(fd) != nil
        stateLock.unlock()
        if claimed {
            close(fd)
        }
    }

    // MARK: Accept loop

    private func acceptLoop() {
        let listenFD = listenerFD
        // The accept thread is the sole closer of the listener FD,
        // so its number can never be reused while this loop runs.
        defer { closeFD(listenFD) }
        while !isStopped {
            var pollFD = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let pollResult = poll(&pollFD, 1, 50)
            if pollResult < 0 {
                if errno == EINTR { continue }
                break
            }
            if pollResult == 0 { continue }
            if pollFD.revents & Int16(POLLIN) == 0 {
                if isStopped { break }
                continue
            }

            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                if isStopped { break }
                continue
            }

            // Bounded concurrency: if every slot is busy the new
            // connection is refused immediately rather than queued
            // without bound.
            if connectionSlots.wait(timeout: .now()) == .timedOut {
                close(clientFD)
                continue
            }
            guard registerFD(clientFD) else {
                connectionSlots.signal()
                close(clientFD)
                break
            }
            configureSocket(clientFD)
            // Dedicated thread per connection (bounded by
            // connectionSlots): handlers block on socket I/O and
            // deliberate stall fixtures, so they must not occupy
            // GCD pool threads either.
            let connectionThread = Thread { [self] in
                handleConnection(clientFD)
                connectionSlots.signal()
            }
            connectionThread.name = "FluxoraHTTPFixture.connection"
            connectionThread.start()
        }
    }

    private func configureSocket(_ fd: Int32) {
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: Self.socketTimeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    // MARK: Connection handling

    private func handleConnection(_ fd: Int32) {
        defer { closeFD(fd) }

        guard let request = readRequest(fd) else {
            // Peer closed, timed out, or sent an oversized/incomplete
            // header block. Nothing well-formed to answer.
            return
        }

        let ordinal = journal.beginRequest(path: request.path)
        defer { journal.endRequest() }

        guard let scenario = scenarios.last(where: { $0.path == request.path }) else {
            sendSimple(
                fd: fd, request: request, status: 404,
                extraHeaders: [], body: Data(),
                servedVersion: 0, behaviorLabel: "unknown-path"
            )
            return
        }
        respond(request: request, scenario: scenario, ordinal: ordinal, fd: fd)
    }

    private struct ParsedRequest {
        let method: String
        let path: String
        let headers: [String: String] // lowercased names
        var isHead: Bool { method == "HEAD" }
    }

    private func readRequest(_ fd: Int32) -> ParsedRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count <= Self.maxHeaderBytes {
            let received = recv(fd, &chunk, chunk.count, 0)
            if received < 0 {
                if errno == EINTR { continue }
                return nil // includes receive timeout
            }
            if received == 0 { return nil }
            buffer.append(contentsOf: chunk[0..<received])
            if let separator = buffer.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) {
                let headerBytes = buffer.subdata(in: buffer.startIndex..<separator.upperBound)
                return parseRequest(headerBytes)
            }
        }
        return nil // header block too large
    }

    private func parseRequest(_ headerBytes: Data) -> ParsedRequest? {
        guard let head = String(data: headerBytes, encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var path = String(parts[1])
        if let queryStart = path.firstIndex(of: "?") {
            path = String(path[..<queryStart])
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).lowercased()
            let value = line[line.index(after: colon)...]
                .drop(while: { $0 == " " || $0 == "\t" })
            headers[name] = String(value)
        }
        return ParsedRequest(method: String(parts[0]), path: path, headers: headers)
    }

    // MARK: Low-level writing

    /// Writes all of `data`, returning the number of bytes actually
    /// handed to the socket (less than data.count on error/close).
    @discardableResult
    private func writeAll(_ fd: Int32, _ data: Data) -> Int64 {
        if data.isEmpty { return 0 }
        var total: Int64 = 0
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = send(fd, base.advanced(by: offset), rawBuffer.count - offset, 0)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if written == 0 { break }
                offset += written
                total += Int64(written)
            }
        }
        return total
    }

    /// Streams `length` fixture bytes starting at `offset` in bounded
    /// chunks. Never materializes more than one chunk, so ranges
    /// beyond 4 GB and large full bodies are both safe.
    /// `corruptPositions` are absolute fixture offsets to flip.
    @discardableResult
    private func writeFixture(
        _ fd: Int32,
        fixture: FixtureDescriptor,
        offset: Int64,
        length: Int64,
        corruptPositions: Set<Int64> = []
    ) -> Int64 {
        var submitted: Int64 = 0
        var remaining = length
        var cursor = offset
        while remaining > 0 {
            if isStopped { break }
            let count = Int(min(Int64(Self.streamChunkBytes), remaining))
            var chunk = fixture.chunk(offset: cursor, count: count)
            if chunk.isEmpty { break } // past end of fixture
            if !corruptPositions.isEmpty {
                for position in corruptPositions
                where position >= cursor && position < cursor + Int64(chunk.count) {
                    chunk[Int(position - cursor)] ^= 0xFF
                }
            }
            let written = writeAll(fd, chunk)
            submitted += written
            if written < Int64(chunk.count) { break }
            cursor += Int64(chunk.count)
            remaining -= Int64(chunk.count)
        }
        return submitted
    }

    private func headerBlock(status: Int, headers: [(String, String)]) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.statusText(status))\r\n"
        for (name, value) in headers {
            head += "\(name): \(Self.sanitizedHeaderValue(value))\r\n"
        }
        head += "Connection: close\r\n\r\n"
        return Data(head.utf8)
    }

    private static func sanitizedHeaderValue(_ value: String) -> String {
        value.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }

    /// Sends a complete response with an in-memory body (used for
    /// errors, redirects and the HTML fixture) and journals it.
    /// HEAD requests receive headers only.
    private func sendSimple(
        fd: Int32,
        request: ParsedRequest,
        status: Int,
        extraHeaders: [(String, String)],
        body: Data,
        servedVersion: Int,
        behaviorLabel: String
    ) {
        var headers = extraHeaders
        headers.append(("Content-Length", String(body.count)))
        writeAll(fd, headerBlock(status: status, headers: headers))
        var submitted: Int64 = 0
        if !request.isHead {
            submitted = writeAll(fd, body)
        }
        journal.record(
            path: request.path, method: request.method,
            range: request.headers["range"], ifRange: request.headers["if-range"],
            statusCode: status, servedVersion: servedVersion,
            bodyBytesSubmitted: submitted, behavior: behaviorLabel
        )
    }

    private func recordJournal(
        request: ParsedRequest,
        status: Int,
        servedVersion: Int,
        bodyBytesSubmitted: Int64,
        behaviorLabel: String
    ) {
        journal.record(
            path: request.path, method: request.method,
            range: request.headers["range"], ifRange: request.headers["if-range"],
            statusCode: status, servedVersion: servedVersion,
            bodyBytesSubmitted: bodyBytesSubmitted, behavior: behaviorLabel
        )
    }

    private static func statusText(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 307: return "Temporary Redirect"
        case 308: return "Permanent Redirect"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 408: return "Request Timeout"
        case 410: return "Gone"
        case 416: return "Range Not Satisfiable"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        case 504: return "Gateway Timeout"
        default: return "Simulated"
        }
    }
}

// MARK: - Response dispatch

extension HTTPFixtureServer {

    private func respond(
        request: ParsedRequest,
        scenario: FixtureScenario,
        ordinal: Int,
        fd: Int32
    ) {
        let fixture = scenario.fixture

        switch scenario.behavior {
        case .expired:
            sendSimple(fd: fd, request: request, status: 410, extraHeaders: [],
                       body: Data(), servedVersion: fixture.version,
                       behaviorLabel: "expired")

        case .alwaysFail(let status):
            sendSimple(fd: fd, request: request, status: status, extraHeaders: [],
                       body: Data(), servedVersion: fixture.version,
                       behaviorLabel: "alwaysFail")

        case .httpError(let status):
            sendSimple(fd: fd, request: request, status: status, extraHeaders: [],
                       body: Data(), servedVersion: fixture.version,
                       behaviorLabel: "httpError")

        case .failFirst(let n, let status):
            if ordinal <= n {
                sendSimple(fd: fd, request: request, status: status, extraHeaders: [],
                           body: Data(), servedVersion: fixture.version,
                           behaviorLabel: "failFirst(\(ordinal)/\(n))")
            } else {
                serveStandard(request: request, scenario: scenario, ordinal: ordinal, fd: fd)
            }

        case .statusSequence(let statuses):
            let status = statuses.isEmpty
                ? 200
                : statuses[min(ordinal - 1, statuses.count - 1)]
            if status == 200 {
                serveStandard(request: request, scenario: scenario, ordinal: ordinal, fd: fd)
            } else {
                sendSimple(fd: fd, request: request, status: status, extraHeaders: [],
                           body: Data(), servedVersion: fixture.version,
                           behaviorLabel: "statusSequence(\(ordinal))")
            }

        case .rateLimited(let retryAfter):
            sendSimple(fd: fd, request: request, status: 429,
                       extraHeaders: [("Retry-After", retryAfter.value)],
                       body: Data(), servedVersion: fixture.version,
                       behaviorLabel: "rateLimited")

        case .rateLimitedFirst(let n, let retryAfter):
            if ordinal <= n {
                sendSimple(fd: fd, request: request, status: 429,
                           extraHeaders: [("Retry-After", retryAfter.value)],
                           body: Data(), servedVersion: fixture.version,
                           behaviorLabel: "rateLimitedFirst(\(ordinal)/\(n))")
            } else {
                serveStandard(request: request, scenario: scenario, ordinal: ordinal, fd: fd)
            }

        case .redirect(let status, let toPath):
            guard toPath.hasPrefix("/"), !toPath.contains("://"),
                  !toPath.contains("\r"), !toPath.contains("\n") else {
                // Fixture misconfiguration: redirects must stay on
                // this loopback server.
                sendSimple(fd: fd, request: request, status: 500, extraHeaders: [],
                           body: Data(), servedVersion: fixture.version,
                           behaviorLabel: "redirect-refused-off-loopback")
                return
            }
            let location = "http://\(boundAddress):\(boundPort)\(toPath)"
            sendSimple(fd: fd, request: request, status: status,
                       extraHeaders: [("Location", location)],
                       body: Data(), servedVersion: fixture.version,
                       behaviorLabel: "redirect(\(toPath))")

        case .headUnsupported where request.isHead:
            sendSimple(fd: fd, request: request, status: 501, extraHeaders: [],
                       body: Data(), servedVersion: fixture.version,
                       behaviorLabel: "headUnsupported")

        case .closeBeforeHeaders:
            let partial = "HTTP/1.1 200 OK\r\nContent-Length: \(fixture.size)\r\n"
            writeAll(fd, Data(partial.utf8))
            recordJournal(request: request, status: 0,
                          servedVersion: fixture.version,
                          bodyBytesSubmitted: 0,
                          behaviorLabel: "closeBeforeHeaders")

        case .delayed(let delayMS):
            sleepMilliseconds(delayMS)
            serveStandard(request: request, scenario: scenario, ordinal: ordinal, fd: fd)

        case .disconnect(let afterBytes):
            serveTruncated(request: request, scenario: scenario, fd: fd,
                           rangeAware: false, afterBytes: afterBytes,
                           behaviorLabel: "disconnect")

        case .truncatedPartial(let afterBytes):
            serveTruncated(request: request, scenario: scenario, fd: fd,
                           rangeAware: true, afterBytes: afterBytes,
                           behaviorLabel: "truncatedPartial")

        case .streaming(let chunkSize, let delayMS, let disconnectAfterBytes):
            serveStreaming(request: request, scenario: scenario, fd: fd,
                           chunkSize: chunkSize, delayMS: delayMS,
                           disconnectAfterBytes: disconnectAfterBytes)

        case .stall(let afterBytes, let delayMS):
            serveStall(request: request, scenario: scenario, fd: fd,
                       afterBytes: afterBytes, delayMS: delayMS)

        case .unknownLength:
            serveUnknownLength(request: request, scenario: scenario, fd: fd)

        case .chunked:
            serveChunked(request: request, scenario: scenario, fd: fd)

        case .declaredLengthGreater(let extraBytes):
            serveDeclaredLengthGreater(request: request, scenario: scenario,
                                       fd: fd, extraBytes: extraBytes)

        case .htmlInsteadOfContent:
            let html = "<!doctype html><html><head><title>Not the file</title></head>"
                + "<body><h1>Sign in to continue</h1></body></html>"
            sendSimple(fd: fd, request: request, status: 200,
                       extraHeaders: [("Content-Type", "text/html; charset=utf-8")],
                       body: Data(html.utf8), servedVersion: fixture.version,
                       behaviorLabel: "htmlInsteadOfContent")

        case .normal, .rangeIgnored, .rangeAdvertisedButIgnored,
             .rangeSupportedNotAdvertised, .wrongRangeStart, .wrongRangeEnd,
             .wrongTotalSize, .partialMissingContentRange,
             .versionSwitch, .sizeSwitch, .lastModifiedSwitch,
             .headUnsupported, .unexpectedEncoding, .corruptedBytes:
            serveStandard(request: request, scenario: scenario, ordinal: ordinal, fd: fd)
        }
    }

    private func sleepMilliseconds(_ milliseconds: Int) {
        guard milliseconds > 0 else { return }
        Thread.sleep(forTimeInterval: Double(milliseconds) / 1000.0)
    }

    // MARK: Representation selection

    /// The fixture identity and Last-Modified value to serve for this
    /// request ordinal, applying switch behaviors.
    private func servedRepresentation(
        scenario: FixtureScenario,
        ordinal: Int
    ) -> (fixture: FixtureDescriptor, lastModified: String?) {
        let fixture = scenario.fixture
        switch scenario.behavior {
        case .versionSwitch(let afterRequests) where ordinal > afterRequests:
            let switched = FixtureDescriptor(
                seed: fixture.seed, version: fixture.version + 1, size: fixture.size
            )
            return (switched, scenario.lastModified)
        case .sizeSwitch(let afterRequests, let newSize) where ordinal > afterRequests:
            let switched = FixtureDescriptor(
                seed: fixture.seed, version: fixture.version, size: newSize
            )
            return (switched, scenario.lastModified)
        case .lastModifiedSwitch(let afterRequests, let first, let second):
            return (fixture, ordinal <= afterRequests ? first : second)
        default:
            return (fixture, scenario.lastModified)
        }
    }

    /// Validator and metadata headers shared by standard responses.
    private func metadataHeaders(
        scenario: FixtureScenario,
        served: FixtureDescriptor,
        lastModified: String?
    ) -> [(String, String)] {
        var headers: [(String, String)] = []
        if !scenario.omitETag {
            if let weakETag = scenario.weakETag {
                headers.append(("ETag", weakETag))
            } else {
                headers.append(("ETag", scenario.effectiveETag(for: served)))
            }
        }
        if let lastModified {
            headers.append(("Last-Modified", lastModified))
        }
        headers.append(("Content-Type", scenario.contentType ?? "application/octet-stream"))
        if let filename = scenario.filename {
            headers.append(("Content-Disposition", Self.contentDisposition(filename: filename)))
        }
        return headers
    }

    /// RFC 6266 / RFC 5987 Content-Disposition: an ASCII fallback
    /// filename plus a percent-encoded UTF-8 `filename*`, so Unicode
    /// and Sinhala filenames survive intact.
    private static func contentDisposition(filename: String) -> String {
        let fallback = String(filename.map { character -> Character in
            if character.isASCII, character != "\"", character != "\\" {
                return character
            }
            return "_"
        })
        // RFC 5987 attr-char set: bytes that may appear unencoded.
        let attrChars = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!#$&+-.^_`|~".utf8)
        var encoded = ""
        for byte in filename.utf8 {
            if attrChars.contains(byte) {
                encoded.append(Character(UnicodeScalar(byte)))
            } else {
                encoded += String(format: "%%%02X", byte)
            }
        }
        return "attachment; filename=\"\(fallback)\"; filename*=UTF-8''\(encoded)"
    }

    // MARK: Standard range-aware serving

    private enum RangeOutcome {
        case range(start: Int64, end: Int64)
        case unsatisfiable
        /// Syntactically invalid or multi-range: the Range header is
        /// ignored and the full representation is served, which
        /// RFC 9110 permits.
        case ignore
    }

    private static func parseRange(_ header: String, size: Int64) -> RangeOutcome {
        guard header.hasPrefix("bytes=") else { return .ignore }
        let spec = String(header.dropFirst("bytes=".count))
            .trimmingCharacters(in: .whitespaces)
        if spec.contains(",") { return .ignore } // multi-range unsupported
        // omittingEmptySubsequences must be false so that the
        // open-ended form "bytes=100-" keeps its empty second piece.
        let pieces = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count == 2 else { return .ignore }

        if pieces[0].isEmpty {
            // Suffix range: last N bytes.
            guard let suffix = Int64(pieces[1]) else { return .ignore }
            if suffix <= 0 || size == 0 { return .unsatisfiable }
            return .range(start: max(0, size - suffix), end: size - 1)
        }

        guard let start = Int64(pieces[0]), start >= 0 else { return .ignore }
        if start >= size { return .unsatisfiable }
        if pieces[1].isEmpty {
            return .range(start: start, end: size - 1) // open-ended
        }
        guard let end = Int64(pieces[1]) else { return .ignore }
        if end < start { return .ignore } // invalid spec, ignore header
        return .range(start: start, end: min(end, size - 1))
    }

    /// Whether an If-Range validator permits serving the range.
    /// Strong ETags must match exactly; weak validators never match;
    /// a date must equal the served Last-Modified.
    private func ifRangePermits(
        validator: String,
        scenario: FixtureScenario,
        served: FixtureDescriptor,
        lastModified: String?
    ) -> Bool {
        if validator.hasPrefix("W/") { return false }
        if validator.hasPrefix("\"") {
            if scenario.omitETag || scenario.weakETag != nil { return false }
            return validator == scenario.effectiveETag(for: served)
        }
        // HTTP-date form.
        guard let lastModified else { return false }
        return validator == lastModified
    }

    private func serveStandard(
        request: ParsedRequest,
        scenario: FixtureScenario,
        ordinal: Int,
        fd: Int32
    ) {
        let (served, lastModified) = servedRepresentation(scenario: scenario, ordinal: ordinal)
        let size = served.size

        var corruptPositions: Set<Int64> = []
        if case .corruptedBytes(let positions) = scenario.behavior {
            corruptPositions = Set(positions)
        }

        let rangeIgnored: Bool
        switch scenario.behavior {
        case .rangeIgnored, .rangeAdvertisedButIgnored:
            rangeIgnored = true
        default:
            rangeIgnored = false
        }

        var status = 200
        var bodyOffset: Int64 = 0
        var bodyLength: Int64 = size
        var contentRange: (start: Int64, end: Int64, total: Int64)?

        if !rangeIgnored, let rangeHeader = request.headers["range"] {
            switch Self.parseRange(rangeHeader, size: size) {
            case .range(let start, let end):
                let validatorOK = request.headers["if-range"].map {
                    ifRangePermits(validator: $0, scenario: scenario,
                                   served: served, lastModified: lastModified)
                } ?? true
                if validatorOK {
                    status = 206
                    bodyOffset = start
                    bodyLength = end - start + 1
                    contentRange = (start, end, size)
                }
                // else: fall through as 200 full body (If-Range mismatch)
            case .unsatisfiable:
                status = 416
                bodyLength = 0
            case .ignore:
                break // 200 full body
            }
        }

        var headers: [(String, String)] = []
        switch scenario.behavior {
        case .rangeIgnored, .rangeSupportedNotAdvertised:
            break // no Accept-Ranges advertisement
        default:
            headers.append(("Accept-Ranges", "bytes"))
        }
        headers.append(contentsOf: metadataHeaders(
            scenario: scenario, served: served, lastModified: lastModified
        ))

        if status == 416 {
            headers.append(("Content-Range", "bytes */\(size)"))
        } else if status == 206, let range = contentRange {
            // Deliberately-invalid variants are constructed from the
            // numeric range, never by re-parsing a header string.
            switch scenario.behavior {
            case .partialMissingContentRange:
                break // deliberate omission
            case .wrongRangeStart:
                headers.append(("Content-Range",
                                "bytes \(range.start + 1)-\(range.end + 1)/\(range.total)"))
            case .wrongRangeEnd:
                headers.append(("Content-Range",
                                "bytes \(range.start)-\(max(range.start, range.end - 1))/\(range.total)"))
            case .wrongTotalSize:
                headers.append(("Content-Range",
                                "bytes \(range.start)-\(range.end)/\(range.total + 1)"))
            default:
                headers.append(("Content-Range",
                                "bytes \(range.start)-\(range.end)/\(range.total)"))
            }
        }

        if case .unexpectedEncoding(let encoding) = scenario.behavior {
            headers.append(("Content-Encoding", encoding))
        }
        headers.append(("Content-Length", String(bodyLength)))

        writeAll(fd, headerBlock(status: status, headers: headers))
        var submitted: Int64 = 0
        if !request.isHead, bodyLength > 0 {
            submitted = writeFixture(
                fd, fixture: served, offset: bodyOffset, length: bodyLength,
                corruptPositions: corruptPositions
            )
        }
        recordJournal(
            request: request, status: status, servedVersion: served.version,
            bodyBytesSubmitted: submitted,
            behaviorLabel: Self.behaviorLabel(scenario.behavior)
        )
    }

    private static func behaviorLabel(_ behavior: FixtureScenario.Behavior) -> String {
        switch behavior {
        case .normal: return "normal"
        case .rangeIgnored: return "rangeIgnored"
        case .rangeAdvertisedButIgnored: return "rangeAdvertisedButIgnored"
        case .rangeSupportedNotAdvertised: return "rangeSupportedNotAdvertised"
        case .wrongRangeStart: return "wrongRangeStart"
        case .wrongRangeEnd: return "wrongRangeEnd"
        case .wrongTotalSize: return "wrongTotalSize"
        case .partialMissingContentRange: return "partialMissingContentRange"
        case .versionSwitch: return "versionSwitch"
        case .sizeSwitch: return "sizeSwitch"
        case .lastModifiedSwitch: return "lastModifiedSwitch"
        case .headUnsupported: return "headUnsupported"
        case .unexpectedEncoding: return "unexpectedEncoding"
        case .corruptedBytes: return "corruptedBytes"
        default: return "standard"
        }
    }

    // MARK: Deliberately interrupted / unusual transfer fixtures

    /// Headers promise more than is sent, then the connection closes.
    private func serveTruncated(
        request: ParsedRequest,
        scenario: FixtureScenario,
        fd: Int32,
        rangeAware: Bool,
        afterBytes: Int64,
        behaviorLabel: String
    ) {
        let fixture = scenario.fixture
        var status = 200
        var offset: Int64 = 0
        var declaredLength = fixture.size
        var headers: [(String, String)] = [("Accept-Ranges", "bytes")]
        headers.append(contentsOf: metadataHeaders(
            scenario: scenario, served: fixture, lastModified: scenario.lastModified
        ))

        if rangeAware, let rangeHeader = request.headers["range"],
           case .range(let start, let end) = Self.parseRange(rangeHeader, size: fixture.size) {
            status = 206
            offset = start
            declaredLength = end - start + 1
            headers.append(("Content-Range", "bytes \(start)-\(end)/\(fixture.size)"))
        }
        headers.append(("Content-Length", String(declaredLength)))
        writeAll(fd, headerBlock(status: status, headers: headers))

        var submitted: Int64 = 0
        if !request.isHead {
            let sendCount = max(0, min(afterBytes, declaredLength))
            submitted = writeFixture(fd, fixture: fixture, offset: offset, length: sendCount)
        }
        recordJournal(request: request, status: status, servedVersion: fixture.version,
                      bodyBytesSubmitted: submitted, behaviorLabel: behaviorLabel)
        // Returning closes the connection (handleConnection defer),
        // which is what makes the truncation observable.
    }

    private func serveStreaming(
        request: ParsedRequest,
        scenario: FixtureScenario,
        fd: Int32,
        chunkSize: Int,
        delayMS: Int,
        disconnectAfterBytes: Int64?
    ) {
        let fixture = scenario.fixture
        var headers: [(String, String)] = [("Accept-Ranges", "bytes")]
        headers.append(contentsOf: metadataHeaders(
            scenario: scenario, served: fixture, lastModified: scenario.lastModified
        ))
        headers.append(("Content-Length", String(fixture.size)))
        writeAll(fd, headerBlock(status: 200, headers: headers))

        var submitted: Int64 = 0
        if !request.isHead {
            var offset: Int64 = 0
            let piece = max(1, chunkSize)
            while offset < fixture.size {
                if isStopped { break }
                let count = Int(min(Int64(piece), fixture.size - offset))
                let chunk = fixture.chunk(offset: offset, count: count)
                let written = writeAll(fd, chunk)
                submitted += written
                offset += Int64(chunk.count)
                if written < Int64(chunk.count) { break }
                if let limit = disconnectAfterBytes, submitted >= limit { break }
                if offset < fixture.size {
                    sleepMilliseconds(delayMS)
                }
            }
        }
        recordJournal(request: request, status: 200, servedVersion: fixture.version,
                      bodyBytesSubmitted: submitted, behaviorLabel: "streaming")
    }

    private func serveStall(
        request: ParsedRequest,
        scenario: FixtureScenario,
        fd: Int32,
        afterBytes: Int64,
        delayMS: Int
    ) {
        let fixture = scenario.fixture
        var headers: [(String, String)] = [("Accept-Ranges", "bytes")]
        headers.append(contentsOf: metadataHeaders(
            scenario: scenario, served: fixture, lastModified: scenario.lastModified
        ))
        headers.append(("Content-Length", String(fixture.size)))
        writeAll(fd, headerBlock(status: 200, headers: headers))

        var submitted: Int64 = 0
        if !request.isHead {
            let firstCount = max(0, min(afterBytes, fixture.size))
            submitted += writeFixture(fd, fixture: fixture, offset: 0, length: firstCount)
            if firstCount < fixture.size, !isStopped {
                sleepMilliseconds(delayMS)
                submitted += writeFixture(
                    fd, fixture: fixture, offset: firstCount,
                    length: fixture.size - firstCount
                )
            }
        }
        recordJournal(request: request, status: 200, servedVersion: fixture.version,
                      bodyBytesSubmitted: submitted, behaviorLabel: "stall")
    }

    private func serveUnknownLength(
        request: ParsedRequest,
        scenario: FixtureScenario,
        fd: Int32
    ) {
        let fixture = scenario.fixture
        var headers: [(String, String)] = [("Accept-Ranges", "bytes")]
        headers.append(contentsOf: metadataHeaders(
            scenario: scenario, served: fixture, lastModified: scenario.lastModified
        ))
        // Deliberately no Content-Length and no chunked encoding:
        // the body is delimited by connection close.
        writeAll(fd, headerBlock(status: 200, headers: headers))
        var submitted: Int64 = 0
        if !request.isHead {
            submitted = writeFixture(fd, fixture: fixture, offset: 0, length: fixture.size)
        }
        recordJournal(request: request, status: 200, servedVersion: fixture.version,
                      bodyBytesSubmitted: submitted, behaviorLabel: "unknownLength")
    }

    private func serveChunked(
        request: ParsedRequest,
        scenario: FixtureScenario,
        fd: Int32
    ) {
        let fixture = scenario.fixture
        var headers: [(String, String)] = [("Accept-Ranges", "bytes")]
        headers.append(contentsOf: metadataHeaders(
            scenario: scenario, served: fixture, lastModified: scenario.lastModified
        ))
        headers.append(("Transfer-Encoding", "chunked"))
        writeAll(fd, headerBlock(status: 200, headers: headers))

        var submitted: Int64 = 0
        if !request.isHead {
            var offset: Int64 = 0
            while offset < fixture.size {
                if isStopped { break }
                let count = Int(min(Int64(Self.streamChunkBytes), fixture.size - offset))
                let chunk = fixture.chunk(offset: offset, count: count)
                writeAll(fd, Data("\(String(chunk.count, radix: 16))\r\n".utf8))
                submitted += writeAll(fd, chunk)
                writeAll(fd, Data("\r\n".utf8))
                offset += Int64(chunk.count)
            }
            writeAll(fd, Data("0\r\n\r\n".utf8))
        }
        recordJournal(request: request, status: 200, servedVersion: fixture.version,
                      bodyBytesSubmitted: submitted, behaviorLabel: "chunked")
    }

    private func serveDeclaredLengthGreater(
        request: ParsedRequest,
        scenario: FixtureScenario,
        fd: Int32,
        extraBytes: Int64
    ) {
        let fixture = scenario.fixture
        var headers: [(String, String)] = [("Accept-Ranges", "bytes")]
        headers.append(contentsOf: metadataHeaders(
            scenario: scenario, served: fixture, lastModified: scenario.lastModified
        ))
        headers.append(("Content-Length", String(fixture.size + max(0, extraBytes))))
        writeAll(fd, headerBlock(status: 200, headers: headers))
        var submitted: Int64 = 0
        if !request.isHead {
            submitted = writeFixture(fd, fixture: fixture, offset: 0, length: fixture.size)
        }
        recordJournal(request: request, status: 200, servedVersion: fixture.version,
                      bodyBytesSubmitted: submitted,
                      behaviorLabel: "declaredLengthGreater")
        // Connection closes on return, so the client observes a body
        // shorter than the declared Content-Length.
    }
}
