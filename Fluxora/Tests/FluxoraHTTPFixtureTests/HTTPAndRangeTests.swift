import FluxoraHTTPFixtureSupport
import Foundation
import Testing

@Suite("HTTP scenarios")
struct HTTPScenarioTests {

    @Test func testHTTP001_EmptyFile() throws {
        let fixture = makeFixture(size: 0)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.headComplete)
        #expect(response.headers["content-length"] == "0")
        #expect(response.body.isEmpty)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testHTTP002_OneByte() throws {
        let fixture = makeFixture(size: 1)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.headers["content-length"] == "1")
        #expect(response.body == Data([0x4B]))
        #expect(response.body == fixture.chunk(offset: 0, count: 1))
    }

    @Test func testHTTP003_Small1024ExactAndSHA() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.headers["content-length"] == "1024")
        #expect(response.headers["accept-ranges"] == "bytes")
        #expect(response.headers["content-type"] == "application/octet-stream")
        #expect(response.headers["connection"] == "close")
        #expect(response.body.count == 1024)
        #expect(response.body == fixture.chunk(offset: 0, count: 1024))
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testHTTP004_Medium1000000ExactSHA() throws {
        let fixture = makeFixture(size: 1_000_000)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file", timeoutSeconds: 10)
        #expect(response.status == 200)
        #expect(response.headers["content-length"] == "1000000")
        #expect(response.body.count == 1_000_000)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testHTTP005_UnknownLengthNoContentLength() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .unknownLength),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        #expect(response.headers["content-length"] == nil)
        #expect(response.body.count == 1024)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testHTTP006_ChunkedDechunkedExact() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .chunked),
        ])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        let transferEncoding = try #require(response.headers["transfer-encoding"])
        #expect(transferEncoding.lowercased().contains("chunked"))
        let dechunked = response.dechunkedBody
        #expect(dechunked.count == 1024)
        #expect(dechunked == fixture.chunk(offset: 0, count: 1024))
        #expect(sha256Hex(dechunked) == fixture.sha256())
    }

    @Test func testHTTP007_UnicodeFilename() throws {
        let fixture = makeFixture(size: 64)
        var scenario = FixtureScenario(path: "/file", fixture: fixture)
        scenario.filename = "résumé-文件.zip"
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        let disposition = try #require(response.headers["content-disposition"])
        // RFC 5987 extended form, percent-encoded UTF-8.
        #expect(disposition.lowercased().contains("filename*=utf-8''"))
        // é = C3 A9, 文 = E6 96 87, 件 = E4 BB B6 in UTF-8.
        let lowered = disposition.lowercased()
        #expect(lowered.contains("%c3%a9"))
        #expect(lowered.contains("%e6%96%87"))
        #expect(lowered.contains("%e4%bb%b6"))
        // Plain ASCII fallback is also present.
        #expect(disposition.contains("filename=\""))
        #expect(response.body.count == 64)
    }

    @Test func testHTTP008_SinhalaFilename() throws {
        let fixture = makeFixture(size: 64)
        let filename = "අලුත්-ගොනුව.zip"
        var scenario = FixtureScenario(path: "/file", fixture: fixture)
        scenario.filename = filename
        let server = try HTTPFixtureServer(scenarios: [scenario])
        defer { server.stop() }

        let response = try rawRequest(port: server.boundPort, path: "/file")
        #expect(response.status == 200)
        let disposition = try #require(response.headers["content-disposition"])
        #expect(disposition.lowercased().contains("filename*=utf-8''"))
        // Extract and percent-decode the filename* value; it must round-trip.
        let marker = "filename*=UTF-8''"
        let markerRange = try #require(disposition.range(of: marker, options: .caseInsensitive))
        let remainder = disposition[markerRange.upperBound...]
        let encoded = remainder.split(separator: ";", maxSplits: 1).first.map(String.init) ?? String(remainder)
        let decoded = try #require(encoded.removingPercentEncoding)
        #expect(decoded == filename)
    }

    @Test func testHTTP009_Head() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let head = try rawRequest(port: server.boundPort, method: "HEAD", path: "/file")
        #expect(head.status == 200)
        #expect(head.headers["content-length"] == "1024")
        #expect(head.headers["accept-ranges"] == "bytes")
        #expect(head.headers["etag"] != nil)
        #expect(head.body.isEmpty)

        // HEAD with Range: 206 headers, still no body.
        let rangedHead = try rawRequest(
            port: server.boundPort, method: "HEAD", path: "/file",
            headers: ["Range": "bytes=100-199"]
        )
        #expect(rangedHead.status == 206)
        #expect(rangedHead.headers["content-range"] == "bytes 100-199/1024")
        #expect(rangedHead.headers["content-length"] == "100")
        #expect(rangedHead.body.isEmpty)
    }

    @Test func testHTTP010_HeadUnsupported501GetOK() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .headUnsupported),
        ])
        defer { server.stop() }

        let head = try rawRequest(port: server.boundPort, method: "HEAD", path: "/file")
        #expect(head.status == 501)

        let get = try rawRequest(port: server.boundPort, path: "/file")
        #expect(get.status == 200)
        #expect(get.body.count == 1024)
        #expect(sha256Hex(get.body) == fixture.sha256())
    }
}

@Suite("Range scenarios")
struct RangeScenarioTests {

