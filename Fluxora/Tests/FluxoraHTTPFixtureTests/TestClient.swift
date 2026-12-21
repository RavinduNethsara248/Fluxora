import Darwin
import FluxoraHTTPFixtureSupport
import Foundation

// MARK: - Raw response

struct RawResponse: Sendable {
    let status: Int
    /// Header names are lowercased. Values are trimmed of surrounding whitespace.
    let headers: [String: String]
    /// Raw bytes after the header block (still chunk-encoded for chunked responses).
    let body: Data
    let headComplete: Bool
    let timedOut: Bool
    let elapsed: TimeInterval

    /// Body with HTTP chunked transfer-encoding removed. If the body is not
    /// well-formed chunked data, the raw body is returned unchanged.
    var dechunkedBody: Data {
        var result = Data()
        var offset = body.startIndex
        while offset < body.endIndex {
            // Find the CRLF terminating the chunk-size line.
            guard let lineEnd = findCRLF(in: body, from: offset) else {
                return body
            }
            let sizeLine = body[offset..<lineEnd]
            guard let sizeText = String(bytes: sizeLine, encoding: .ascii) else {
                return body
            }
            // Chunk extensions (after ';') are ignored.
            let sizeToken = sizeText.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            let trimmed = sizeToken.trimmingCharacters(in: .whitespaces)
            guard let chunkSize = Int(trimmed, radix: 16), chunkSize >= 0 else {
                return body
            }
            let chunkStart = body.index(lineEnd, offsetBy: 2)
            if chunkSize == 0 {
                // Terminal chunk; any trailers are ignored.
                return result
            }
            guard let chunkEnd = body.index(chunkStart, offsetBy: chunkSize, limitedBy: body.endIndex) else {
                return body
            }
            result.append(body[chunkStart..<chunkEnd])
            // Skip the CRLF after the chunk data, if present.
            if let afterCRLF = body.index(chunkEnd, offsetBy: 2, limitedBy: body.endIndex),
               body[chunkEnd..<afterCRLF] == Data([0x0D, 0x0A]) {
                offset = afterCRLF
            } else {
                offset = chunkEnd
            }
        }
        return result
    }

    private func findCRLF(in data: Data, from start: Data.Index) -> Data.Index? {
        var index = start
        while index < data.endIndex {
            let next = data.index(after: index)
            guard next < data.endIndex else { return nil }
            if data[index] == 0x0D, data[next] == 0x0A {
                return index
            }
            index = next
        }
        return nil
    }
}

enum RawClientError: Error {
    case socketCreationFailed(errno: Int32)
    case connectFailed(errno: Int32)
    case sendFailed(errno: Int32)
}

// MARK: - Raw socket client

/// Sends one HTTP/1.1 request over a raw POSIX socket and reads until the
/// server closes the connection or the receive timeout fires.
func rawRequest(
    port: Int,
    method: String = "GET",
    path: String,
    headers: [String: String] = [:],
    timeoutSeconds: Double = 5
) throws -> RawResponse {
    let start = Date()

    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else {
        throw RawClientError.socketCreationFailed(errno: errno)
    }
    defer { close(fd) }

    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

    let wholeSeconds = Int(timeoutSeconds)
    let microseconds = Int((timeoutSeconds - Double(wholeSeconds)) * 1_000_000)
    var timeout = timeval(tv_sec: wholeSeconds, tv_usec: Int32(microseconds))
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = in_port_t(UInt16(clamping: port)).bigEndian
    address.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian) // 127.0.0.1

    let connectResult = withUnsafePointer(to: &address) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
            connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connectResult == 0 else {
        throw RawClientError.connectFailed(errno: errno)
    }

    var requestText = "\(method) \(path) HTTP/1.1\r\n"
    requestText += "Host: 127.0.0.1:\(port)\r\n"
    requestText += "Connection: close\r\n"
    // Sort for deterministic request bytes.
    for key in headers.keys.sorted() {
        if let value = headers[key] {
            requestText += "\(key): \(value)\r\n"
        }
    }
    requestText += "\r\n"

    let requestBytes = Array(requestText.utf8)
    var sent = 0
    while sent < requestBytes.count {
        let result = requestBytes.withUnsafeBufferPointer { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            return send(fd, base.advanced(by: sent), buffer.count - sent, 0)
        }
        if result < 0 {
            if errno == EINTR { continue }
            throw RawClientError.sendFailed(errno: errno)
        }
        if result == 0 {
            throw RawClientError.sendFailed(errno: 0)
        }
        sent += result
    }

    var received = Data()
    var timedOut = false
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = recv(fd, &buffer, buffer.count, 0)
        if count > 0 {
            received.append(buffer, count: count)
        } else if count == 0 {
            break // Orderly close.
        } else {
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                timedOut = true
            }
            break
        }
    }

    let elapsed = Date().timeIntervalSince(start)
    return parseResponse(received, timedOut: timedOut, elapsed: elapsed)
}

private func parseResponse(_ raw: Data, timedOut: Bool, elapsed: TimeInterval) -> RawResponse {
    let separator = Data([0x0D, 0x0A, 0x0D, 0x0A])
    guard let separatorRange = raw.range(of: separator) else {
        return RawResponse(
            status: 0,
            headers: [:],
            body: Data(),
            headComplete: false,
            timedOut: timedOut,
            elapsed: elapsed
        )
    }

    let headData = raw[raw.startIndex..<separatorRange.lowerBound]
    let body = Data(raw[separatorRange.upperBound..<raw.endIndex])
    guard let headText = String(bytes: headData, encoding: .utf8) else {
        return RawResponse(
            status: 0,
            headers: [:],
            body: body,
            headComplete: true,
            timedOut: timedOut,
            elapsed: elapsed
        )
    }

    let lines = headText.components(separatedBy: "\r\n")
    var status = 0
    if let statusLine = lines.first {
        let parts = statusLine.split(separator: " ", omittingEmptySubsequences: true)
        if parts.count >= 2 {
            status = Int(parts[1]) ?? 0
        }
    }

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
        guard let colon = line.firstIndex(of: ":") else { continue }
        let name = line[line.startIndex..<colon]
            .trimmingCharacters(in: .whitespaces)
            .lowercased()
        let value = line[line.index(after: colon)..<line.endIndex]
            .trimmingCharacters(in: .whitespaces)
        if let existing = headers[name] {
            headers[name] = existing + ", " + value
        } else {
            headers[name] = value
        }
    }

    return RawResponse(
        status: status,
        headers: headers,
        body: body,
        headComplete: true,
        timedOut: timedOut,
        elapsed: elapsed
    )
}

// MARK: - Small helpers

func sha256Hex(_ data: Data) -> String {
    let hasher = SHA256Streaming()
    hasher.update(data)
    return hasher.hexDigest()
}

func hexString(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

/// Thread-safe box for collecting results from concurrentPerform workers
/// without capturing mutable variables in @Sendable closures.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ initial: Value) {
        storage = initial
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func mutate(_ transform: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        transform(&storage)
    }
}

/// Convenience constructor used across the scenario suites.
func makeFixture(seed: UInt64 = 42, version: Int = 1, size: Int64) -> FixtureDescriptor {
    FixtureDescriptor(seed: seed, version: version, size: size)
}
