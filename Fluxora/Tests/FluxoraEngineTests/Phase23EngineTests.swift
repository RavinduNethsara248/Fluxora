import Darwin
import Foundation
import Testing

@testable import FluxoraEngine

// Phase 23 engine hardening: bidi/format filename
// stripping + stored-name re-sanitization, DNS-rebinding
// resolved-host policy, classifier alignment, and
// dangling-symlink-safe finalize. Pure/filesystem tests;
// no network (resolver is injected).

private func phase23URL(_ string: String) throws -> URL {
    try #require(URL(string: string))
}

private func phase23TempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "fluxora-phase23-\(UUID().uuidString)",
            isDirectory: true
        )
    try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true
    )
    return url
}

@Suite("Filename bidi/format stripping (Phase 23)")
struct Phase23FilenameTests {
    @Test func bidiOverrideSpoofRemoved() {
        // Renders as "reportexe.pdf" if the override is
        // honored; the real extension is .exe.
        let spoofed = "report\u{202E}fdp.exe"
        #expect(
            FilenameSanitizer.sanitize(spoofed)
                == "reportfdp.exe"
        )
    }

    @Test func allFormatRangesStripped() {
        let scalars: [Unicode.Scalar] = [
            "\u{061C}",
            "\u{200B}", "\u{200C}", "\u{200D}",
            "\u{200E}", "\u{200F}",
            "\u{202A}", "\u{202B}", "\u{202C}",
            "\u{202D}", "\u{202E}",
            "\u{2060}",
            "\u{2066}", "\u{2067}", "\u{2068}",
            "\u{2069}",
            "\u{FEFF}",
        ]
        for scalar in scalars {
            let name = "a\(scalar)b.txt"
            #expect(
                FilenameSanitizer.sanitize(name) == "ab.txt",
                "U+\(String(scalar.value, radix: 16))"
            )
        }
    }

    @Test func legitimateUnicodePreserved() {
        // Sinhala + ZWJ-free text survives; only the
        // listed format scalars go.
        let name = "අකුරු.pdf"
        #expect(FilenameSanitizer.sanitize(name) == name)
        #expect(
            FilenameSanitizer.sanitize("résumé (final).pdf")
                == "résumé (final).pdf"
        )
    }

    @Test func sanitizedOrDefaultForStoredNames() {
        #expect(
            FilenameSanitizer.sanitizedOrDefault(
                "\u{202E}\u{FEFF}"
            ) == FilenameSanitizer.defaultName
        )
        #expect(
            FilenameSanitizer.sanitizedOrDefault(
                "../../etc/passwd"
            ) == "-..-etc-passwd"
        )
        #expect(
            FilenameSanitizer.sanitizedOrDefault("ok.zip")
                == "ok.zip"
        )
    }

    @Test func determineFilenameStripsBidi() throws {
        let url = try phase23URL(
            "https://example.com/files/report.pdf"
        )
        let name = FilenameSanitizer.determineFilename(
            contentDisposition:
                "attachment; filename=\"a\u{2066}b.exe\"",
            finalURL: url
        )
        #expect(name == "ab.exe")
    }
}

