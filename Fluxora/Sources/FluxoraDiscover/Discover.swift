import Foundation

/// Phase 13 — authorized content discovery.
///
/// Two sources are supported: the Internet Archive and
/// Project Gutenberg (via its OPDS catalog). There is
/// deliberately no torrent index, no general web search,
/// and no other source. Phase 32 honesty fix: this is
/// NOT a rights-cleared catalog. Archive search is
/// title-scoped with NO license filter, and the Archive
/// also hosts in-copyright material for lending/research;
/// a result's presence here does not mean it may
/// lawfully be downloaded. `license` is surfaced when
/// the source declares one, and the UI must show
/// `DiscoverSource.rightsNotice` rather than implying
/// everything found is free to take. Gutenberg texts
/// are generally public domain in the US, which is not
/// a worldwide guarantee either.

public enum DiscoverSource: String, Sendable, CaseIterable,
    Identifiable {
    case internetArchive
    case projectGutenberg

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .internetArchive: return "Internet Archive"
        case .projectGutenberg: return "Project Gutenberg"
        }
    }

    public var badge: String {
        switch self {
        case .internetArchive: return "Archive"
        case .projectGutenberg: return "Gutenberg"
        }
    }

    /// Phase 32: honest rights wording for the UI.
    /// Search is title-scoped and unfiltered by license;
    /// never present results as rights-cleared.
    public var rightsNotice: String {
        switch self {
        case .internetArchive:
            return "Internet Archive search is by title "
                + "only and is not filtered by license. "
                + "Some items are in copyright — check "
                + "each item's rights before downloading."
        case .projectGutenberg:
            return "Project Gutenberg texts are generally "
                + "public domain in the US; that may not "
                + "hold in every country."
        }
    }
}

public struct DiscoverResult: Identifiable, Sendable,
    Equatable {
    /// Source-native identifier (Archive identifier or
    /// Gutenberg book id as a string).
    public let id: String
    public let title: String
    public let creator: String?
    public let year: Int?
    public let source: DiscoverSource
    /// Human-readable details page.
    public let detailURL: URL
    /// Direct file URL when known up front (Gutenberg).
    /// Archive items need a metadata fetch first, so this
    /// is nil there; see `DiscoverClient.primaryFile`.
    public let downloadURL: URL?
    /// e.g. "EPUB", "PDF", mediatype for Archive items.
    public let formatLabel: String?
    /// Declared license/rights text when the source
    /// provides one (Phase 32); nil means UNKNOWN, not
    /// "free to download".
    public let license: String?

    public init(
        id: String,
        title: String,
        creator: String?,
        year: Int?,
        source: DiscoverSource,
        detailURL: URL,
        downloadURL: URL?,
        formatLabel: String?,
        license: String? = nil
    ) {
        self.id = id
        self.title = title
        self.creator = creator
        self.year = year
        self.source = source
        self.detailURL = detailURL
        self.downloadURL = downloadURL
        self.formatLabel = formatLabel
        self.license = license
    }
}

public enum DiscoverError: Error, LocalizedError, Sendable {
    case emptyQuery
    case badResponse(String)
    case httpStatus(Int)
    case noSuitableFile

    public var errorDescription: String? {
        switch self {
        case .emptyQuery:
            return "Enter a search term first."
        case .badResponse(let detail):
            return "Unexpected response from the source: "
                + detail
        case .httpStatus(let code):
            return "The source returned HTTP \(code). "
                + "Try again in a moment."
        case .noSuitableFile:
            return "No directly downloadable file was found "
                + "for this item."
        }
    }
}