    @Test func testRANGE001_Bytes100To199() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=100-199"]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-range"] == "bytes 100-199/1024")
        #expect(response.headers["content-length"] == "100")
        #expect(response.body == fixture.chunk(offset: 100, count: 100))
    }

    @Test func testRANGE002_FirstByte() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=0-0"]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-range"] == "bytes 0-0/1024")
        #expect(response.headers["content-length"] == "1")
        #expect(response.body == Data([0x4B]))
    }

    @Test func testRANGE003_LastByte() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=1023-1023"]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-range"] == "bytes 1023-1023/1024")
        #expect(response.headers["content-length"] == "1")
        #expect(response.body == fixture.chunk(offset: 1023, count: 1))
    }

    @Test func testRANGE004_OpenEnded() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=900-"]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-range"] == "bytes 900-1023/1024")
        #expect(response.headers["content-length"] == "124")
        #expect(response.body == fixture.chunk(offset: 900, count: 124))
    }

    @Test func testRANGE005_Suffix() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=-100"]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-range"] == "bytes 924-1023/1024")
        #expect(response.headers["content-length"] == "100")
        #expect(response.body == fixture.chunk(offset: 924, count: 100))
    }

    @Test func testRANGE006_Unsatisfiable416() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=1024-2047"]
        )
        #expect(response.status == 416)
        #expect(response.headers["content-range"] == "bytes */1024")
        #expect(response.headers["content-length"] == "0")
        #expect(response.body.isEmpty)

        // Suffix of zero is also unsatisfiable.
        let zeroSuffix = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=-0"]
        )
        #expect(zeroSuffix.status == 416)
        #expect(zeroSuffix.headers["content-range"] == "bytes */1024")
    }

    @Test func testRANGE007_RangeIgnored() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .rangeIgnored),
        ])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=100-199"]
        )
        #expect(response.status == 200)
        #expect(response.headers["accept-ranges"] == nil)
        #expect(response.headers["content-range"] == nil)
        #expect(response.headers["content-length"] == "1024")
        #expect(response.body.count == 1024)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testRANGE008_WrongRangeStart() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .wrongRangeStart),
        ])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=100-199"]
        )
        #expect(response.status == 206)
        // Start and end are both shifted +1 relative to the actual body slice.
        #expect(response.headers["content-range"] == "bytes 101-200/1024")
        #expect(response.body == fixture.chunk(offset: 100, count: 100))
    }

    @Test func testRANGE009_WrongRangeEnd() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .wrongRangeEnd),
        ])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=100-199"]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-range"] == "bytes 100-198/1024")
        #expect(response.body == fixture.chunk(offset: 100, count: 100))
    }

    @Test func testRANGE010_WrongTotalSize() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .wrongTotalSize),
        ])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=100-199"]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-range"] == "bytes 100-199/1025")
        #expect(response.body == fixture.chunk(offset: 100, count: 100))
    }

    @Test func testRANGE011_PartialMissingContentRange() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .partialMissingContentRange),
        ])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=100-199"]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-range"] == nil)
        #expect(response.body == fixture.chunk(offset: 100, count: 100))
    }

    @Test func testRANGE012_RangeAdvertisedButIgnored() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .rangeAdvertisedButIgnored),
        ])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=100-199"]
        )
        #expect(response.status == 200)
        #expect(response.headers["accept-ranges"] == "bytes")
        #expect(response.headers["content-range"] == nil)
        #expect(response.body.count == 1024)
        #expect(sha256Hex(response.body) == fixture.sha256())
    }

    @Test func testRANGE013_RangeSupportedNotAdvertised() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .rangeSupportedNotAdvertised),
        ])
        defer { server.stop() }

        let full = try rawRequest(port: server.boundPort, path: "/file")
        #expect(full.status == 200)
        #expect(full.headers["accept-ranges"] == nil)

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=100-199"]
        )
        #expect(response.status == 206)
        #expect(response.headers["accept-ranges"] == nil)
        #expect(response.headers["content-range"] == "bytes 100-199/1024")
        #expect(response.body == fixture.chunk(offset: 100, count: 100))
    }

    @Test func testRANGE014_TruncatedPartial() throws {
        let fixture = makeFixture(size: 1024)
        let server = try HTTPFixtureServer(scenarios: [
            FixtureScenario(path: "/file", fixture: fixture, behavior: .truncatedPartial(afterBytes: 10)),
        ])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file", headers: ["Range": "bytes=0-99"]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-length"] == "100")
        #expect(response.headers["content-range"] == "bytes 0-99/1024")
        #expect(response.body.count == 10)
        #expect(response.body == fixture.chunk(offset: 0, count: 10))
    }

    @Test func testRANGE015_RangeBeyond4GB() throws {
        let fixture = makeFixture(size: 5_000_000_100)
        let server = try HTTPFixtureServer(scenarios: [FixtureScenario(path: "/file", fixture: fixture)])
        defer { server.stop() }

        let response = try rawRequest(
            port: server.boundPort, path: "/file",
            headers: ["Range": "bytes=5000000000-5000000015"]
        )
        #expect(response.status == 206)
        #expect(response.headers["content-range"] == "bytes 5000000000-5000000015/5000000100")
        #expect(response.headers["content-length"] == "16")
        #expect(response.body.count == 16)
        #expect(hexString(response.body) == "6d59b14792b523a63b249b61ef265680")
    }
}
