import Darwin
import Foundation

/// Phase 12 advanced-feature helpers: download categories,
/// speed-limit choices, and history CSV building. Pure and
/// unit-tested; kept in its own tiny library because none of
/// the existing targets (media/torrent/engine) own these
/// cross-cutting app concerns, and the app target itself is
/// not unit-testable.

/// Subfolder a download is filed into when
/// auto-categorization is on.
public enum DownloadCategory: String, Sendable, CaseIterable {
    case documents = "Documents"
    case archives = "Archives"
    case media = "Media"
    case images = "Images"
    case torrents = "Torrents"
    case other = "Other"

    public var folderName: String { rawValue }
}

public enum DownloadCategorizer {
    private static let documents: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "txt", "md", "rtf", "epub", "csv", "odt", "pages",
        "numbers", "key",
    ]
    private static let archives: Set<String> = [
        "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar",
        "dmg", "iso", "pkg",
    ]
    private static let media: Set<String> = [
        "mp4", "mkv", "webm", "mov", "avi", "mp3", "m4a",
        "flac", "wav", "ogg", "opus", "aac",
    ]
    private static let images: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "svg",
        "bmp", "tiff",
    ]

    /// Category for a filename or URL path extension
    /// (case-insensitive, leading dot tolerated). Unknown or
    /// missing extensions are `.other` — never guessed.
    public static func category(
        forExtension ext: String
    ) -> DownloadCategory {
        var normalized = ext.lowercased()
        if normalized.hasPrefix(".") {
            normalized.removeFirst()
        }
        // Compound archive suffixes arrive as just the last
        // component (tar.gz -> gz), which is already covered.
        if documents.contains(normalized) { return .documents }
        if archives.contains(normalized) { return .archives }
        if media.contains(normalized) { return .media }
        if images.contains(normalized) { return .images }
        return .other
    }

    public static func category(
        forFilename filename: String
    ) -> DownloadCategory {
        category(
            forExtension: (filename as NSString).pathExtension
        )
    }

    public static func category(
        forURL url: URL
    ) -> DownloadCategory {
        category(forExtension: url.pathExtension)
    }

    /// Destination with the category subfolder appended.
    ///
    /// Phase 23: if the category folder already exists as
    /// a symlink (dangling included), it is never used —
    /// a planted `~/Downloads/Archives -> /somewhere/else`
    /// must not silently redirect categorized downloads.
    /// The first `Category (n)` sibling that is missing
    /// or a real directory is used instead, mirroring
    /// finalize collision naming. A symlinked *base*
    /// (e.g. Downloads itself) is the user's own choice
    /// and is left alone. This does one lstat per
    /// candidate; a missing folder keeps the plain name
    /// exactly as before.
    public static func destination(
        base: URL,
        category: DownloadCategory
    ) -> URL {
        let plain = base.appendingPathComponent(
            category.folderName, isDirectory: true
        )
        guard isSymlink(at: plain) else { return plain }
        for counter in 1...10_000 {
            let candidate = base.appendingPathComponent(
                "\(category.folderName) (\(counter))",
                isDirectory: true
            )
            var info = stat()
            if lstat(candidate.path, &info) != 0 {
                return candidate // missing: caller creates
            }
            if info.st_mode & S_IFMT == S_IFDIR {
                return candidate // real directory
            }
            // Symlink or non-directory: keep looking.
        }
        return plain
    }

    /// lstat-based symlink check (dangling links count).
    static func isSymlink(at url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
            && info.st_mode & S_IFMT == S_IFLNK
    }

    /// Phase 15: the one categorize-or-not decision, shared
    /// by single add, batch add, the Add-sheet preview, and
    /// media/torrent starts. Before this helper each call
    /// site open-coded `categorize ? destination(...) : base`
    /// and batch add read the setting inside its async task
    /// instead of at submit time, so a batch could file
    /// differently from a single add of the same link.
    /// `categorize` is the setting value snapshotted by the
    /// caller at submit time.
    public static func destination(
        base: URL,
        url: URL,
        categorize: Bool
    ) -> URL {
        guard categorize else { return base }
        return destination(
            base: base, category: category(forURL: url)
        )
    }

    /// Filename variant of `destination(base:url:categorize:)`
    /// for callers that know the output filename but not a
    /// representative URL.
    public static func destination(
        base: URL,
        filename: String,
        categorize: Bool
    ) -> URL {
        guard categorize else { return base }
        return destination(
            base: base,
            category: category(forFilename: filename)
        )
    }

    /// Fixed-category variant (media jobs always file under
    /// Media, torrent jobs under Torrents, whatever the
    /// eventual filename turns out to be).
    public static func destination(
        base: URL,
        category: DownloadCategory,
        categorize: Bool
    ) -> URL {
        guard categorize else { return base }
        return destination(base: base, category: category)
    }
}

/// Global speed-limit choices (Settings). `bytesPerSecond`
/// nil = off. Applied to media (yt-dlp `--limit-rate`) and
/// torrent (aria2 `--max-download-limit`) downloads.
/// Regular downloads are not throttled in Phase 12 — see
/// Docs/ADVANCED.md for why.
public enum SpeedLimit: Int, CaseIterable, Sendable {
    case off = 0
    case kb256 = 262_144
    case kb512 = 524_288
    case mb1 = 1_048_576
    case mb2 = 2_097_152
    case mb5 = 5_242_880

