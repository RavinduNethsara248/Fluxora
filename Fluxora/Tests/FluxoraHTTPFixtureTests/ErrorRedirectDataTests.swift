import FluxoraHTTPFixtureSupport
import Foundation
import Testing

@Suite("Error scenarios")
struct ErrorScenarioTests {

    private func expectHTTPError(_ status: Int) throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .httpError(status)),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == status)
    }

    @Test func testERROR001_HTTP400() throws { try expectHTTPError(400) }
    @Test func testERROR002_HTTP401() throws { try expectHTTPError(401) }
    @Test func testERROR003_HTTP403() throws { try expectHTTPError(403) }
    @Test func testERROR004_HTTP404() throws { try expectHTTPError(404) }
    @Test func testERROR005_HTTP408() throws { try expectHTTPError(408) }
    @Test func testERROR006_HTTP429() throws { try expectHTTPError(429) }
    @Test func testERROR007_HTTP500() throws { try expectHTTPError(500) }
    @Test func testERROR008_HTTP502() throws { try expectHTTPError(502) }
    @Test func testERROR009_HTTP503() throws { try expectHTTPError(503) }
    @Test func testERROR010_HTTP504() throws { try expectHTTPError(504) }

    @Test func testERROR011_RateLimitedRetryAfterSeconds() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .rateLimited(retryAfter: FixtureScenario.RetryAfter(seconds: 120))
            ),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 429)
        #expect(response.headers["retry-after"] == "120")
    }

    @Test func testERROR012_RateLimitedRetryAfterDate() throws {
        let fixture = makeFixture(size: 1024)
        let date = Date(timeIntervalSince1970: 1_767_225_600)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .rateLimited(retryAfter: FixtureScenario.RetryAfter(date: date))
            ),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 429)
        #expect(response.headers["retry-after"] == "Thu, 01 Jan 2026 00:00:00 GMT")
    }
}

@Suite("Redirect scenarios")
struct RedirectScenarioTests {

    private func expectRedirect(_ status: Int) throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/start", fixture: fixture, behavior: .redirect(status: status, toPath: "/final")),
            FixtureScenario(path: "/final", fixture: fixture),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/start")
        #expect(response.status == status)
        #expect(response.headers["location"] == "http://127.0.0.1:\(server.boundPort)/final")
        #expect(response.headers["content-length"] == "0")
        #expect(response.body.isEmpty)
    }

    @Test func testREDIRECT001_Status301() throws { try expectRedirect(301) }
    @Test func testREDIRECT002_Status302() throws { try expectRedirect(302) }
    @Test func testREDIRECT003_Status307() throws { try expectRedirect(307) }
    @Test func testREDIRECT004_Status308() throws { try expectRedirect(308) }

    @Test func testREDIRECT005_LoopCycleDetected() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/a", fixture: fixture, behavior: .redirect(status: 302, toPath: "/b")),
            FixtureScenario(path: "/b", fixture: fixture, behavior: .redirect(status: 302, toPath: "/a")),
        ])
        defer { server.stop() }

        var visited: [String] = []
        var currentPath = "/a"
        var cycleDetected = false
        var hops = 0
        while hops < 6 {
            if visited.contains(currentPath) {
                cycleDetected = true
                break
            }
            visited.append(currentPath)
            let response = try rawRequest(port: server.boundPort, path: currentPath)
            #expect(response.status == 302)
            let location = try #require(response.headers["location"])
            let url = try #require(URL(string: location))
            #expect(url.host() == "127.0.0.1")
            currentPath = url.path()
            hops += 1
        }
        #expect(cycleDetected)
        #expect(visited == ["/a", "/b"])
        #expect(hops <= 6)
    }

    @Test func testREDIRECT006_ChainToFinalExactBody() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/a", fixture: fixture, behavior: .redirect(status: 302, toPath: "/b")),
            FixtureScenario(path: "/b", fixture: fixture, behavior: .redirect(status: 302, toPath: "/c")),
            FixtureScenario(path: "/c", fixture: fixture, behavior: .redirect(status: 307, toPath: "/final")),
            FixtureScenario(path: "/final", fixture: fixture),
        ])
        defer { server.stop() }

        var currentPath = "/a"
        var finalResponse: RawResponse?
        var hops = 0
        while hops < 6 {
            let response = try rawRequest(port: server.boundPort, path: currentPath)
            if response.status == 200 {
                finalResponse = response
                break
            }
            #expect([301, 302, 307, 308].contains(response.status))
            let location = try #require(response.headers["location"])
            let url = try #require(URL(string: location))
            currentPath = url.path()
            hops += 1
        }

        let final = try #require(finalResponse)
        #expect(currentPath == "/final")
        #expect(final.body.count == 1024)
        #expect(sha256Hex(final.body) == fixture.sha256())
        #expect(server.journal.requests(for: "/a") == 1)
        #expect(server.journal.requests(for: "/final") == 1)
    }
}

