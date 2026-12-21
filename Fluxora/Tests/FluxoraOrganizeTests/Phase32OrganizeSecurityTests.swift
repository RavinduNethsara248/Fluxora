import FluxoraOrganize
import Foundation
import Testing

// Phase 32 (specialist A): case-insensitive zip-slip
// identity, extraction environment allowlist.

@Suite("Phase 32 archive case folding")
struct Phase32ArchiveCaseTests {
    @Test func caseVariantTypeSwapRejected() {
        // APFS: "A" and "a" are the same name. A file
        // "A" plus "a/b" writes through the file/link.
        let rejection = ArchiveEntryValidator.rejection(
            entries: [
                ArchiveEntry(path: "A"),
                ArchiveEntry(path: "a/b"),
            ]
        )
        #expect(rejection != nil)
    }

    @Test func caseVariantDuplicateRejected() {
        let rejection = ArchiveEntryValidator.rejection(
            entries: [
                ArchiveEntry(path: "Readme.txt"),
                ArchiveEntry(path: "README.txt"),
            ]
        )
        #expect(rejection != nil)
    }

    @Test func caseVariantDirectoriesStillPass() {
        let rejection = ArchiveEntryValidator.rejection(
            entries: [
                ArchiveEntry(path: "Docs/", isDirectory: true),
                ArchiveEntry(path: "docs/", isDirectory: true),
                ArchiveEntry(path: "docs/readme.txt"),
            ]
        )
        #expect(rejection == nil)
    }

    @Test func extractionEnvironmentAllowlist() {
        let env = ArchiveExtractor.extractionEnvironment(
            from: [
                "PATH": "/tmp/evil",
                "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
                "SECRET_TOKEN": "hunter2",
                "HOME": "/Users/x",
                "LANG": "en_US.UTF-8",
                "TMPDIR": "/tmp",
            ]
        )
        #expect(env["DYLD_INSERT_LIBRARIES"] == nil)
        #expect(env["SECRET_TOKEN"] == nil)
        #expect(env["HOME"] == nil)
        #expect(env["PATH"]?.contains("/tmp/evil") == false)
        #expect(env["LANG"] == "en_US.UTF-8")
        #expect(env["TMPDIR"] == "/tmp")
    }
}
