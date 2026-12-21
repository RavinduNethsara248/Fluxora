import Darwin
import Foundation
import Testing

@testable import FluxoraEngine

// Phase 22 engine security fixes: quarantine (H1), redirect
// revalidation (M3), partial-file symlink safety (M2), and
// the strong-ETag resume gate (M12). Pure/filesystem tests;
// transfer wiring is covered by the existing fixture suites.

private func phase22URL(_ string: String) throws -> URL {
    try #require(URL(string: string))
}

private func phase22TempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "fluxora-phase22-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true
    )
    return url
}

@Suite("Quarantine value (H1)")
struct QuarantineTests {
    @Test func valueFormat() throws {
        let uuid = try #require(UUID(
            uuidString: "123E4567-E89B-12D3-A456-426614174000"
        ))
        let value = Quarantine.value(
            agent: "Fluxora",
            date: Date(timeIntervalSince1970: 1_700_000_000),
            uuid: uuid
        )
        // 1700000000 == 0x6553F100.
        #expect(value == "0083;6553f100;Fluxora;"
            + "123e4567-e89b-12d3-a456-426614174000")
    }

    @Test func agentIsSanitized() {
        let value = Quarantine.value(
            agent: "Evil;Agent\nName",
            date: Date(timeIntervalSince1970: 0),
            uuid: UUID()
        )
        let fields = value.split(separator: ";")
        #expect(fields.count == 4)
        #expect(fields[2] == "Evil_Agent_Name")
        #expect(fields[1] == "0")
    }

    @Test func emptyAgentFallsBack() {
        let value = Quarantine.value(
            agent: "  ",
            date: Date(timeIntervalSince1970: -100),
            uuid: UUID()
        )
        #expect(value.hasPrefix("0083;0;Fluxora;"))
    }

    @Test func applySetsAttribute() throws {
        let directory = try phase22TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory.appendingPathComponent("file.bin")
        try Data([1, 2, 3]).write(to: file)
        Quarantine.apply(to: file)
        var buffer = [CChar](repeating: 0, count: 256)
        let length = getxattr(
            file.path, Quarantine.attributeName,
            &buffer, buffer.count, 0, 0
        )
        #expect(length > 0)
        let stored = String(cString: buffer)
        #expect(stored.hasPrefix("0083;"))
        #expect(stored.contains(";Fluxora;"))
        #expect(stored.split(separator: ";").count == 4)
    }

    @Test func applyToMissingFileDoesNotThrow() throws {
        let directory = try phase22TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        // Best-effort: silently does nothing.
        Quarantine.apply(
            to: directory.appendingPathComponent("nope.bin")
        )
    }
}