/// Pure URL builders (unit-tested, no network).
public enum DiscoverURLs {
    public static func searchURL(
        source: DiscoverSource,
        query: String
    ) -> URL? {
        let trimmed = query.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmed.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        switch source {
        case .internetArchive:
            components.host = "archive.org"
            components.path = "/advancedsearch.php"
            components.queryItems = [
                // Title-scoped: full-text search returns
                // mostly irrelevant crawl/radio items.
                URLQueryItem(
                    name: "q", value: "title:(\(trimmed))"
                ),
                URLQueryItem(name: "fl[]", value: "identifier"),
                URLQueryItem(name: "fl[]", value: "title"),
                URLQueryItem(name: "fl[]", value: "creator"),
                URLQueryItem(name: "fl[]", value: "year"),
                URLQueryItem(name: "fl[]", value: "mediatype"),
                URLQueryItem(name: "fl[]", value: "downloads"),
                // Phase 32: surface declared rights; the
                // search itself stays unfiltered (see
                // rightsNotice), so absence is shown as
                // unknown rather than hidden.
                URLQueryItem(name: "fl[]", value: "licenseurl"),
                URLQueryItem(name: "fl[]", value: "rights"),
                URLQueryItem(name: "rows", value: "25"),
                URLQueryItem(name: "output", value: "json"),
            ]
        case .projectGutenberg:
            // gutenberg.org's own OPDS catalog (the
            // third-party Gutendex API was unreachable
            // when tested 2026-12-18).
            components.host = "www.gutenberg.org"
            components.path = "/ebooks/search.opds/"
            components.queryItems = [
                URLQueryItem(name: "query", value: trimmed),
            ]
        }
        return components.url
    }

    /// Phase 23: identifiers are validated against
    /// `DiscoverSecurity.isValidIdentifier` and then
    /// percent-encoded as a single path segment, so a
    /// hostile search response cannot inject extra
    /// segments, a query, or a fragment.
    public static func archiveDetailURL(
        identifier: String
    ) -> URL? {
        guard DiscoverSecurity.isValidIdentifier(identifier),
              let segment = encodedSegment(identifier)
        else { return nil }
        return URL(
            string: "https://archive.org/details/"
                + segment
        )
    }

    public static func archiveMetadataURL(
        identifier: String
    ) -> URL? {
        guard DiscoverSecurity.isValidIdentifier(identifier),
              let segment = encodedSegment(identifier)
        else { return nil }
        return URL(
            string: "https://archive.org/metadata/"
                + segment
        )
    }

    /// https://archive.org/download/<identifier>/<file>
    /// with each path segment percent-encoded as a
    /// single segment (file names commonly contain
    /// spaces; a `/` in a metadata file name is encoded,
    /// never treated as a subpath).
    public static func archiveFileURL(
        identifier: String,
        fileName: String
    ) -> URL? {
        guard DiscoverSecurity.isValidIdentifier(identifier),
              let id = encodedSegment(identifier),
              let file = encodedSegment(fileName)
        else { return nil }
        return URL(
            string: "https://archive.org/download/"
                + "\(id)/\(file)"
        )
    }

    /// RFC 3986 unreserved characters only; everything
    /// else (including `/ ? # %`) is percent-encoded.
    private static func encodedSegment(
        _ segment: String
    ) -> String? {
        guard !segment.isEmpty else { return nil }
        // Explicit ASCII: CharacterSet.alphanumerics
        // would leave non-ASCII letters unencoded.
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                + "abcdefghijklmnopqrstuvwxyz"
                + "0123456789-._~"
        )
        return segment.addingPercentEncoding(
            withAllowedCharacters: allowed
        )
    }
}

/// Pure JSON parsers (unit-tested with fixture strings).
public enum DiscoverParser {
    /// Phase 22 (M8) parsed-entry caps.
    public static let maxResults = 100
    public static let maxMetadataFiles = 5_000

    public static func parse(
        source: DiscoverSource,
        data: Data
    ) throws -> [DiscoverResult] {
        switch source {
        case .internetArchive:
            return try parseInternetArchive(data: data)
        case .projectGutenberg:
            return try parseGutenberg(data: data)
        }
    }

    // MARK: Internet Archive search

    private struct ArchiveSearch: Decodable {
        struct Response: Decodable {
            let docs: [Doc]
        }
        struct Doc: Decodable {
            let identifier: String?
            let title: String?
            let creator: FlexibleString?
            let year: FlexibleInt?
            let mediatype: String?
            let licenseurl: FlexibleString?
            let rights: FlexibleString?
        }
        let response: Response
    }