    public var bytesPerSecond: Int? {
        self == .off ? nil : rawValue
    }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .kb256: return "256 KB/s"
        case .kb512: return "512 KB/s"
        case .mb1: return "1 MB/s"
        case .mb2: return "2 MB/s"
        case .mb5: return "5 MB/s"
        }
    }

    /// Nearest known choice for a persisted raw value
    /// (unknown values fall back to off, never a surprise
    /// throttle).
    public static func fromPersisted(_ raw: Int) -> SpeedLimit {
        SpeedLimit(rawValue: raw) ?? .off
    }
}

/// One row of the exported history CSV.
public struct HistoryEntry: Sendable, Equatable {
    public var filename: String
    public var url: String
    public var state: String
    public var sizeBytes: Int64?
    public var completedDate: Date?
    public var destination: String

    public init(
        filename: String,
        url: String,
        state: String,
        sizeBytes: Int64? = nil,
        completedDate: Date? = nil,
        destination: String
    ) {
        self.filename = filename
        self.url = url
        self.state = state
        self.sizeBytes = sizeBytes
        self.completedDate = completedDate
        self.destination = destination
    }
}

public enum HistoryCSV {
    public static let header =
        "filename,url,state,size_bytes,completed_date,destination"

    /// RFC 4180-style CSV: fields containing commas, quotes,
    /// or newlines are quoted, embedded quotes doubled.
    /// Dates are ISO 8601 UTC. Trailing newline included.
    public static func build(entries: [HistoryEntry]) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        var lines = [header]
        for entry in entries {
            let fields = [
                entry.filename,
                Self.sanitizedURL(entry.url),
                entry.state,
                entry.sizeBytes.map(String.init) ?? "",
                entry.completedDate.map {
                    formatter.string(from: $0)
                } ?? "",
                entry.destination,
            ]
            lines.append(
                fields.map(escape).joined(separator: ",")
            )
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Phase 22: exported web URLs keep scheme/host/path
    /// only — query and fragment (signed-URL tokens, session
    /// ids) and any userinfo never leave in a history export.
    /// Non-web values (e.g. magnet links, whose query *is*
    /// the link) and unparseable strings pass through
    /// unchanged; formula neutralization still applies.
    static func sanitizedURL(_ value: String) -> String {
        guard var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return value }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return components.string ?? value
    }

    static func escape(_ field: String) -> String {
        // Phase 22: spreadsheet formula injection. A field
        // starting with =, +, -, @, tab, or CR can be
        // interpreted as a formula when the CSV is opened;
        // prefixing an apostrophe forces text. Applied to
        // every field (filenames and destinations are
        // server/user-controlled too).
        var field = field
        if let first = field.first,
           "=+-@\t\r".contains(first) {
            field = "'" + field
        }
        guard field.contains(",") || field.contains("\"")
            || field.contains("\n") || field.contains("\r")
        else { return field }
        return "\""
            + field.replacingOccurrences(
                of: "\"", with: "\"\""
            )
            + "\""
    }
}

// MARK: - Archive auto-extract (Phase 15)

/// Which extractor an archive needs. `.tar` covers plain
/// .tar and the compressed compound forms (.tar.gz, .tgz,
/// .tar.bz2, .tar.xz): /usr/bin/tar (bsdtar/libarchive)
/// detects the compression itself. `.sevenZip` covers
/// .7z and .rar and needs a user-installed 7z/7zz binary;
/// macOS ships no extractor for either format.
public enum ArchiveKind: Sendable, Equatable {
    case zip
    case tar
    case sevenZip
}

/// A fully decided extraction: tool, arguments, and the
/// output folder (already collision-resolved). Pure data —
/// the app target owns actually running the process, so
/// every decision here is unit-testable without touching
/// the filesystem.
public struct ArchiveExtractionPlan: Sendable, Equatable {
    public let archiveURL: URL
    public let outputDirectory: URL
    public let kind: ArchiveKind
    /// Absolute path of the extractor binary.
    public let toolPath: String
    public let arguments: [String]
    /// Phase 23 zip-slip preflight: absolute path of the
    /// listing binary and its arguments. The app MUST run
    /// this before extracting, feed stdout to
    /// `ArchiveListingParser.parse(_:kind:)`, and refuse
    /// the whole extraction when parsing returns nil or
    /// `ArchiveEntryValidator` rejects any entry. Empty
    /// for plans constructed by hand (pre-Phase-23
    /// callers); treat empty as "no preflight available"
    /// and refuse, fail-closed.
    public let listingToolPath: String
    public let listingArguments: [String]
    /// Phase 23: 7z interprets wildcard characters
    /// (`* ? [ ]`) in the archive path, so a downloaded
    /// name like `a[1].7z` could match a different file.
    /// When true, the app must copy the archive to
    /// `ArchiveExtractor.safeArchiveCopyURL(in:)` (a
    /// wildcard-free temp name) and substitute that path
    /// for the archive path in both argument lists (it is
    /// the last element of each) before running either.
    public let requiresSafeArchiveCopy: Bool
    /// Phase 32: allowlisted environment for BOTH the
    /// listing and extraction subprocesses. The app MUST
    /// assign this (`process.environment =
    /// plan.environment`); inheriting the GUI environment
    /// wholesale hands the extractor DYLD_* injection
    /// variables, tokens, and a user-writable PATH.
    /// Process-group note: Foundation `Process` cannot
    /// setpgid, so cancel relies on the app's process-
    /// tree termination; a posix_spawn runner (as in
    /// FluxoraMedia/Torrent `ProcessGroupRunner`) is the
    /// durable fix and is App-side work.
    public let environment: [String: String]

