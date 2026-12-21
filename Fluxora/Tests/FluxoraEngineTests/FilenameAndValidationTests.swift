import FluxoraEngine
import Foundation
import Testing

@Suite("Filename sanitization")
struct FilenameSanitizationTests {

    @Test func traversalAndSeparatorsNeutralized() {
        #expect(FilenameSanitizer.sanitize("../../etc/passwd") == "-..-etc-passwd")
        #expect(FilenameSanitizer.sanitize("a/b\\c:d.txt") == "a-b-c-d.txt")
        #expect(!FilenameSanitizer.sanitize("../secret").contains("/"))
    }

    @Test func leadingDotsStripped() {
        #expect(FilenameSanitizer.sanitize(".hidden.txt") == "hidden.txt")
        #expect(FilenameSanitizer.sanitize("...file") == "file")
        #expect(FilenameSanitizer.sanitize(".") == "")
        #expect(FilenameSanitizer.sanitize("..") == "")
    }

    @Test func emptyAndWhitespaceNames() {
        #expect(FilenameSanitizer.sanitize("") == "")
        #expect(FilenameSanitizer.sanitize("   ") == "")
        #expect(FilenameSanitizer.sanitize("name.txt  ") == "name.txt")
        #expect(FilenameSanitizer.sanitize("name...") == "name")
    }

    @Test func controlCharactersRemoved() {
        #expect(FilenameSanitizer.sanitize("a\u{0000}b\u{001F}c.txt") == "abc.txt")
        #expect(FilenameSanitizer.sanitize("line\nbreak.txt") == "linebreak.txt")
    }

    @Test func reservedNamesPrefixed() {
        #expect(FilenameSanitizer.sanitize("CON") == "_CON")
        #expect(FilenameSanitizer.sanitize("nul.txt") == "_nul.txt")
        #expect(FilenameSanitizer.sanitize("COM1") == "_COM1")
        #expect(FilenameSanitizer.sanitize("console.txt") == "console.txt")
    }

    @Test func veryLongNameBoundedPreservingExtension() {
        let long = String(repeating: "a", count: 500) + ".zip"
        let sanitized = FilenameSanitizer.sanitize(long)
        #expect(sanitized.utf8.count <= FilenameSanitizer.maxUTF8Bytes)
        #expect(sanitized.hasSuffix(".zip"))

        // Multi-byte characters are never split mid-grapheme.
        let longUnicode = String(repeating: "අ", count: 300) + ".txt"
        let sanitizedUnicode = FilenameSanitizer.sanitize(longUnicode)
        #expect(sanitizedUnicode.utf8.count <= FilenameSanitizer.maxUTF8Bytes)
        #expect(sanitizedUnicode.hasSuffix(".txt"))
    }

    @Test func unicodePreserved() {
        #expect(FilenameSanitizer.sanitize("résumé-文件.zip") == "résumé-文件.zip")
        #expect(FilenameSanitizer.sanitize("අලුත්-ගොනුව.zip") == "අලුත්-ගොනුව.zip")
    }

    @Test func contentDispositionRFC5987Preferred() {
        let header = "attachment; filename=\"fallback.zip\"; "
            + "filename*=UTF-8''r%C3%A9sum%C3%A9.zip"
        #expect(FilenameSanitizer.filename(fromContentDisposition: header) == "résumé.zip")
    }

    @Test func contentDispositionPlainAndQuotedSemicolon() {
        #expect(
            FilenameSanitizer.filename(
                fromContentDisposition: "attachment; filename=\"report; final.pdf\""
            ) == "report; final.pdf"
        )
        #expect(
            FilenameSanitizer.filename(
                fromContentDisposition: "attachment; filename=plain.txt"
            ) == "plain.txt"
        )
        #expect(FilenameSanitizer.filename(fromContentDisposition: "attachment") == nil)
    }

    @Test func determineFilenameFallbacks() throws {
        let url = try #require(URL(string: "http://127.0.0.1:9/path/to/file%20name.zip"))
        #expect(
            FilenameSanitizer.determineFilename(contentDisposition: nil, finalURL: url)
                == "file name.zip"
        )
        let root = try #require(URL(string: "http://127.0.0.1:9/"))
        #expect(
            FilenameSanitizer.determineFilename(contentDisposition: nil, finalURL: root)
                == FilenameSanitizer.defaultName
        )
        // A hostile disposition name is sanitized, never traversed.
        #expect(
            FilenameSanitizer.determineFilename(
                contentDisposition: "attachment; filename=\"../../evil.sh\"",
                finalURL: url
            ) == "-..-evil.sh"
        )
    }

    @Test func splitExtensionCases() {
        #expect(FilenameSanitizer.splitExtension("file.zip").stem == "file")
        #expect(FilenameSanitizer.splitExtension("file.zip").ext == ".zip")
        #expect(FilenameSanitizer.splitExtension("archive.tar.gz").stem == "archive.tar")
        #expect(FilenameSanitizer.splitExtension("README").ext == "")
    }
}

@Suite("URL validation")
struct URLValidationTests {

    @Test func validHTTPAndHTTPSAccepted() throws {
        _ = try SequentialDownloadEngine.validate(urlString: "http://127.0.0.1:8080/file.zip")
        _ = try SequentialDownloadEngine.validate(urlString: "https://example.com/file.zip")
    }

    @Test func nonHTTPSchemesRejected() {
        for candidate in [
            "ftp://example.com/file",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/plain,hello",
        ] {
            #expect(throws: DownloadError.self) {
                try SequentialDownloadEngine.validate(urlString: candidate)
            }
        }
    }

    @Test func missingHostRejected() {
        #expect(throws: DownloadError.self) {
            try SequentialDownloadEngine.validate(urlString: "http:///path-only")
        }
        #expect(throws: DownloadError.self) {
            try SequentialDownloadEngine.validate(urlString: "https://")
        }
    }

    @Test func malformedAndEmptyRejected() {
        #expect(throws: DownloadError.self) {
            try SequentialDownloadEngine.validate(urlString: "")
        }
        #expect(throws: DownloadError.self) {
            try SequentialDownloadEngine.validate(urlString: "   ")
        }
        #expect(throws: DownloadError.self) {
            try SequentialDownloadEngine.validate(urlString: "not a url")
        }
        #expect(throws: DownloadError.self) {
            try SequentialDownloadEngine.validate(urlString: "example.com/no-scheme")
        }
    }

    @Test func embeddedCredentialsRejected() {
        #expect(throws: DownloadError.self) {
            try SequentialDownloadEngine.validate(
                urlString: "https://user:secret@example.com/file.zip"
            )
        }
    }

    @Test func invalidExpectedChecksumRejected() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = SequentialDownloadEngine()
        let url = try #require(URL(string: "http://127.0.0.1:9/file"))
        do {
            _ = try await engine.download(
                url: url, toDirectory: directory, expectedSHA256: "not-hex"
            )
            Issue.record("invalid expected checksum must throw")
        } catch let error as DownloadError {
            #expect(error == .invalidExpectedChecksum("not-hex"))
        }
    }
}