    public static func parseInternetArchive(
        data: Data
    ) throws -> [DiscoverResult] {
        let decoded: ArchiveSearch
        do {
            decoded = try JSONDecoder().decode(
                ArchiveSearch.self, from: data
            )
        } catch {
            throw DiscoverError.badResponse(
                "Internet Archive search JSON"
            )
        }
        // Phase 22 (M8): cap parsed entries regardless of
        // what the source returned.
        return decoded.response.docs
            .prefix(DiscoverParser.maxResults)
            .compactMap { doc in
            guard let identifier = doc.identifier,
                  !identifier.isEmpty,
                  let detail = DiscoverURLs
                    .archiveDetailURL(identifier: identifier)
            else { return nil }
            return DiscoverResult(
                id: identifier,
                title: doc.title ?? identifier,
                creator: doc.creator?.value,
                year: doc.year?.value,
                source: .internetArchive,
                detailURL: detail,
                downloadURL: nil,
                formatLabel: doc.mediatype,
                license: doc.licenseurl?.value
                    ?? doc.rights?.value
            )
        }
    }

    // MARK: Internet Archive file list

    private struct ArchiveMetadata: Decodable {
        struct FileEntry: Decodable {
            let name: String?
            let size: FlexibleInt64?
            let format: String?
        }
        let files: [FileEntry]?
    }

    /// Preferred primary-file extensions, best first.
    static let preferredExtensions = [
        "pdf", "epub", "mp4", "mp3", "zip",
    ]

    /// Largest file with the most-preferred extension,
    /// skipping Archive metadata/derivative bookkeeping
    /// files. Files over 2 GiB are deprioritized (a smaller
    /// same-format file wins) so a search click cannot
    /// silently start a multi-gigabyte download.
    /// Phase 32 sanity: when every same-format file is
    /// over the cap, the SMALLEST wins (previously the
    /// largest — the worst surprise); negative sizes are
    /// treated as unknown, never as a real size.
    public static func primaryArchiveFile(
        identifier: String,
        metadataData: Data
    ) throws -> (url: URL, fileName: String, size: Int64?) {
        guard DiscoverSecurity.isValidIdentifier(identifier)
        else {
            throw DiscoverError.badResponse(
                "invalid Archive identifier"
            )
        }
        let decoded: ArchiveMetadata
        do {
            decoded = try JSONDecoder().decode(
                ArchiveMetadata.self, from: metadataData
            )
        } catch {
            throw DiscoverError.badResponse(
                "Internet Archive metadata JSON"
            )
        }
        let candidates = (decoded.files ?? [])
            .prefix(DiscoverParser.maxMetadataFiles)
            .filter {
            guard let name = $0.name else { return false }
            return isDownloadableFileName(name)
        }
        for ext in preferredExtensions {
            let matching = candidates.filter {
                $0.name?.lowercased().hasSuffix(".\(ext)")
                    == true
            }
            guard !matching.isEmpty else { continue }
            let cap: Int64 = 2 * 1024 * 1024 * 1024
            func knownSize(
                _ entry: ArchiveMetadata.FileEntry
            ) -> Int64? {
                guard let size = entry.size?.value,
                      size >= 0
                else { return nil }
                return size
            }
            let reasonable = matching.filter {
                (knownSize($0) ?? 0) <= cap
            }
            let best: ArchiveMetadata.FileEntry?
            if reasonable.isEmpty {
                // All over cap: smallest known size wins;
                // unknown sizes sort last.
                best = matching.min {
                    (knownSize($0) ?? Int64.max)
                        < (knownSize($1) ?? Int64.max)
                }
            } else {
                best = reasonable.max {
                    (knownSize($0) ?? 0)
                        < (knownSize($1) ?? 0)
                }
            }
            if let best, let name = best.name,
               let url = DiscoverURLs.archiveFileURL(
                   identifier: identifier, fileName: name
               ) {
                return (url, name, best.size?.value)
            }
        }
        throw DiscoverError.noSuitableFile
    }

    static func isDownloadableFileName(
        _ name: String
    ) -> Bool {
        // Phase 23: metadata file names are remote data.
        // Reject traversal spellings, backslashes, and
        // control characters outright; the name is later
        // percent-encoded as one segment and sanitized
        // again by the download engine, but a name that
        // *tries* to traverse is not a file we pick.
        guard !name.isEmpty,
              !name.contains("\\"),
              !name.hasPrefix("/"),
              !name.split(separator: "/").contains(".."),
              !name.unicodeScalars.contains(where: {
                  $0.value < 0x20 || $0.value == 0x7F
              })
        else { return false }
        let lower = name.lowercased()
        let skipSuffixes = [
            "_meta.xml", "_files.xml", "_scandata.zip",
            "_meta.sqlite", ".torrent", "_thumb.jpg",
            "_itemimage.jpg",
        ]
        if skipSuffixes.contains(where: lower.hasSuffix) {
            return false
        }
        if lower.contains("__ia_thumb") { return false }
        return true
    }