    public init(
        archiveURL: URL,
        outputDirectory: URL,
        kind: ArchiveKind,
        toolPath: String,
        arguments: [String],
        listingToolPath: String = "",
        listingArguments: [String] = [],
        requiresSafeArchiveCopy: Bool = false,
        environment: [String: String] =
            ArchiveExtractor.extractionEnvironment()
    ) {
        self.archiveURL = archiveURL
        self.outputDirectory = outputDirectory
        self.kind = kind
        self.toolPath = toolPath
        self.arguments = arguments
        self.listingToolPath = listingToolPath
        self.listingArguments = listingArguments
        self.requiresSafeArchiveCopy = requiresSafeArchiveCopy
        self.environment = environment
    }
}

public enum ArchiveExtractor {
    /// System extractors, always present on macOS.
    public static let dittoPath = "/usr/bin/ditto"
    public static let tarPath = "/usr/bin/tar"
    /// Phase 23 listing tool for zip archives
    /// (`unzip -Z1` prints one entry name per line).
    public static let unzipPath = "/usr/bin/unzip"

    /// Phase 32 allowlisted extraction environment
    /// (pure): fixed trusted PATH, locale and an
    /// absolute TMPDIR preserved, everything else —
    /// DYLD_*, tokens, HOME — dropped. ditto/tar/unzip/
    /// 7z need no HOME for extraction.
    public static func extractionEnvironment(
        from environment: [String: String] =
            ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var result: [String: String] = [
            "PATH": "/usr/bin:/bin:/opt/homebrew/bin:"
                + "/usr/local/bin"
        ]
        for key in ["LANG", "LC_ALL"] {
            if let value = environment[key],
               !value.isEmpty {
                result[key] = value
            }
        }
        if result["LANG"] == nil, result["LC_ALL"] == nil {
            result["LANG"] = "en_US.UTF-8"
        }
        if let tmp = environment["TMPDIR"],
           tmp.hasPrefix("/") {
            result["TMPDIR"] = tmp
        }
        return result
    }

    /// Where a Homebrew 7z/7zz would live (Apple Silicon
    /// and Intel prefixes). The app checks these with
    /// FileManager and passes the first hit to `plan`;
    /// keeping the list here makes the policy testable and
    /// the Settings caption honest.
    public static let sevenZipCandidatePaths = [
        "/opt/homebrew/bin/7z",
        "/usr/local/bin/7z",
        "/opt/homebrew/bin/7zz",
        "/usr/local/bin/7zz",
    ]

    /// Phase 34: hard 7z version floor. CVE-2025-11001
    /// (symlink directory traversal during extraction)
    /// is fixed in 7-Zip 25.00; older 7z/7zz must never
    /// extract a downloaded archive, however clean the
    /// preflight listing looks — the bug is in the
    /// extractor itself. This is a refusal, not the
    /// advisory ToolVersionCheck warning.
    public static let sevenZipMinimumVersion = "25.00"

    /// Version components from a 7z banner's first line
    /// ("7-Zip 25.01 (arm64) : Copyright ...",
    /// "7-Zip (z) 24.09 ...", p7zip "7-Zip [64] 16.02").
    /// Only the first line is read: later lines carry
    /// copyright years and format versions that are not
    /// the tool version. Nil when the first line does
    /// not name 7-Zip or carries no dotted version.
    public static func sevenZipVersion(
        fromBanner banner: String
    ) -> [Int]? {
        // 7z banners start with a blank line.
        let firstLine = banner
            .split(separator: "\n")
            .first(where: {
                !$0.trimmingCharacters(
                    in: .whitespaces
                ).isEmpty
            }).map(String.init) ?? ""
        guard firstLine.contains("7-Zip") else {
            return nil
        }
        return ToolVersionCheck.parseVersion(
            from: firstLine
        )
    }

    /// Fail-closed floor check: a missing banner (probe
    /// not run / failed) or an unparseable one counts
    /// as unsupported, so `.sevenZip` plans are refused
    /// until the caller proves the installed 7z is new
    /// enough. Zip/tar plans never consult this.
    public static func isSevenZipBannerSupported(
        _ banner: String?
    ) -> Bool {
        guard let banner,
              let version = sevenZipVersion(
                fromBanner: banner
              )
        else { return false }
        return !ToolVersionCheck.isBelow(
            version, floor: sevenZipMinimumVersion
        )
    }

    /// Compound suffixes, longest first so `.tar.gz` wins
    /// over any shorter match. Plain `.gz`/`.bz2`/`.xz`
    /// are deliberately absent: a lone gzip is usually a
    /// single compressed file, not an archive to unpack
    /// into a folder. `.dmg`/`.iso`/`.pkg` are disk
    /// images/installers, not archives for this feature.
    private static let compoundSuffixes:
        [(suffix: String, kind: ArchiveKind)] = [
            (".tar.gz", .tar),
            (".tar.bz2", .tar),
            (".tar.xz", .tar),
        ]

    private static let simpleExtensions:
        [String: ArchiveKind] = [
            "zip": .zip,
            "tar": .tar,
            "tgz": .tar,
            "7z": .sevenZip,
            "rar": .sevenZip,
        ]

