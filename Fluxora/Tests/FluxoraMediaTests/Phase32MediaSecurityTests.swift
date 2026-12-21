import Foundation
import Testing

@testable import FluxoraMedia

// Phase 32 (specialist A): media SSRF gate,
// max-filesize/no-overwrites, tool trust policy.
// H1 exact-argv lives in Phase32MediaTests.

private func phase32SecurityRequest(
    _ url: String,
    maxFileSizeBytes: Int64? = nil,
    allowPrivateHost: Bool = true
) throws -> MediaRequest {
    MediaRequest(
        url: try #require(URL(string: url)),
        format: .bestVideo,
        destinationDirectory: URL(
            fileURLWithPath: "/tmp/fluxora-phase32-test",
            isDirectory: true
        ),
        maxFileSizeBytes: maxFileSizeBytes,
        allowPrivateHost: allowPrivateHost
    )
}

@Suite("Phase 32 media argument additions")
struct Phase32MediaArgumentAdditionTests {
    @Test func noOverwritesAndMaxFilesize() throws {
        let capped = MediaArguments.build(
            request: try phase32SecurityRequest(
                "https://example.com/watch?v=1",
                maxFileSizeBytes: 1_000_000
            )
        )
        #expect(capped.contains("--no-overwrites"))
        let index = try #require(
            capped.firstIndex(of: "--max-filesize")
        )
        #expect(capped[index + 1] == "1000000")
        let uncapped = MediaArguments.build(
            request: try phase32SecurityRequest(
                "https://example.com/watch?v=1"
            )
        )
        #expect(!uncapped.contains("--max-filesize"))
    }
}

@Suite("Phase 32 media SSRF gate")
struct Phase32MediaSSRFTests {
    @Test func privateHostsRefusedWhenForbidden() throws {
        let blocked = [
            "http://127.0.0.1/admin",
            "http://10.0.0.5/video",
            "http://192.168.1.1/video",
            "http://172.16.0.9/video",
            "http://[::1]/video",
            "http://[::ffff:127.0.0.1]/video",
            "http://[2002:7f00:1::]/video",
            "http://0x7f.0.0.1/video",
            "http://2130706433/video",
            "http://0177.0.0.1/video",
            "http://localhost:8096/video",
            "http://nas.local/video",
            "http://169.254.169.254/latest/meta-data",
        ]
        for text in blocked {
            let url = try #require(URL(string: text))
            let error = MediaURLValidator.validationError(
                for: url, allowPrivateHost: false
            )
            #expect(error == .privateHost)
        }
    }

    @Test func publicAndTypedPrivateAllowed() throws {
        let publicURL = try #require(
            URL(string: "https://www.youtube.com/watch?v=x")
        )
        #expect(MediaURLValidator.isValid(
            publicURL, allowPrivateHost: false
        ))
        let lan = try #require(
            URL(string: "http://192.168.1.10:8096/video")
        )
        #expect(MediaURLValidator.isValid(lan))
        let request = try phase32SecurityRequest(
            "http://192.168.1.10/video",
            allowPrivateHost: false
        )
        #expect(throws: MediaURLValidationError.privateHost) {
            try request.validate()
        }
    }
}

@Suite("Phase 32 tool trust")
struct Phase32ToolTrustTests {
    @Test func directoryPolicyFailClosed() {
        #expect(ToolDiscovery.isTrustedSearchDirectory(
            "/opt/homebrew/bin", posixPermissions: 0o755
        ))
        // Santa fix: Homebrew prefixes are routinely
        // 0o775 (group admin); group-writable is
        // allowed, world-writable still refuses.
        #expect(ToolDiscovery.isTrustedSearchDirectory(
            "/opt/homebrew/bin", posixPermissions: 0o775
        ))
        #expect(!ToolDiscovery.isTrustedSearchDirectory(
            "/opt/homebrew/bin", posixPermissions: 0o777
        ))
        #expect(!ToolDiscovery.isTrustedSearchDirectory(
            "/opt/homebrew/bin", posixPermissions: 0o757
        ))
        #expect(!ToolDiscovery.isTrustedSearchDirectory(
            "/opt/homebrew/bin", posixPermissions: nil
        ))
        #expect(!ToolDiscovery.isTrustedSearchDirectory(
            "relative/bin", posixPermissions: 0o755
        ))
    }

    @Test func toolFilePolicy() {
        let dir = "/opt/homebrew/bin"
        let inside =
            "/opt/homebrew/Cellar/yt-dlp/1/bin/yt-dlp"
        #expect(ToolDiscovery.isTrustedToolFile(
            resolvedPath: inside,
            searchDirectory: dir,
            posixPermissions: 0o755,
            ownerID: 501,
            currentUserID: 501,
            isRegularFile: true
        ))
        #expect(ToolDiscovery.isTrustedToolFile(
            resolvedPath: "/usr/bin/ffmpeg",
            searchDirectory: "/usr/bin",
            posixPermissions: 0o755,
            ownerID: 0,
            currentUserID: 501,
            isRegularFile: true
        ))
        #expect(!ToolDiscovery.isTrustedToolFile(
            resolvedPath: "/Users/x/evil/yt-dlp",
            searchDirectory: dir,
            posixPermissions: 0o755,
            ownerID: 501,
            currentUserID: 501,
            isRegularFile: true
        ))
        // Group-writable tool file: allowed (Homebrew
        // 0o775 rationale); world-writable: refused.
        #expect(ToolDiscovery.isTrustedToolFile(
            resolvedPath: inside,
            searchDirectory: dir,
            posixPermissions: 0o775,
            ownerID: 501,
            currentUserID: 501,
            isRegularFile: true
        ))
        #expect(!ToolDiscovery.isTrustedToolFile(
            resolvedPath: inside,
            searchDirectory: dir,
            posixPermissions: 0o777,
            ownerID: 501,
            currentUserID: 501,
            isRegularFile: true
        ))
        #expect(!ToolDiscovery.isTrustedToolFile(
            resolvedPath: inside,
            searchDirectory: dir,
            posixPermissions: 0o755,
            ownerID: 502,
            currentUserID: 501,
            isRegularFile: true
        ))
        #expect(!ToolDiscovery.isTrustedToolFile(
            resolvedPath: inside,
            searchDirectory: dir,
            posixPermissions: 0o755,
            ownerID: 501,
            currentUserID: 501,
            isRegularFile: false
        ))
    }
}