    // MARK: Project Gutenberg (OPDS catalog)

    /// Parses the Atom/OPDS search feed. Book entries have
    /// ids like https://www.gutenberg.org/ebooks/1661.opds
    /// with the author in <content>; Subjects/Authors
    /// navigation entries are skipped. Download is the
    /// standard EPUB-with-images URL.
    public static func parseGutenberg(
        data: Data
    ) throws -> [DiscoverResult] {
        guard let feed = String(
            data: data, encoding: .utf8
        ), feed.contains("<feed") else {
            throw DiscoverError.badResponse(
                "Gutenberg OPDS feed"
            )
        }
        var results: [DiscoverResult] = []
        for entry in feed.components(
            separatedBy: "<entry>"
        ).dropFirst() {
            guard let idText = tagText("id", in: entry),
                  let match = idText.range(
                    of: #"/ebooks/(\d+)\.opds"#,
                    options: .regularExpression
                  ) else { continue }
            let digits = idText[match]
                .filter { $0.isNumber }
            guard !digits.isEmpty,
                  let detail = URL(
                    string: "https://www.gutenberg.org"
                        + "/ebooks/\(digits)"
                  ),
                  let download = URL(
                    string: "https://www.gutenberg.org"
                        + "/ebooks/\(digits).epub.images"
                  ) else { continue }
            let title = tagText("title", in: entry)
                .map(xmlUnescape) ?? "Book \(digits)"
            let author = tagText("content", in: entry)
                .map(xmlUnescape)
            if results.count >= maxResults { break }
            results.append(DiscoverResult(
                id: digits,
                title: title,
                creator: (author?.isEmpty == false)
                    ? author : nil,
                year: nil,
                source: .projectGutenberg,
                detailURL: detail,
                downloadURL: download,
                formatLabel: "EPUB"
            ))
        }
        return results
    }

    private static func tagText(
        _ tag: String, in text: String
    ) -> String? {
        guard let open = text.range(of: "<\(tag)>")
            ?? text.range(of: "<\(tag) "),
              let close = text.range(
                of: "</\(tag)>",
                range: open.upperBound..<text.endIndex
              ) else { return nil }
        var inner = text[open.upperBound..<close.lowerBound]
        if tag == "content",
           let gt = inner.firstIndex(of: ">") {
            inner = inner[inner.index(after: gt)...]
        }
        let trimmed = inner.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func xmlUnescape(
        _ text: String
    ) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }
}

/// Archive fields are inconsistently typed (creator may be
/// a string or an array; year a number or a string).
private struct FlexibleString: Decodable {
    let value: String?
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self) {
            value = string
        } else if let array = try? container
            .decode([String].self) {
            value = array.joined(separator: ", ")
        } else {
            value = nil
        }
    }
}

private struct FlexibleInt: Decodable {
    let value: Int?
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let int = try? container.decode(Int.self) {
            value = int
        } else if let string = try? container
            .decode(String.self) {
            value = Int(string.prefix(4))
        } else {
            value = nil
        }
    }
}

private struct FlexibleInt64: Decodable {
    let value: Int64?
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let int = try? container.decode(Int64.self) {
            value = int
        } else if let string = try? container
            .decode(String.self) {
            value = Int64(string)
        } else {
            value = nil
        }
    }
}

/// A discovery result resolved to a concrete file, for
/// the app's confirm flow (Phase 23).
public struct DiscoverResolvedFile: Sendable, Equatable {
    public let url: URL
    public let fileName: String
    public let size: Int64?

    public init(url: URL, fileName: String, size: Int64?) {
        self.url = url
        self.fileName = fileName
        self.size = size
    }

    /// True when the app must confirm with the user
    /// before enqueueing (over the auto cap or unknown
    /// size). See `DiscoverSecurity.maxAutoBytes`.
    public var needsConfirmation: Bool {
        DiscoverSecurity.needsConfirmation(size: size)
    }
}

