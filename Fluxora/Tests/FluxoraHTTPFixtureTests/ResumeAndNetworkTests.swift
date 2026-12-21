import FluxoraHTTPFixtureSupport
import Foundation
import Testing

@Suite("Resume scenarios")
struct ResumeScenarioTests {

    @Test func testRESUME001_StrongETag() throws {
        let fixture = makeFixture(seed: 42, version: 1, size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        // Derived strong ETag: "etag-<seed>-v<version>-<size>" (quotes included).
        #expect(response.headers["etag"] == "\"etag-42-v1-1024\"")
    }

    @Test func testRESUME002_WeakETagIfRangeWeakReturns200() throws {
        let fixture = makeFixture(size: 1024)
        var scenario = FixtureScenario(path: "/file", fixture: fixture)
        scenario.weakETag = "W/\"abc\""
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }

        let full = try rawRequest(port: server.boundPort, path: "/file")
        #expect(full.status == 200)
        #expect(full.headers["etag"] == "W/\"abc\"")

        // A weak validator in If-Range never matches for range purposes.
        let response = try rawRequest(
            port: server.boundPort, path: "/file",
            headers: ["Range": "bytes=100-199", "If-Range": "W/\"abc\""]
        )
        #expect(response.status == 200)
        #expect(response.headers["content-range"] == nil)
        #expect(response.body.count == 1024)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testRESUME003_OmitETag() throws {
        let fixture = makeFixture(size: 1024)
        var scenario = FixtureScenario(path: "/file", fixture: fixture)
        scenario.omitETag = true
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.headers["etag"] == nil)
        #expect(response.body.count == 1024)
    }

    @Test func testRESUME004_IfRangeMatchReturns206() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let full = try rawRequest(port: server.boundPort, path: "/file")
        let etag = try #require(full.headers["etag"])

        let response = try rawRequest(
            port: server.boundPort, path: "/file",
            headers: ["Range": "bytes=100-199", "If-Range": etag]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-range"] == "bytes 100-199/1024")
        #expect(response.body == fixture.chunk(offset: 100, count: 100))
    }

    @Test func testRESUME005_IfRangeMismatchReturns200() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file",
            headers: ["Range": "bytes=100-199", "If-Range": "\"etag-999-v9-1024\""]
        )
        #expect(response.status == 200)
        #expect(response.headers["content-range"] == nil)
        #expect(response.body.count == 1024)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testRESUME006_VersionSwitchETagChanges() throws {
        let fixture = makeFixture(seed: 42, version: 1, size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .versionSwitch(afterRequests: 1)),
        ])
        defer { server.stop() }

        let first = try rawRequest(port: server.boundPort, path: "/file")
        #expect(first.status == 200)
        #expect(first.headers["etag"] == "\"etag-42-v1-1024\"")

        let second = try rawRequest(port: server.boundPort, path: "/file")
        #expect(second.status == 200)
        #expect(second.headers["etag"] == "\"etag-42-v2-1024\"")
        #expect(second.headers["etag"] != first.headers["etag"])

        // The journal records which version each request was served.
        let entries = server.journal.all
        #expect(entries.count == 2)
        if entries.count == 2 {
            #expect(entries[0].servedVersion == 1)
            #expect(entries[1].servedVersion == 2)
        }
    }

    @Test func testRESUME007_VersionSwitchSameSizeContentChanges() throws {
        let fixture = makeFixture(seed: 42, version: 1, size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .versionSwitch(afterRequests: 1)),
        ])
        defer { server.stop() }

        let first = try rawRequest(port: server.boundPort, path: "/file")
        let second = try rawRequest(port: server.boundPort, path: "/file")
        #expect(first.body.count == 1024)
        #expect(second.body.count == 1024)
        #expect(first.body != second.body)
        #expect(sha256Hex(first.body) == fixture.sha256())
        let version2 = FixtureDescriptor(seed: 42, version: 2, size: 1024)
        #expect(sha256Hex(second.body) == version2.sha256())
    }

    @Test func testRESUME008_SizeSwitch() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .sizeSwitch(afterRequests: 1, newSize: 2048)
            ),
        ])
        defer { server.stop() }

        let first = try rawRequest(port: server.boundPort, path: "/file")
        #expect(first.status == 200)
        #expect(first.headers["content-length"] == "1024")
        #expect(first.body.count == 1024)

        let second = try rawRequest(port: server.boundPort, path: "/file")
        #expect(second.status == 200)
        #expect(second.headers["content-length"] == "2048")
        #expect(second.body.count == 2048)
        let bigger = FixtureDescriptor(seed: 42, version: 1, size: 2048)
        #expect(sha256Hex(second.body) == bigger.sha256())
    }

    @Test func testRESUME009_LastModifiedSwitch() throws {
        let fixture = makeFixture(size: 1024)
        let firstDate = "Wed, 01 Jan 2025 00:00:00 GMT"
        let secondDate = "Thu, 02 Jan 2025 00:00:00 GMT"
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .lastModifiedSwitch(afterRequests: 1, first: firstDate, second: secondDate)
            ),
        ])
        defer { server.stop() }

        let first = try rawRequest(port: server.boundPort, path: "/file")
        #expect(first.status == 200)
        #expect(first.headers["last-modified"] == firstDate)

        let second = try rawRequest(port: server.boundPort, path: "/file")
        #expect(second.status == 200)
        #expect(second.headers["last-modified"] == secondDate)
        #expect(second.headers["last-modified"] != first.headers["last-modified"])
    }

    @Test func testRESUME010_Expired410() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .expired),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 410)
    }
}