    /// Archive kind for a filename, or nil when the file
    /// is not an archive this feature extracts.
    /// Case-insensitive.
    public static func kind(
        forFilename filename: String
    ) -> ArchiveKind? {
        let lowered = filename.lowercased()
        for compound in compoundSuffixes
        where lowered.hasSuffix(compound.suffix) {
            return compound.kind
        }
        let ext = (filename as NSString).pathExtension
            .lowercased()
        return simpleExtensions[ext]
    }

    public static func isArchive(filename: String) -> Bool {
        kind(forFilename: filename) != nil
    }

    /// Folder name an archive extracts into: the filename
    /// with the archive suffix (compound included) removed,
    /// e.g. `backup.tar.gz` -> `backup`,
    /// `my.files.zip` -> `my.files`. Nil for non-archives
    /// and for names that are only a suffix (`.zip`), where
    /// there is no usable base name.
    public static func outputFolderName(
        forFilename filename: String
    ) -> String? {
        guard kind(forFilename: filename) != nil
        else { return nil }
        let lowered = filename.lowercased()
        var base = filename
        for compound in compoundSuffixes
        where lowered.hasSuffix(compound.suffix) {
            base = String(
                filename.dropLast(compound.suffix.count)
            )
            break
        }
        if base == filename {
            base = (filename as NSString)
                .deletingPathExtension
        }
        let trimmed = base.trimmingCharacters(
            in: .whitespaces
        )
        guard !trimmed.isEmpty, trimmed != "." else {
            return nil
        }
        return trimmed
    }

    /// Sibling output folder for an archive, never
    /// colliding with an existing entry: `name`, then
    /// `name (1)`, `name (2)`, … Comparison is
    /// case-insensitive because the default APFS volume
    /// is. `existingNames` is the set of names already in
    /// the archive's folder (plus any names the caller has
    /// reserved for extractions still running).
    public static func outputDirectory(
        forArchiveAt archiveURL: URL,
        existingNames: Set<String>
    ) -> URL? {
        guard let folderName = outputFolderName(
            forFilename: archiveURL.lastPathComponent
        ) else { return nil }
        let parent = archiveURL.deletingLastPathComponent()
        let taken = Set(existingNames.map { $0.lowercased() })
        var candidate = folderName
        var counter = 1
        while taken.contains(candidate.lowercased()) {
            candidate = "\(folderName) (\(counter))"
            counter += 1
        }
        return parent.appendingPathComponent(
            candidate, isDirectory: true
        )
    }

    /// Full extraction plan, or nil when the file is not
    /// an extractable archive — including .7z/.rar when
    /// `sevenZipPath` is nil (no 7z installed: the caller
    /// skips silently; the Settings caption explains),
    /// and including .7z/.rar when `sevenZipBanner`
    /// does not prove 7z >= 25.00 (Phase 34,
    /// CVE-2025-11001; the caller should surface that
    /// refusal, not skip silently — see NOTES-E hunk).
    /// Arguments use absolute paths throughout, so an
    /// archive filename starting with `-` can never be
    /// read as a flag.
    public static func plan(
        archiveURL: URL,
        existingNames: Set<String>,
        sevenZipPath: String?,
        sevenZipBanner: String? = nil
    ) -> ArchiveExtractionPlan? {
        let filename = archiveURL.lastPathComponent
        guard let kind = kind(forFilename: filename),
              let output = outputDirectory(
                forArchiveAt: archiveURL,
                existingNames: existingNames
              )
        else { return nil }
        let toolPath: String
        let arguments: [String]
        let listingToolPath: String
        let listingArguments: [String]
        var requiresSafeArchiveCopy = false
        switch kind {
        case .zip:
            // ditto -x -k: extract a PKZip archive.
            // Handles the resource-fork/AppleDouble entries
            // macOS-created zips carry, unlike unzip.
            toolPath = dittoPath
            arguments = [
                "-x", "-k", archiveURL.path, output.path,
            ]
            listingToolPath = unzipPath
            listingArguments = ["-Z1", archiveURL.path]
        case .tar:
            toolPath = tarPath
            arguments = [
                "-xf", archiveURL.path, "-C", output.path,
            ]
            // -tvf (verbose) rather than plain -tf: the
            // mode string and link targets it exposes are
            // what let the validator reject symlink/
            // hardlink escapes and device/setuid entries
            // before anything is written.
            listingToolPath = tarPath
            listingArguments = ["-tvf", archiveURL.path]
        case .sevenZip:
            guard let sevenZipPath,
                  isSevenZipBannerSupported(
                    sevenZipBanner
                  )
            else { return nil }
            toolPath = sevenZipPath
            // x = extract with full paths, -y = assume yes
            // (never prompt; output folder is fresh, so
            // nothing inside it can be overwritten).
            arguments = [
                "x", "-y", "-o" + output.path,
                archiveURL.path,
            ]
            listingToolPath = sevenZipPath
            listingArguments = [
                "l", "-slt", archiveURL.path,
            ]
            requiresSafeArchiveCopy = true
        }
        return ArchiveExtractionPlan(
            archiveURL: archiveURL,
            outputDirectory: output,
            kind: kind,
            toolPath: toolPath,
            arguments: arguments,
            listingToolPath: listingToolPath,
            listingArguments: listingArguments,
            requiresSafeArchiveCopy: requiresSafeArchiveCopy
        )
    }
}