/// Network client. A session/configuration is injectable
/// for tests; parsing stays in the pure functions above so
/// tests need no network.
///
/// Phase 22 (M3/M8): every fetch runs on a dedicated
/// delegate session (built from the injected session's
/// configuration, so test protocol classes still apply)
/// with a resource timeout, redirect hops revalidated
/// (initial URLs are fixed public https, so any hop to a
/// private/loopback host, a downgrade, or userinfo is
/// blocked), and the body streamed under a 10 MB cap that
/// aborts the transfer when exceeded.
public struct DiscoverClient: Sendable {
    /// Hard response cap (Phase 22, M8).
    public static let maxResponseBytes = 10 * 1024 * 1024

    private let configuration: URLSessionConfiguration

    public init(session: URLSession? = nil) {
        if let session {
            // Copy so timeouts can be enforced without
            // mutating the caller's session.
            let copy = session.configuration
            Self.enforceTimeouts(copy)
            self.configuration = copy
        } else {
            let configuration = URLSessionConfiguration
                .ephemeral
            configuration.timeoutIntervalForRequest = 20
            configuration.timeoutIntervalForResource = 20
            configuration.httpAdditionalHeaders = [
                "User-Agent": "Fluxora/1.4 "
                    + "(personal download manager)",
            ]
            self.configuration = configuration
        }
    }

    /// No fetch may run unbounded, even with an injected
    /// configuration (Phase 22, M8).
    private static func enforceTimeouts(
        _ configuration: URLSessionConfiguration
    ) {
        if configuration.timeoutIntervalForRequest <= 0
            || configuration.timeoutIntervalForRequest > 60 {
            configuration.timeoutIntervalForRequest = 20
        }
        if configuration.timeoutIntervalForResource <= 0
            || configuration.timeoutIntervalForResource > 120 {
            configuration.timeoutIntervalForResource = 60
        }
    }

    public func search(
        source: DiscoverSource,
        query: String
    ) async throws -> [DiscoverResult] {
        guard let url = DiscoverURLs.searchURL(
            source: source, query: query
        ) else { throw DiscoverError.emptyQuery }
        let data = try await fetch(url)
        return try DiscoverParser.parse(
            source: source, data: data
        )
    }

    public func primaryArchiveFile(
        identifier: String
    ) async throws
        -> (url: URL, fileName: String, size: Int64?) {
        guard let url = DiscoverURLs.archiveMetadataURL(
            identifier: identifier
        ) else { throw DiscoverError.noSuitableFile }
        let data = try await fetch(url)
        return try DiscoverParser.primaryArchiveFile(
            identifier: identifier, metadataData: data
        )
    }

    /// Phase 23 confirm-flow support: the resolved
    /// primary file with its size classification, so the
    /// app can show name/size and ask before enqueueing
    /// anything over `DiscoverSecurity.maxAutoBytes`
    /// (or of unknown size).
    public func resolvedPrimaryArchiveFile(
        identifier: String
    ) async throws -> DiscoverResolvedFile {
        let picked = try await primaryArchiveFile(
            identifier: identifier
        )
        return DiscoverResolvedFile(
            url: picked.url,
            fileName: picked.fileName,
            size: picked.size
        )
    }

    private func fetch(_ url: URL) async throws -> Data {
        // Phase 23 rebinding gate before connecting;
        // redirect hops are rechecked in the delegate.
        let allowed = await withCheckedContinuation {
            (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: DiscoverHostResolver
                        .validateResolvedHost(
                            url: url, initialURL: url
                        )
                )
            }
        }
        guard allowed else {
            throw DiscoverError.badResponse(
                "host resolves to a non-public address"
            )
        }
        var request = URLRequest(url: url)
        request.setValue(
            "Fluxora/1.4 (personal download manager)",
            forHTTPHeaderField: "User-Agent"
        )
        let delegate = DiscoverCappedFetchDelegate(
            initialURL: url,
            maxBytes: Self.maxResponseBytes,
            capError: {
                DiscoverError.badResponse(
                    "response exceeded the 10 MB limit"
                )
            },
            redirectError: {
                DiscoverError.badResponse(
                    "blocked redirect"
                )
            }
        )
        let result = try await delegate.run(
            request: request, configuration: configuration
        )
        if let status = result.statusCode,
           !(200...299).contains(status) {
            throw DiscoverError.httpStatus(status)
        }
        return result.data
    }
}