@Suite("Network scenarios")
struct NetworkScenarioTests {

    @Test func testNET001_DisconnectAfter10() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .disconnect(afterBytes: 10)),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.headers["content-length"] == "1024")
        #expect(response.body.count == 10)
        #expect(response.body == fixture.chunk(offset: 0, count: 10))
    }

    @Test func testNET002_DisconnectAfter512() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .disconnect(afterBytes: 512)),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.headers["content-length"] == "1024")
        #expect(response.body.count == 512)
        #expect(response.body == fixture.chunk(offset: 0, count: 512))
    }

    @Test func testNET003_DisconnectAfter1023Of1024() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .disconnect(afterBytes: 1023)),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.headers["content-length"] == "1024")
        #expect(response.body.count == 1023)
        #expect(response.body == fixture.chunk(offset: 0, count: 1023))
    }

    @Test func testNET004_Delayed200ms() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .delayed(delayMS: 200)),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.elapsed >= 0.18)
        #expect(response.body.count == 1024)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testNET005_StreamingExactAndSlow() throws {
        let fixture = makeFixture(size: 2048)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                // Generous chunk delay so requests overlap even on heavily loaded CI runners.
                behavior: .streaming(chunkSize: 256, delayMS: 500, disconnectAfterBytes: nil)
            ),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.elapsed >= 0.1)
        #expect(response.body.count == 2048)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testNET006_StallThenRestExact() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                behavior: .stall(afterBytes: 512, delayMS: 300)
            ),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.elapsed >= 0.28)
        #expect(response.body.count == 1024)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testNET007_CloseBeforeHeaders() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .closeBeforeHeaders),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.headComplete == false)
        #expect(response.status == 0)
    }

    @Test func testNET008_FailFirstTwoThenOK() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .failFirst(n: 2, with: 503)),
        ])
        defer { server.stop() }

        let first = try rawRequest(port: server.boundPort, path: "/file")
        let second = try rawRequest(port: server.boundPort, path: "/file")
        let third = try rawRequest(port: server.boundPort, path: "/file")
        #expect(first.status == 503)
        #expect(second.status == 503)
        #expect(third.status == 200)
        #expect(third.body.count == 1024)
        #expect(sha256Hex(third.body) == fixture.sha256())
    }

    @Test func testNET009_AlwaysFail503() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .alwaysFail(503)),
        ])
        defer { server.stop() }

        for _ in 0..<3 {
            let response = try rawRequest(port: server.boundPort, path: "/file")
            #expect(response.status == 503)
        }
        #expect(server.journal.requests(for: "/file") == 3)
    }

    @Test func testNET010_TenConcurrentStreamingRequests() throws {
        let fixture = makeFixture(size: 2048)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(
                path: "/file", fixture: fixture,
                // Generous chunk delay so requests overlap even on heavily loaded CI runners.
                behavior: .streaming(chunkSize: 256, delayMS: 500, disconnectAfterBytes: nil)
            ),
        ])
        defer { server.stop() }

        let port = server.boundPort
        let expectedSHA = fixture.sha256()
        let results = LockedBox<[Int: String]>([:])
        let failures = LockedBox<[String]>([])

        DispatchQueue.concurrentPerform(iterations: 10) { index in
            do {
                let response = try rawRequest(port: port, path: "/file", timeoutSeconds: 60) // Generous timeout for heavily loaded CI runners.)
                if response.status == 200, response.body.count == 2048 {
                    results.mutate { $0[index] = sha256Hex(response.body) }
                } else {
                    failures.mutate {
                        $0.append("index \(index): status \(response.status), bytes \(response.body.count)")
                    }
                }
            } catch {
                failures.mutate { $0.append("index \(index): \(error)") }
            }
        }

        #expect(failures.value.isEmpty)
        #expect(results.value.count == 10)
        for index in 0..<10 {
            #expect(results.value[index] == expectedSHA)
        }
        #expect(server.journal.requests(for: "/file") == 10)
        #expect(server.journal.observedPeakConcurrency >= 2)
    }
}