@Suite("Data scenarios")
struct DataScenarioTests {

    @Test func testDATA001_ExpectedSHA256CorrectMatchesServedBody() throws {
        let plain = makeFixture(size: 1024)
        let fixture = FixtureDescriptor(
            seed: 42, version: 1, size: 1024, expectedSHA256: plain.sha256()
        )
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        let expected = try #require(fixture.expectedSHA256)
        #expect(sha256Hex(response.body) == expected)
        #expect(fixture.sha256() == expected)
    }

    @Test func testDATA002_WrongExpectedSHA256Mismatches() throws {
        let wrong = String(repeating: "0", count: 64)
        let fixture = FixtureDescriptor(
            seed: 42, version: 1, size: 1024, expectedSHA256: wrong
        )
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        let expected = try #require(fixture.expectedSHA256)
        #expect(sha256Hex(response.body) != expected)
        #expect(fixture.sha256() != expected)
        // The served bytes themselves are still the genuine fixture bytes.
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testDATA003_CorruptedByteAt10Only() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .corruptedBytes(positions: [10])),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.body.count == 1024)
        let clean = fixture.chunk(offset: 0, count: 1024)
        var differing: [Int] = []
        for i in 0..<1024 where response.body[response.body.startIndex + i] != clean[clean.startIndex + i] {
            differing.append(i)
        }
        #expect(differing == [10])
        #expect(response.body[response.body.startIndex + 10]
            == clean[clean.startIndex + 10] ^ 0xFF)
    }

    @Test func testDATA004_CorruptedBytesAtEdgesAndMiddle() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .corruptedBytes(positions: [0, 100, 1023])
            ),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.body.count == 1024)
        let clean = fixture.chunk(offset: 0, count: 1024)
        var differing: [Int] = []
        for i in 0..<1024 where response.body[response.body.startIndex + i] != clean[clean.startIndex + i] {
            differing.append(i)
        }
        #expect(differing == [0, 100, 1023])
        for position in [0, 100, 1023] {
            #expect(response.body[response.body.startIndex + position]
                == clean[clean.startIndex + position] ^ 0xFF)
        }
        #expect(sha256Hex(response.body) != fixture.sha256())
    }

    @Test func testDATA005_DeclaredLengthGreaterThanBody() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .declaredLengthGreater(extraBytes: 1024)
            ),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.headers["content-length"] == "2048")
        #expect(response.body.count == 1024)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testDATA006_UnexpectedEncodingHeaderPlainBody() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .unexpectedEncoding("gzip")
            ),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.headers["content-encoding"] == "gzip")
        // Body is plain, uncompressed fixture bytes despite the header.
        #expect(response.body.count == 1024)
        #expect(response.body == fixture.chunk(offset: 0, count: 1024))
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testDATA007_HTMLInsteadOfContent() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .htmlInsteadOfContent),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        let contentType = try #require(response.headers["content-type"])
        #expect(contentType.lowercased().contains("text/html"))
        let bodyText = try #require(String(bytes: response.body, encoding: .utf8))
        #expect(bodyText.lowercased().hasPrefix("<!doctype html>"))
        #expect(sha256Hex(response.body) != fixture.sha256())
    }

    @Test func testDATA008_VersionSwitchRepresentationsDifferentSHA() throws {
        let fixture = makeFixture(seed: 42, version: 1, size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .versionSwitch(afterRequests: 1)),
        ])
        defer { server.stop() }

        let first = try rawRequest(port: server.boundPort, path: "/file")
        let second = try rawRequest(port: server.boundPort, path: "/file")
        #expect(first.status == 200)
        #expect(second.status == 200)
        let firstSHA = sha256Hex(first.body)
        let secondSHA = sha256Hex(second.body)
        #expect(firstSHA != secondSHA)
        #expect(firstSHA == FixtureDescriptor(seed: 42, version: 1, size: 1024).sha256())
        #expect(secondSHA == FixtureDescriptor(seed: 42, version: 2, size: 1024).sha256())
    }
}