@Suite("Host classifier alignment (Phase 23)")
struct Phase23HostClassTests {
    @Test func nonPublicLiterals() {
        for host in [
            "127.0.0.1", "10.0.0.5", "172.16.0.1",
            "172.31.255.255", "192.168.1.1",
            "100.64.0.1", "100.127.0.1", // CGNAT
            "169.254.1.1", "0.0.0.0",
            "192.0.2.1", "198.51.100.1", "203.0.113.1",
            "198.18.0.1", "224.0.0.1", "255.255.255.255",
            "::1", "::", "fe80::1", "febf::1",
            "fc00::1", "fd00::1", "ff02::1",
            "2001:db8::1", "100::1",
            "::ffff:127.0.0.1", "::ffff:7f00:1",
            "64:ff9b::127.0.0.1", "64:ff9b::7f00:1",
            "2002:7f00:1::1", // 6to4 loopback
            "localhost", "x.localhost", "nas.local",
            "db.internal", "router.home.arpa",
            // inet_aton spellings fail closed:
            "127.1", "0177.0.0.1", "0x7f.0.0.1",
            "2130706433", "0x7f000001",
        ] {
            #expect(
                RedirectValidator.isPrivateOrLoopback(
                    host: host
                ),
                "\(host) should be non-public"
            )
        }
    }

    @Test func publicLiterals() {
        for host in [
            "8.8.8.8", "1.1.1.1", "172.32.0.1",
            "100.128.0.1", "192.169.0.1",
            "2606:4700:4700::1111",
            "2002:808:808::1", // 6to4 public
            "example.com", "example.com.",
            "localhost.example.com",
        ] {
            #expect(
                !RedirectValidator.isPrivateOrLoopback(
                    host: host
                ),
                "\(host) should be public"
            )
        }
    }
}

@Suite("Resolved-host rebinding policy (Phase 23)")
struct Phase23ResolvedHostTests {
    private func decision(
        url: String,
        initial: String,
        answers: [String]
    ) throws -> RedirectValidator.ResolvedHostDecision {
        RedirectValidator.resolvedHostDecision(
            url: try phase23URL(url),
            initialURL: try phase23URL(initial),
            resolver: { _ in answers }
        )
    }

    @Test func publicNameResolvingPrivateBlocked() throws {
        #expect(try decision(
            url: "https://evil.example/file",
            initial: "https://evil.example/file",
            answers: ["93.184.216.34", "127.0.0.1"]
        ) == .blockedNonPublic)
        #expect(try decision(
            url: "https://evil.example/file",
            initial: "https://evil.example/file",
            answers: ["::ffff:127.0.0.1"]
        ) == .blockedNonPublic)
        #expect(try decision(
            url: "https://evil.example/file",
            initial: "https://evil.example/file",
            answers: ["fd00::5"]
        ) == .blockedNonPublic)
    }

    @Test func publicNameResolvingPublicAllowed() throws {
        #expect(try decision(
            url: "https://example.com/file",
            initial: "https://example.com/file",
            answers: ["93.184.216.34", "2606:2800::1"]
        ) == .allowed)
    }

    @Test func redirectHopToRebindingNameBlocked() throws {
        #expect(try decision(
            url: "https://cdn.evil.example/file",
            initial: "https://example.com/file",
            answers: ["192.168.1.10"]
        ) == .blockedNonPublic)
    }

    @Test func sameClassPrivateLiteralInitialAllowed()
        throws
    {
        // User typed a LAN literal; a name resolving to
        // the same private class may be followed.
        #expect(try decision(
            url: "http://nas.example/file",
            initial: "http://192.168.1.5/file",
            answers: ["192.168.1.6"]
        ) == .allowed)
        // But not into loopback from a private start.
        #expect(try decision(
            url: "http://nas.example/file",
            initial: "http://192.168.1.5/file",
            answers: ["127.0.0.1"]
        ) == .blockedNonPublic)
        // Mixed public+private from a private start:
        // the private answer is same-class, allowed.
        #expect(try decision(
            url: "http://nas.example/file",
            initial: "http://192.168.1.5/file",
            answers: ["192.168.1.6", "93.184.216.34"]
        ) == .allowed)
    }

    @Test func literalInitialNeedsNoResolution() throws {
        // Fixture servers: 127.0.0.1 initial is allowed
        // and the resolver must not be consulted.
        let result = RedirectValidator
            .resolvedHostDecision(
                url: try phase23URL(
                    "http://127.0.0.1:8080/file"
                ),
                initialURL: try phase23URL(
                    "http://127.0.0.1:8080/file"
                ),
                resolver: { _ in
                    throw HostResolver.ResolutionError
                        .noAddresses(host: "unused")
                }
            )
        #expect(result == .allowed)
    }

    @Test func literalHopFromPublicBlocked() throws {
        #expect(try decision(
            url: "http://127.0.0.1/admin",
            initial: "https://example.com/file",
            answers: []
        ) == .blockedNonPublic)
    }

    @Test func resolutionFailureIsDistinct() throws {
        let result = RedirectValidator
            .resolvedHostDecision(
                url: try phase23URL(
                    "https://example.com/file"
                ),
                initialURL: try phase23URL(
                    "https://example.com/file"
                ),
                resolver: { _ in
                    throw HostResolver.ResolutionError
                        .failed(host: "example.com", code: -2)
                }
            )
        #expect(result == .resolutionFailed)
        #expect(try decision(
            url: "https://example.com/file",
            initial: "https://example.com/file",
            answers: []
        ) == .resolutionFailed)
    }

    @Test func userinfoAndSchemeBlocked() throws {
        #expect(try decision(
            url: "https://user:pass@example.com/file",
            initial: "https://example.com/file",
            answers: ["93.184.216.34"]
        ) == .blockedNonPublic)
        #expect(try decision(
            url: "ftp://example.com/file",
            initial: "https://example.com/file",
            answers: ["93.184.216.34"]
        ) == .blockedNonPublic)
    }

    @Test func needsResolutionClassification() {
        for host in [
            "example.com", "cdn.example.co.uk",
            "host-name.example",
        ] {
            #expect(
                RedirectValidator.needsResolution(
                    host: host
                ),
                "\(host)"
            )
        }
        for host in [
            "127.0.0.1", "::1", "[::1]", "localhost",
            "nas.local", "0177.0.0.1", "127.1",
            "2130706433",
        ] {
            #expect(
                !RedirectValidator.needsResolution(
                    host: host
                ),
                "\(host)"
            )
        }
    }

    @Test func asyncLiteralLoopbackAllowed() async throws {
        let url = try phase23URL("http://127.0.0.1/file")
        #expect(await RedirectValidator
            .validateResolvedHost(
                url: url, initialURL: url
            ))
    }
}