@Suite("Redirect validator (M3)")
struct RedirectValidatorTests {
    @Test func privateAndLoopbackHosts() {
        for host in [
            "127.0.0.1", "127.5.0.9", "10.0.0.1",
            "172.16.0.1", "172.31.255.255", "192.168.1.1",
            "169.254.1.1", "0.0.0.0", "0.1.2.3",
            "localhost", "foo.localhost", "printer.local",
            "LOCALHOST", "example.local.",
            "::1", "::", "fe80::1", "febf::1", "fc00::1",
            "fd12:3456::1", "[::1]", "fe80::1%25en0",
            "::ffff:127.0.0.1", "::ffff:10.0.0.1",
            "::ffff:7f00:1",
            "2130706433", "0x7f000001",
        ] {
            #expect(
                RedirectValidator.isPrivateOrLoopback(host: host),
                "\(host) should be non-public"
            )
        }
    }

    @Test func publicHosts() {
        for host in [
            "example.com", "8.8.8.8", "172.32.0.1",
            "172.15.0.1", "192.169.0.1", "11.0.0.1",
            "169.253.0.1", "1.1.1.1",
            "2606:4700:4700::1111", "fec0::1", "fbff::1",
            "localhost.example.com", "notlocal",
            "example.com.",
        ] {
            #expect(
                !RedirectValidator.isPrivateOrLoopback(host: host),
                "\(host) should be public"
            )
        }
    }

    @Test func publicToPublicAllowed() throws {
        #expect(RedirectValidator.validateRedirect(
            from: try phase22URL("https://example.com/a"),
            to: try phase22URL("https://cdn.example.net/b"),
            initial: try phase22URL("https://example.com/a")
        ))
        #expect(RedirectValidator.validateRedirect(
            from: try phase22URL("http://example.com/a"),
            to: try phase22URL("https://example.com/b"),
            initial: try phase22URL("http://example.com/a")
        ))
    }

    @Test func downgradeBlocked() throws {
        #expect(!RedirectValidator.validateRedirect(
            from: try phase22URL("https://example.com/a"),
            to: try phase22URL("http://example.com/b"),
            initial: try phase22URL("https://example.com/a")
        ))
    }

    @Test func nonWebSchemeAndUserinfoBlocked() throws {
        let from = try phase22URL("https://example.com/a")
        for target in [
            "file:///etc/passwd",
            "ftp://example.com/b",
            "https://user:pass@example.com/b",
            "https://user@example.com/b",
        ] {
            #expect(!RedirectValidator.validateRedirect(
                from: from,
                to: try phase22URL(target),
                initial: from
            ), "\(target) should be blocked")
        }
    }

    @Test func publicToPrivateBlocked() throws {
        let initial = try phase22URL("https://example.com/a")
        for target in [
            "https://127.0.0.1/admin",
            "https://192.168.1.1/router",
            "https://10.0.0.5/internal",
            "https://[::1]/admin",
            "https://localhost/admin",
            "https://169.254.169.254/latest/meta-data",
        ] {
            #expect(!RedirectValidator.validateRedirect(
                from: initial,
                to: try phase22URL(target),
                initial: initial
            ), "\(target) should be blocked")
        }
    }

    @Test func sameClassInitialAllowed() throws {
        // User typed a loopback URL: loopback redirects work,
        // but a bounce to a different non-public class does
        // not.
        let loopback = try phase22URL("http://127.0.0.1:8080/a")
        #expect(RedirectValidator.validateRedirect(
            from: loopback,
            to: try phase22URL("http://127.0.0.1:8080/b"),
            initial: loopback
        ))
        #expect(!RedirectValidator.validateRedirect(
            from: loopback,
            to: try phase22URL("http://192.168.1.1/b"),
            initial: loopback
        ))
        // LAN initial: LAN redirects work.
        let lan = try phase22URL("http://192.168.1.10/a")
        #expect(RedirectValidator.validateRedirect(
            from: lan,
            to: try phase22URL("http://10.0.0.2/b"),
            initial: lan
        ))
        // Non-public initial may still redirect outward.
        #expect(RedirectValidator.validateRedirect(
            from: lan,
            to: try phase22URL("https://example.com/b"),
            initial: lan
        ))
    }

    @Test func strippingUserinfo() throws {
        #expect(RedirectValidator.strippingUserinfo(
            try phase22URL("https://user:pass@example.com/a?x=1")
        ).absoluteString == "https://example.com/a?x=1")
        let clean = try phase22URL("https://example.com/a")
        #expect(
            RedirectValidator.strippingUserinfo(clean) == clean
        )
    }
}

@Suite("Strong ETag resume gate (M12)")
struct ETagValidatorTests {
    @Test func strongDetection() {
        #expect(ETagValidator.isStrong("\"abc\""))
        #expect(ETagValidator.isStrong("\"\""))
        #expect(!ETagValidator.isStrong("W/\"abc\""))
        #expect(!ETagValidator.isStrong("abc"))
        #expect(!ETagValidator.isStrong("\"abc"))
        #expect(!ETagValidator.isStrong(nil))
        #expect(!ETagValidator.isStrong(""))
    }

