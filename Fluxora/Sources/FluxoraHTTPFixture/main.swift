import Foundation
import FluxoraHTTPFixtureSupport
#if canImport(Darwin)
import Darwin
#endif

// FluxoraHTTPFixture — loopback-only development fixture server.
//
// NEVER bundled into the release application. For development and
// automated tests only. Binds 127.0.0.1 with an OS-assigned port.

func printUsage() {
    print("""
    FluxoraHTTPFixture (development, loopback-only)

    Usage:
      FluxoraHTTPFixture --help        Show this help
      FluxoraHTTPFixture --version     Show version
      FluxoraHTTPFixture --self-check  Start a server, verify one exact
                                       loopback roundtrip, shut down
      FluxoraHTTPFixture --demo        Serve a sample fixture for
                                       30 seconds; writes the port to
                                       a file in the temporary directory

    This tool performs no downloads.
    """)
}

/// Minimal raw-socket HTTP client for the self-check.
///
/// Deliberately avoids URLSession: a previous version used async
/// URLSession from top-level code and timed out. A plain socket with
/// explicit timeouts is deterministic and cannot hang.
func rawGET(port: Int, path: String, timeoutSeconds: Int = 5) -> (status: Int, body: Data)? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

    var noSigPipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var timeout = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = UInt16(port).bigEndian
    addr.sin_addr = in_addr(s_addr: UInt32(bigEndian: 0x7F00_0001)) // 127.0.0.1

    let connectResult = withUnsafePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connectResult == 0 else { return nil }

    let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n"
    let requestData = Data(request.utf8)
    var sent = 0
    let sendOK = requestData.withUnsafeBytes { rawBuffer -> Bool in
        guard let base = rawBuffer.baseAddress else { return false }
        while sent < rawBuffer.count {
            let written = send(fd, base.advanced(by: sent), rawBuffer.count - sent, 0)
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            if written == 0 { return false }
            sent += written
        }
        return true
    }
    guard sendOK else { return nil }

    var response = Data()
    var chunk = [UInt8](repeating: 0, count: 4096)
    while true {
        let received = recv(fd, &chunk, chunk.count, 0)
        if received < 0 {
            if errno == EINTR { continue }
            return nil // includes receive timeout
        }
        if received == 0 { break }
        response.append(contentsOf: chunk[0..<received])
        if response.count > 1_048_576 { return nil } // sanity bound
    }

    guard let separator = response.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) else {
        return nil
    }
    let headData = response.subdata(in: response.startIndex..<separator.lowerBound)
    guard let head = String(data: headData, encoding: .utf8),
          let statusLine = head.components(separatedBy: "\r\n").first else {
        return nil
    }
    let parts = statusLine.split(separator: " ")
    guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
    let body = response.subdata(in: separator.upperBound..<response.endIndex)
    return (status, body)
}

func runSelfCheck() -> Int32 {
    let fixture = FixtureDescriptor(seed: 42, version: 1, size: 1024)
    let scenario = FixtureScenario(path: "/selfcheck", fixture: fixture)
    let server: HTTPFixtureServer
    do {
        server = try HTTPFixtureServer(scenarios: [scenario])
    } catch {
        print("self-check: FAILED (server did not start: \(error))")
        return 70
    }
    defer { server.stop() }

    guard server.boundPort > 0 else {
        print("self-check: FAILED (no port assigned)")
        return 70
    }
    print("self-check: listening on \(server.baseURL.absoluteString)")

    guard let response = rawGET(port: server.boundPort, path: "/selfcheck") else {
        print("self-check: FAILED (no complete response within timeout)")
        return 70
    }
    let expected = fixture.chunk(offset: 0, count: 1024)
    guard response.status == 200, response.body == expected else {
        print("self-check: FAILED (status \(response.status), \(response.body.count) body bytes, expected 200 and 1024 exact bytes)")
        return 70
    }

    // Second request: server must still be healthy and journal both.
    guard let second = rawGET(port: server.boundPort, path: "/selfcheck"),
          second.status == 200, second.body == expected else {
        print("self-check: FAILED (second request did not return exact bytes)")
        return 70
    }
    guard server.journal.requests(for: "/selfcheck") == 2 else {
        print("self-check: FAILED (journal recorded \(server.journal.requests(for: "/selfcheck")) requests, expected 2)")
        return 70
    }

    print("self-check: all fixture-server checks passed")
    return 0
}

func runDemo() -> Int32 {
    let scenario = FixtureScenario(
        path: "/demo",
        fixture: FixtureDescriptor(seed: 7, version: 1, size: 4096)
    )
    let server: HTTPFixtureServer
    do {
        server = try HTTPFixtureServer(scenarios: [scenario])
    } catch {
        print("demo: failed to start (\(error))")
        return 70
    }

    let portFile = (NSTemporaryDirectory() as NSString)
        .appendingPathComponent("fluxora-http-fixture.port")
    do {
        try "\(server.boundPort)\n".write(toFile: portFile, atomically: true, encoding: .utf8)
        print("demo: port written to \(portFile)")
    } catch {
        print("demo: could not write port file (\(error))")
    }

    print("demo: serving \(server.url(forPath: "/demo").absoluteString) for 30 seconds (Ctrl-C to stop)")
    Thread.sleep(forTimeInterval: 30)
    server.stop()
    print("demo: stopped cleanly")
    return 0
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else {
    printUsage()
    exit(64)
}

switch arguments[1] {
case "--help", "-h":
    printUsage()
case "--version", "-v":
    print("FluxoraHTTPFixture v0.2.0 (development fixture server)")
case "--self-check":
    exit(runSelfCheck())
case "--demo":
    exit(runDemo())
default:
    print("unknown command '\(arguments[1])'")
    printUsage()
    exit(64)
}