// MARK: - Archive zip-slip validation (Phase 23)

/// One archive member as reported by a listing tool.
/// `mode` is the unix mode (type + permission bits) when
/// the listing exposes it (tar -tvf, 7z -slt attributes);
/// nil for zip name-only listings, where the validator
/// relies on path rules plus the post-extract walk.
public struct ArchiveEntry: Sendable, Equatable {
    public var path: String
    public var linkTarget: String?
    public var isSymlink: Bool
    public var isHardlink: Bool
    public var isDirectory: Bool
    public var mode: UInt32?

    public init(
        path: String,
        linkTarget: String? = nil,
        isSymlink: Bool = false,
        isHardlink: Bool = false,
        isDirectory: Bool = false,
        mode: UInt32? = nil
    ) {
        self.path = path
        self.linkTarget = linkTarget
        self.isSymlink = isSymlink
        self.isHardlink = isHardlink
        self.isDirectory = isDirectory
        self.mode = mode
    }
}

/// Why an archive was refused. Any single rejection
/// refuses the whole extraction (fail-closed): a partly
/// extracted hostile archive is worse than none.
public enum ArchiveRejection: Error, Sendable, Equatable {
    case tooManyEntries(Int)
    case emptyPath
    case controlCharacters(String)
    case backslashPath(String)
    case absolutePath(String)
    case traversal(String)
    case pathTooLong(String)
    case linkTargetMissing(String)
    case linkEscapes(String)
    case specialFile(String)
    case setuidOrSetgid(String)
    case duplicatePath(String)
    case fileUsedAsDirectory(String)
}

/// Pure zip-slip validation over a parsed listing.
///
/// Rejects: absolute paths, any `..` component, any
/// backslash (Windows traversal spellings; a literal
/// backslash in a macOS filename is sacrificed),
/// control characters, symlink/hardlink targets that
/// are absolute or resolve outside the output folder,
/// device/fifo/socket entries and setuid/setgid modes
/// when the listing exposes them, duplicate non-
/// directory paths (a second entry could swap a file
/// for a symlink), and any entry nested under a
/// non-directory entry (writing *through* a symlink or
/// file planted by an earlier entry — this is what
/// covers zip, whose name-only listing cannot show
/// which entries are symlinks).
public enum ArchiveEntryValidator {
    public static let maxEntries = 100_000
    public static let maxPathBytes = 4_096

    public static func validate(
        entries: [ArchiveEntry]
    ) -> Bool {
        rejection(entries: entries) == nil
    }

    /// First rejection found, or nil when the whole
    /// listing is safe to extract into a fresh folder.
    public static func rejection(
        entries: [ArchiveEntry]
    ) -> ArchiveRejection? {
        guard entries.count <= maxEntries else {
            return .tooManyEntries(entries.count)
        }
        var seen: [String: Bool] = [:] // path -> isDirectory
        var nonDirectories: Set<String> = []
        var ancestorDirectories: Set<String> = []
        for entry in entries {
            if let problem = validate(entry: entry) {
                return problem
            }
            let normalized = normalizedComponents(entry.path)
            if normalized.isEmpty {
                continue // "./" root entry
            }
            // Phase 32: APFS is case-insensitive (and
            // normalization-insensitive) by default, so
            // `A` (file) + `a/b`, or `Link` + `link/x`,
            // collide on disk while looking distinct to
            // a case-sensitive validator — a zip-slip
            // type-swap. All identity keys are folded.
            let folded = normalized.map(foldedComponent)
            let key = folded.joined(separator: "/")
            // Nested under a file/symlink/hardlink entry?
            for depth in 1..<folded.count {
                let ancestor = folded[..<depth]
                    .joined(separator: "/")
                if nonDirectories.contains(ancestor) {
                    return .fileUsedAsDirectory(entry.path)
                }
                ancestorDirectories.insert(ancestor)
            }
            // Or the reverse order: this entry is a
            // non-directory where an earlier entry already
            // needs a directory (type swap mid-extraction).
            let entryIsDirectory = entry.isDirectory
                || entry.path.hasSuffix("/")
            if !entryIsDirectory,
               ancestorDirectories.contains(key) {
                return .fileUsedAsDirectory(entry.path)
            }
            let isDirectory = entry.isDirectory
                || entry.path.hasSuffix("/")
            if let previous = seen[key] {
                // Duplicate directories are common and
                // harmless; anything else can swap types.
                if !(previous && isDirectory) {
                    return .duplicatePath(entry.path)
                }
            } else {
                seen[key] = isDirectory
                if !isDirectory {
                    nonDirectories.insert(key)
                }
            }
        }
        return nil
    }