@Suite("Finalize dangling symlink (Phase 23)")
struct Phase23FinalizeTests {
    @Test func danglingSymlinkCountsAsExisting() throws {
        let directory = try phase23TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let candidate = directory
            .appendingPathComponent("file.zip")
        try FileManager.default.createSymbolicLink(
            at: candidate,
            withDestinationURL: directory
                .appendingPathComponent("missing-target")
        )
        #expect(!FileManager.default.fileExists(
            atPath: candidate.path
        ))
        #expect(FinalizeMove
            .existsIncludingDanglingSymlink(at: candidate))

        let partial = directory
            .appendingPathComponent(".partial")
        try Data("bytes".utf8).write(to: partial)
        // Collision, not overwrite/follow: returns false
        // and the symlink is untouched.
        #expect(try !FinalizeMove.moveWithoutOverwriting(
            partialURL: partial, candidateURL: candidate
        ))
        #expect(FinalizeMove
            .existsIncludingDanglingSymlink(at: candidate))
        #expect(FileManager.default.fileExists(
            atPath: partial.path
        ))
    }

    @Test func moveToFreeNameSucceeds() throws {
        let directory = try phase23TempDirectory()
        defer {
            try? FileManager.default.removeItem(at: directory)
        }
        let partial = directory
            .appendingPathComponent(".partial")
        try Data("bytes".utf8).write(to: partial)
        let candidate = directory
            .appendingPathComponent("file.zip")
        #expect(try FinalizeMove.moveWithoutOverwriting(
            partialURL: partial, candidateURL: candidate
        ))
        #expect(
            try Data(contentsOf: candidate)
                == Data("bytes".utf8)
        )
        #expect(!FileManager.default.fileExists(
            atPath: partial.path
        ))
    }
}
