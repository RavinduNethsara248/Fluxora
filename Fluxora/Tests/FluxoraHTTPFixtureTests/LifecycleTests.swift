import FluxoraHTTPFixtureSupport
import Foundation
import Testing

@Suite("Server lifecycle")
struct LifecycleTests {

    @Test func fiftyStartStopIterationsEachServingOneRequest() throws {
        let fixture = makeFixture(size: 256)
        for _ in 0..<50 {
            let server = try HTTPFixtureServer(scenarios: [
                FixtureScenario(path: "/file", fixture: fixture),
            ])
            let response = try rawRequest(port: server.boundPort, path: "/file")
            #expect(response.status == 200)
            #expect(response.body.count == 256)
            #expect(sha256Hex(response.body) == fixture.sha256())
            #expect(server.boundAddress == "127.0.0.1")
            #expect(server.boundPort > 0)
            server.stop()
        }
    }

    @Test func twoServersIsolation() throws {
        // Same path, different seeds: bodies and journals stay independent,
        // and failFirst state on one server does not leak into the other.
        let fixtureA = FixtureDescriptor(seed: 42, version: 1, size: 1024)
        let fixtureB = FixtureDescriptor(seed: 99, version: 1, size: 1024)
        let serverA = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixtureA, behavior: .failFirst(n: 1, with: 503)),
        ])
        defer { serverA.stop() }
        let serverB = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixtureB, behavior: .failFirst(n: 1, with: 503)),
        ])
        defer { serverB.stop() }

        #expect(serverA.boundPort != serverB.boundPort)

        // First request to each fails independently.
        let aFirst = try rawRequest(port: serverA.boundPort, path: "/file")
        #expect(aFirst.status == 503)
        let bFirst = try rawRequest(port: serverB.boundPort, path: "/file")
        #expect(bFirst.status == 503)

        // Second request to each succeeds with its own seed's bytes.
        let aSecond = try rawRequest(port: serverA.boundPort, path: "/file")
        #expect(aSecond.status == 200)
        #expect(sha256Hex(aSecond.body) == fixtureA.sha256())
        let bSecond = try rawRequest(port: serverB.boundPort, path: "/file")
        #expect(bSecond.status == 200)
        #expect(sha256Hex(bSecond.body) == fixtureB.sha256())
        #expect(aSecond.body != bSecond.body)

        // Journals are independent.
        #expect(serverA.journal.requests(for: "/file") == 2)
        #expect(serverB.journal.requests(for: "/file") == 2)
        #expect(serverA.journal.all.count == 2)
        #expect(serverB.journal.all.count == 2)
    }

    @Test func journalAccuracy() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
            FixtureScenario(path: "/other", fixture: fixture),
        ])
        defer { server.stop() }

        let full = try rawRequest(port: server.boundPort, path: "/file")
        #expect(full.status == 200)
        let etag = try #require(full.headers["etag"])

        let ranged = try rawRequest(
            port: server.boundPort, path: "/file",
            headers: ["Range": "bytes=100-199", "If-Range": etag]
        )
        #expect(ranged.status == 206)

        let other = try rawRequest(port: server.boundPort, path: "/other")
        #expect(other.status == 200)

        let entries = server.journal.all
        #expect(entries.count == 3)
        // Sequence starts at 1 and is strictly monotonic.
        #expect(entries.map(\.sequence) == [1, 2, 3])

        // Per-path counts.
        #expect(server.journal.requests(for: "/file") == 2)
        #expect(server.journal.requests(for: "/other") == 1)
        #expect(server.journal.requests(for: "/never-requested") == 0)

        guard entries.count == 3 else { return }

        #expect(entries[0].path == "/file")
        #expect(entries[0].method == "GET")
        #expect(entries[0].range == nil)
        #expect(entries[0].ifRange == nil)
        #expect(entries[0].statusCode == 200)
        #expect(entries[0].bodyBytesSubmitted == Int64(full.body.count))
        #expect(entries[0].bodyBytesSubmitted == 1024)

        #expect(entries[1].path == "/file")
        #expect(entries[1].method == "GET")
        #expect(entries[1].range == "bytes=100-199")
        #expect(entries[1].ifRange == etag)
        #expect(entries[1].statusCode == 206)
        #expect(entries[1].bodyBytesSubmitted == Int64(ranged.body.count))
        #expect(entries[1].bodyBytesSubmitted == 100)

        #expect(entries[2].path == "/other")
        #expect(entries[2].statusCode == 200)
        #expect(entries[2].bodyBytesSubmitted == 1024)

    }

    @Test func journalResetClearsEntries() throws {
        let fixture = makeFixture(size: 64)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }

        _ = try rawRequest(port: server.boundPort, path: "/file")
        #expect(server.journal.all.count == 1)
        server.journal.reset()
        #expect(server.journal.all.isEmpty)
        #expect(server.journal.requests(for: "/file") == 0)
    }

    @Test func stopIsIdempotent() throws {
        let fixture = makeFixture(size: 64)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        server.stop()
        server.stop()
        // A third call for good measure; none of them may crash or throw.
        server.stop()
    }

    @Test func baseURLAndURLForPath() throws {
        let fixture = makeFixture(size: 64)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }

        #expect(server.baseURL.host() == "127.0.0.1")
        #expect(server.baseURL.port == server.boundPort)
        let url = server.url(forPath: "/file")
        #expect(url.host() == "127.0.0.1")
        #expect(url.port == server.boundPort)
        #expect(url.path() == "/file")
    }
}

@Suite("URLSession integration")
struct URLSessionIntegrationTests {

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        return URLSession(configuration: configuration)
    }

    @Test func urlSessionNormalGETExactBytes() async throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        let (data, response) = try await session.data(from: server.url(forPath: "/file"))
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(data.count == 1024)
        #expect(sha256Hex(data) == fixture.sha256())
    }

    @Test func urlSessionRedirectChainFollowedTo200() async throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/a", fixture: fixture, behavior: .redirect(status: 302, toPath: "/b")),
            FixtureScenario(path: "/b", fixture: fixture, behavior: .redirect(status: 307, toPath: "/final")),
            FixtureScenario(path: "/final", fixture: fixture),
        ])
        defer { server.stop() }

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        let (data, response) = try await session.data(from: server.url(forPath: "/a"))
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 200)
        #expect(http.url?.path() == "/final")
        #expect(data.count == 1024)
        #expect(sha256Hex(data) == fixture.sha256())
    }

    @Test func urlSessionRangeRequest206() async throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture),
        ])
        defer { server.stop() }

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: server.url(forPath: "/file"))
        request.setValue("bytes=100-199", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 206)
        #expect(http.value(forHTTPHeaderField: "Content-Range") == "bytes 100-199/1024")
        #expect(data.count == 100)
        #expect(data == fixture.chunk(offset: 100, count: 100))
    }
}