    private static func validate(
        entry: ArchiveEntry
    ) -> ArchiveRejection? {
        let path = entry.path
        guard !path.isEmpty else { return .emptyPath }
        guard path.utf8.count <= maxPathBytes else {
            return .pathTooLong(path)
        }
        if path.unicodeScalars.contains(where: {
            $0.value < 0x20 || $0.value == 0x7F
        }) {
            return .controlCharacters(path)
        }
        if path.contains("\\") {
            return .backslashPath(path)
        }
        if path.hasPrefix("/") {
            return .absolutePath(path)
        }
        // Windows drive spelling, e.g. "C:/evil".
        let scalars = Array(path.unicodeScalars)
        if scalars.count >= 2, scalars[1] == ":",
           CharacterSet.letters.contains(scalars[0]) {
            return .absolutePath(path)
        }
        let components = path.split(
            separator: "/", omittingEmptySubsequences: false
        )
        if components.contains("..") {
            return .traversal(path)
        }
        for component in components
        where component.utf8.count > 255 {
            return .pathTooLong(path)
        }
        if let mode = entry.mode {
            let type = mode & 0o170000
            if type != 0, type != 0o100000,
               type != 0o040000, type != 0o120000 {
                return .specialFile(path)
            }
            if mode & 0o6000 != 0 {
                return .setuidOrSetgid(path)
            }
        }
        if entry.isSymlink || entry.isHardlink {
            guard let target = entry.linkTarget,
                  !target.isEmpty
            else {
                return .linkTargetMissing(path)
            }
            if target.unicodeScalars.contains(where: {
                $0.value < 0x20 || $0.value == 0x7F
            }) || target.contains("\\") {
                return .linkEscapes(path)
            }
            if target.hasPrefix("/") {
                return .linkEscapes(path)
            }
            // Symlink targets resolve against the link's
            // folder; hardlink targets name another
            // archive member, i.e. resolve against the
            // output root.
            var stack: [String] = entry.isSymlink
                ? Array(normalizedComponents(path).dropLast())
                : []
            for component in target.split(
                separator: "/",
                omittingEmptySubsequences: false
            ) {
                switch component {
                case "", ".":
                    continue
                case "..":
                    guard !stack.isEmpty else {
                        return .linkEscapes(path)
                    }
                    stack.removeLast()
                default:
                    stack.append(String(component))
                }
            }
        }
        return nil
    }

    /// Identity fold for one path component (Phase 32):
    /// lowercased and canonically composed, so case and
    /// Unicode-normalization variants of the same APFS
    /// name share one key.
    static func foldedComponent(
        _ component: String
    ) -> String {
        component.lowercased()
            .precomposedStringWithCanonicalMapping
    }

    /// Path components with "." and empty components
    /// dropped ("./a//b/" -> ["a", "b"]).
    static func normalizedComponents(
        _ path: String
    ) -> [String] {
        path.split(separator: "/")
            .filter { $0 != "." }
            .map(String.init)
    }
}

/// Pure parsers for the three listing formats. Every
/// parser returns nil on anything it cannot account
/// for, so the caller refuses the extraction
/// (fail-closed) instead of validating a partial view.
public enum ArchiveListingParser {
    public static func parse(
        _ text: String,
        kind: ArchiveKind
    ) -> [ArchiveEntry]? {
        switch kind {
        case .zip:
            return parseZipListing(text)
        case .tar:
            return parseTarListing(text)
        case .sevenZip:
            return parseSevenZipListing(text)
        }
    }

    /// `unzip -Z1`: one entry name per line. Names
    /// containing newlines are indistinguishable from
    /// extra entries; the split pieces are validated as
    /// paths, and the real name (with its newline) can
    /// only land inside the output folder.
    public static func parseZipListing(
        _ text: String
    ) -> [ArchiveEntry]? {
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        guard !lines.isEmpty,
              lines.allSatisfy({ !$0.isEmpty })
        else { return nil }
        return lines.map { line in
            ArchiveEntry(
                path: line,
                isDirectory: line.hasSuffix("/")
            )
        }
    }