    @Test func resumeRequiresIdenticalStrong() {
        #expect(ETagValidator.resumeValidatorsMatch(
            recorded: "\"v1\"", probe: "\"v1\""
        ))
        #expect(!ETagValidator.resumeValidatorsMatch(
            recorded: "\"v1\"", probe: "\"v2\""
        ))
        #expect(!ETagValidator.resumeValidatorsMatch(
            recorded: nil, probe: "\"v1\""
        ))
        #expect(!ETagValidator.resumeValidatorsMatch(
            recorded: "\"v1\"", probe: nil
        ))
        #expect(!ETagValidator.resumeValidatorsMatch(
            recorded: "W/\"v1\"", probe: "W/\"v1\""
        ))
        #expect(!ETagValidator.resumeValidatorsMatch(
            recorded: nil, probe: nil
        ))
    }
}

@Suite("Partial file symlink safety (M2)")
struct PartialFileTests {
    @Test func createNewAndCollision() throws {
        let directory = try phase22TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let partial = directory.appendingPathComponent(".p.partial")
        let handle = try PartialFile.createNew(at: partial)
        try handle.write(contentsOf: Data([9, 9]))
        try handle.close()
        #expect(PartialFile.isRegularFile(at: partial))
        // Second creation collides instead of adopting.
        #expect(throws: DownloadError.self) {
            _ = try PartialFile.createNew(at: partial)
        }
    }

    @Test func createNewRefusesSymlink() throws {
        let directory = try phase22TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let target = directory.appendingPathComponent("victim.txt")
        try Data("keep me".utf8).write(to: target)
        let partial = directory.appendingPathComponent(".p.partial")
        try FileManager.default.createSymbolicLink(
            at: partial, withDestinationURL: target
        )
        #expect(!PartialFile.isRegularFile(at: partial))
        #expect(throws: DownloadError.self) {
            _ = try PartialFile.createNew(at: partial)
        }
        #expect(throws: DownloadError.self) {
            _ = try PartialFile.openExistingForWriting(at: partial)
        }
        #expect(
            try Data(contentsOf: target) == Data("keep me".utf8)
        )
    }

    @Test func truncatingReplacesSymlinkNotTarget() throws {
        let directory = try phase22TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let target = directory.appendingPathComponent("victim.txt")
        try Data("keep me".utf8).write(to: target)
        let partial = directory.appendingPathComponent(".p.partial")
        try FileManager.default.createSymbolicLink(
            at: partial, withDestinationURL: target
        )
        let handle = try PartialFile.openOrCreateTruncating(
            at: partial, totalBytes: 16
        )
        try handle.close()
        #expect(PartialFile.isRegularFile(at: partial))
        let size = try FileManager.default
            .attributesOfItem(atPath: partial.path)[.size]
            as? NSNumber
        #expect(size?.int64Value == 16)
        #expect(
            try Data(contentsOf: target) == Data("keep me".utf8)
        )
    }

    @Test func truncatingRegularFileAndDirectoryRefusal() throws {
        let directory = try phase22TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let partial = directory.appendingPathComponent(".p.partial")
        try Data(repeating: 7, count: 100).write(to: partial)
        let handle = try PartialFile.openOrCreateTruncating(
            at: partial, totalBytes: 10
        )
        try handle.close()
        let size = try FileManager.default
            .attributesOfItem(atPath: partial.path)[.size]
            as? NSNumber
        #expect(size?.int64Value == 10)

        let subdir = directory.appendingPathComponent("adir")
        try FileManager.default.createDirectory(
            at: subdir, withIntermediateDirectories: false
        )
        #expect(throws: DownloadError.self) {
            _ = try PartialFile.openOrCreateTruncating(
                at: subdir, totalBytes: 10
            )
        }
        #expect(throws: DownloadError.self) {
            _ = try PartialFile.openExistingForWriting(at: subdir)
        }
    }
}