    /// `tar -tvf` (bsdtar): one line per entry,
    /// `mode links owner group size Mon day time name`
    /// with `name -> target` for symlinks and
    /// `name link to target` for hardlinks. Owner/group
    /// containing spaces would shift the fields; the
    /// fixed-field checks below then fail and the whole
    /// archive is refused rather than misparsed.
    public static func parseTarListing(
        _ text: String
    ) -> [ArchiveEntry]? {
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" {
            lines.removeLast()
        }
        guard !lines.isEmpty else { return nil }
        var entries: [ArchiveEntry] = []
        for line in lines {
            guard let entry = parseTarLine(line) else {
                return nil
            }
            entries.append(entry)
        }
        return entries
    }

    private static func parseTarLine(
        _ line: String
    ) -> ArchiveEntry? {
        // Split into at most 9 fields; the 9th is the
        // name (which may contain spaces).
        var fields: [String] = []
        var rest = Substring(line)
        for _ in 0..<8 {
            let trimmed = rest.drop(while: { $0 == " " })
            guard let space = trimmed.firstIndex(of: " ")
            else { return nil }
            fields.append(String(trimmed[..<space]))
            rest = trimmed[trimmed.index(after: space)...]
        }
        let name = String(rest.drop(while: { $0 == " " }))
        guard !name.isEmpty, fields.count == 8,
              let mode = parseModeString(fields[0]),
              Int(fields[1]) != nil,
              isTarSizeField(fields[4]),
              isMonthField(fields[5]),
              Int(fields[6]) != nil,
              isTimeOrYearField(fields[7])
        else { return nil }

        let type = fields[0].first
        var entry = ArchiveEntry(
            path: name,
            isDirectory: type == "d",
            mode: mode
        )
        // Phase 34: the " -> " / " link to " markers are
        // ambiguous in a text listing. A regular file
        // literally named "a -> b", a symlink whose name
        // or target contains " -> ", and a hardlink
        // spelling in a non-hardlink line cannot be told
        // apart from the real marker, so splitting on
        // the first marker could validate a different
        // path/target than bsdtar will extract. Refuse
        // every ambiguous spelling (fail-closed; a legit
        // name containing the marker is sacrificed, like
        // backslash names in the validator).
        let arrowCount = name.components(
            separatedBy: " -> "
        ).count - 1
        let linkToCount = name.components(
            separatedBy: " link to "
        ).count - 1
        switch type {
        case "l":
            guard arrowCount == 1, linkToCount == 0,
                  let arrow = name.range(of: " -> ")
            else { return nil }
            entry.path = String(name[..<arrow.lowerBound])
            entry.linkTarget = String(name[arrow.upperBound...])
            entry.isSymlink = true
        case "h":
            guard linkToCount == 1, arrowCount == 0,
                  let marker = name.range(of: " link to ")
            else { return nil }
            entry.path = String(name[..<marker.lowerBound])
            entry.linkTarget = String(
                name[marker.upperBound...]
            )
            entry.isHardlink = true
        case "-", "d", "b", "c", "p", "s":
            guard arrowCount == 0, linkToCount == 0
            else { return nil }
            // validator rejects b/c/p/s via mode
        default:
            return nil
        }
        guard !entry.path.isEmpty else { return nil }
        return entry
    }

    private static func isTarSizeField(
        _ field: String
    ) -> Bool {
        // Byte count, or "major,minor" for devices.
        if Int64(field) != nil { return true }
        let parts = field.split(separator: ",")
        return parts.count == 2
            && parts.allSatisfy { Int($0) != nil }
    }

    private static func isMonthField(
        _ field: String
    ) -> Bool {
        [
            "Jan", "Feb", "Mar", "Apr", "May", "Jun",
            "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
        ].contains(field)
    }

    private static func isTimeOrYearField(
        _ field: String
    ) -> Bool {
        if field.count == 4, Int(field) != nil {
            return true // year
        }
        let parts = field.split(separator: ":")
        return parts.count == 2
            && parts.allSatisfy {
                $0.count == 2 && Int($0) != nil
            }
    }

    /// Unix mode string ("-rw-r--r--", "lrwxr-xr-x",
    /// optional trailing ACL/xattr marker) to mode bits.
    static func parseModeString(_ text: String) -> UInt32? {
        var characters = Array(text)
        if characters.count == 11,
           characters[10] == "+" || characters[10] == "@"
            || characters[10] == "." {
            characters.removeLast()
        }
        guard characters.count == 10 else { return nil }
        let typeBits: UInt32
        switch characters[0] {
        case "-": typeBits = 0o100000
        case "d": typeBits = 0o040000
        case "l": typeBits = 0o120000
        case "b": typeBits = 0o060000
        case "c": typeBits = 0o020000
        case "p": typeBits = 0o010000
        case "s": typeBits = 0o140000
        case "h": typeBits = 0o100000 // hardlink to file
        default: return nil
        }
        var mode = typeBits
        let permissionBits: [UInt32] = [
            0o400, 0o200, 0o100,
            0o040, 0o020, 0o010,
            0o004, 0o002, 0o001,
        ]
        for index in 0..<9 {
            let character = characters[index + 1]
            switch character {
            case "r", "w", "x":
                mode |= permissionBits[index]
            case "-":
                break
            case "s", "S":
                // setuid (owner) / setgid (group)
                if index == 2 { mode |= 0o4000 }
                if index == 5 { mode |= 0o2000 }
                if character == "s" {
                    mode |= permissionBits[index]
                }
            case "t", "T":
                if index == 8 { mode |= 0o1000 }
                if character == "t" {
                    mode |= permissionBits[index]
                }
            default:
                return nil
            }
        }
        return mode
    }

    /// `7z l -slt`: blank-line-separated `Key = Value`
    /// blocks. The first block describes the archive
    /// itself (it carries `Type =`); every later block
    /// is an entry and must carry `Path =`.
    public static func parseSevenZipListing(
        _ text: String
    ) -> [ArchiveEntry]? {
        // Phase 34: 7z on macOS emits LF; a CR would
        // ride inside values ("Path = a\r") and make
        // the validated path differ from the extracted
        // one. Refuse rather than trim-and-guess.
        guard !text.contains("\r") else { return nil }
        let blocks = text.components(
            separatedBy: "\n\n"
        )
        var entries: [ArchiveEntry] = []
        var sawArchiveBlock = false
        for block in blocks {
            var fields: [String: String] = [:]
            for line in block.components(separatedBy: "\n") {
                if line == "--"
                    || line.allSatisfy({ $0 == "-" })
                        && !line.isEmpty {
                    continue // separator rules
                }
                guard let equals = line.range(of: " = ")
                else {
                    if line.isEmpty { continue }
                    return nil
                }
                let key = String(line[..<equals.lowerBound])
                let value = String(line[equals.upperBound...])
                // Phase 34: a duplicated key in one block
                // (crafted "Path = safe" then
                // "Path = ../evil", or a second
                // "Symbolic Link =") previously overwrote
                // silently, so the validator could see a
                // different entry than 7z extracts.
                // Any duplicate key refuses the listing.
                guard fields[key] == nil else {
                    return nil
                }
                fields[key] = value
            }
            if fields.isEmpty {
                continue
            }
            if !sawArchiveBlock, fields["Type"] != nil {
                sawArchiveBlock = true
                continue
            }
            guard let path = fields["Path"], !path.isEmpty
            else { return nil }
            if fields["Anti"] == "+" {
                return nil // deletion marker: refuse
            }
            var entry = ArchiveEntry(path: path)
            entry.isDirectory = fields["Folder"] == "+"
                || path.hasSuffix("/")
            if let target = fields["Symbolic Link"] {
                entry.isSymlink = true
                entry.linkTarget = target
            }
            if let target = fields["Hard Link"] {
                entry.isHardlink = true
                entry.linkTarget = target
            }
            if let attributes = fields["Attributes"] {
                // Unix-created archives carry a mode
                // string among the attribute tokens.
                for token in attributes.split(separator: " ") {
                    if let mode = parseModeString(
                        String(token)
                    ) {
                        entry.mode = mode
                        if token.first == "l" {
                            entry.isSymlink = true
                        }
                        if token.first == "d" {
                            entry.isDirectory = true
                        }
                    }
                }
            }
            entries.append(entry)
        }
        guard sawArchiveBlock, !entries.isEmpty else {
            return nil
        }
        return entries
    }
}

/// Result of the post-extract walk. Relative paths, for
/// the app to surface in an alert/log. Non-empty
/// `failures` means something hostile could not be
/// removed and the output folder should be deleted.
public struct ArchiveCleanupReport: Sendable, Equatable {
    public var removedEscapingSymlinks: [String] = []
    public var removedSpecialFiles: [String] = []
    public var strippedPrivilegeBits: [String] = []
    public var failures: [String] = []

    public init() {}

    public var isClean: Bool {
        removedEscapingSymlinks.isEmpty
            && removedSpecialFiles.isEmpty
            && strippedPrivilegeBits.isEmpty
            && failures.isEmpty
    }
}

extension ArchiveExtractor {
    /// Wildcard-free temp name for the 7z safe copy
    /// (see `ArchiveExtractionPlan.requiresSafeArchiveCopy`).
    /// The `.7z` suffix is cosmetic; 7z detects the real
    /// format (including .rar) from content.
    public static func safeArchiveCopyURL(
        in directory: URL
    ) -> URL {
        directory.appendingPathComponent(
            "fluxora-extract-\(UUID().uuidString.lowercased()).7z"
        )
    }

    /// Post-extract defense in depth, run by the app
    /// after a successful extraction and before the
    /// output is revealed/quarantined: removes symlinks
    /// whose target escapes the output folder, removes
    /// device/fifo/socket entries, and strips
    /// setuid/setgid bits. Never follows symlinks while
    /// walking. Hardlinks to outside files cannot be
    /// detected here (they look like regular files);
    /// the pre-listing validator is what rejects them.
    public static func cleanupExtractedOutput(
        at outputDirectory: URL
    ) -> ArchiveCleanupReport {
        var report = ArchiveCleanupReport()
        let root = outputDirectory
            .resolvingSymlinksInPath().standardizedFileURL
        var stack: [URL] = [root]
        while let directory = stack.popLast() {
            let names = (try? FileManager.default
                .contentsOfDirectory(atPath: directory.path))
                ?? []
            for name in names {
                let url = directory
                    .appendingPathComponent(name)
                let relative = root.path == "/"
                    ? String(url.path.dropFirst())
                    : String(
                        url.path.dropFirst(root.path.count + 1)
                    )
                var info = stat()
                guard lstat(url.path, &info) == 0 else {
                    continue
                }
                switch info.st_mode & S_IFMT {
                case S_IFLNK:
                    if symlinkEscapes(url, root: root) {
                        if unlink(url.path) == 0 {
                            report.removedEscapingSymlinks
                                .append(relative)
                        } else {
                            report.failures.append(relative)
                        }
                    }
                case S_IFDIR:
                    stripPrivilegeBits(
                        url, info: info,
                        relative: relative, report: &report
                    )
                    stack.append(url)
                case S_IFREG:
                    stripPrivilegeBits(
                        url, info: info,
                        relative: relative, report: &report
                    )
                default:
                    // Device, fifo, socket: never keep.
                    if unlink(url.path) == 0 {
                        report.removedSpecialFiles
                            .append(relative)
                    } else {
                        report.failures.append(relative)
                    }
                }
            }
        }
        return report
    }

    private static func symlinkEscapes(
        _ url: URL,
        root: URL
    ) -> Bool {
        guard let target = try? FileManager.default
            .destinationOfSymbolicLink(atPath: url.path)
        else { return true }
        let resolved: URL
        if target.hasPrefix("/") {
            resolved = URL(fileURLWithPath: target)
        } else {
            resolved = url.deletingLastPathComponent()
                .appendingPathComponent(target)
        }
        // PathContainment resolves symlinks in the
        // existing prefix on both sides, so /var vs
        // /private/var spellings of the same folder
        // compare correctly and chained links that
        // escape through an intermediate symlink count
        // as escaping.
        return !PathContainment.isContained(
            resolved.standardizedFileURL.path, in: root
        )
    }

    private static func stripPrivilegeBits(
        _ url: URL,
        info: stat,
        relative: String,
        report: inout ArchiveCleanupReport
    ) {
        let mode = info.st_mode
        guard mode & 0o6000 != 0 else { return }
        if chmod(url.path, mode & ~mode_t(0o6000)) == 0 {
            report.strippedPrivilegeBits.append(relative)
        } else {
            report.failures.append(relative)
        }
    }
}
