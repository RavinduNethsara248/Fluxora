import Darwin
import Foundation

/// External command-line tools the media engine shells out to.
/// They are NOT bundled with Fluxora (personal use; installed
/// via Homebrew — see Docs/MEDIA.md).
public enum MediaTool: String, CaseIterable, Sendable {
    case ytDlp = "yt-dlp"
    case ffmpeg = "ffmpeg"
    /// Optional (Phase 20): fast-download external
    /// downloader for yt-dlp. Same binary the torrent
    /// engine uses; media downloads work without it.
    case aria2c = "aria2c"

    public var installCommand: String {
        switch self {
        case .ytDlp, .ffmpeg:
            return "brew install yt-dlp ffmpeg"
        case .aria2c:
            return "brew install aria2"
        }
    }
}

/// Result of looking for the tools on this Mac.
public struct MediaTools: Sendable, Equatable {
    public var ytDlp: URL?
    public var ffmpeg: URL?
    /// aria2c, when installed (Phase 20 fast downloads).
    public var aria2c: URL?
    /// First line of `yt-dlp --version`, when the caller
    /// has probed it (Phase 22, H2). `discover()` is
    /// synchronous and does not probe; the app/CLI fills
    /// this in via `ToolDiscovery.version(of:)`. Nil or
    /// unparseable means the aria2 external downloader is
    /// NOT used (concurrent fragments still are): fast mode
    /// fails safe on an unknown yt-dlp.
    public var ytDlpVersion: String?

    public init(
        ytDlp: URL? = nil,
        ffmpeg: URL? = nil,
        aria2c: URL? = nil,
        ytDlpVersion: String? = nil
    ) {
        self.ytDlp = ytDlp
        self.ffmpeg = ffmpeg
        self.aria2c = aria2c
        self.ytDlpVersion = ytDlpVersion
    }

    /// Media downloads can start (ffmpeg only affects merging /
    /// audio extraction; video may still work without it).
    public var canDownload: Bool { ytDlp != nil }
}

/// Locates `yt-dlp` / `ffmpeg` / `aria2c` (Phase 22, M11:
/// absolute-path discovery only). Only the fixed trusted
/// directories below are searched by default; the process
/// PATH is never consulted, so a user-writable PATH entry
/// cannot substitute a tool. A search directory must be an
/// absolute path and must not be world-writable. (Same
/// policy as the torrent engine's aria2c discovery.)
public enum ToolDiscovery {
    public static let defaultSearchPaths: [String] = [
        "/opt/homebrew/bin",   // Apple Silicon Homebrew
        "/usr/local/bin",      // Intel Homebrew / manual
        "/usr/bin",
    ]

    /// Finds an executable tool in `searchPaths` (checked
    /// in order). `environment` is accepted for source
    /// compatibility but deliberately unused: PATH is not
    /// a tool source (Phase 22, M11). Injectable for tests.
    public static func locate(
        _ tool: MediaTool,
        searchPaths: [String] = defaultSearchPaths,
        environment: [String: String] =
            ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> URL? {
        _ = environment
        for directory in searchPaths
        where isTrustedSearchDirectory(
            directory, fileManager: fileManager
        ) {
            let candidate = URL(
                fileURLWithPath: directory, isDirectory: true
            ).appendingPathComponent(tool.rawValue)
            if fileManager.isExecutableFile(
                atPath: candidate.path
            ), isTrustedToolFile(
                candidate: candidate,
                searchDirectory: directory,
                fileManager: fileManager
            ) {
                return candidate
            }
        }
        return nil
    }

    public static func discover(
        searchPaths: [String] = defaultSearchPaths,
        environment: [String: String] =
            ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> MediaTools {
        MediaTools(
            ytDlp: locate(
                .ytDlp,
                searchPaths: searchPaths,
                environment: environment,
                fileManager: fileManager
            ),
            ffmpeg: locate(
                .ffmpeg,
                searchPaths: searchPaths,
                environment: environment,
                fileManager: fileManager
            ),
            aria2c: locate(
                .aria2c,
                searchPaths: searchPaths,
                environment: environment,
                fileManager: fileManager
            )
        )
    }

    /// Whether a search directory may hold a trusted tool:
    /// absolute, and not world-writable when its permissions
    /// can be read (Phase 22, M11). Pure core is separate
    /// for tests.
    static func isTrustedSearchDirectory(
        _ path: String,
        fileManager: FileManager = .default
    ) -> Bool {
        let permissions = (
            try? fileManager.attributesOfItem(atPath: path)
        )?[.posixPermissions] as? Int
        return isTrustedSearchDirectory(
            path, posixPermissions: permissions
        )
    }

    static func isTrustedSearchDirectory(
        _ path: String,
        posixPermissions: Int?
    ) -> Bool {
        // Phase 32 fail-closed: unknown permissions
        // refuse. Only WORLD-writable refuses (santa
        // fix): Homebrew prefixes are routinely 0o775
        // (group admin), so refusing group-writable
        // would break tool discovery on a standard
        // install. Residual, accepted: any member of
        // the directory's group (typically admin/staff,
        // whose members can already administer the Mac)
        // could plant a tool here; world-writable,
        // where any local account could, still refuses.
        guard path.hasPrefix("/"),
              let posixPermissions,
              posixPermissions & 0o002 == 0
        else { return false }
        return true
    }

    /// Phase 32 pure tool-file trust policy: the resolved
    /// executable must stay inside the search directory's
    /// parent prefix (Homebrew links `bin/yt-dlp` into
    /// `Cellar/…` under the same prefix; a symlink out of
    /// the prefix — e.g. into a user-writable folder — is
    /// refused), be a regular file, not world-writable
    /// (group-writable allowed, same Homebrew-0o775
    /// rationale as the search directory above), and
    /// owned by root or the current user
    /// (never a third account). User-owned Homebrew
    /// prefixes remain accepted: refusing them would
    /// refuse every Homebrew install, and same-user
    /// tampering is out of scope for a personal app.
    static func isTrustedToolFile(
        resolvedPath: String,
        searchDirectory: String,
        posixPermissions: Int?,
        ownerID: Int?,
        currentUserID: Int,
        isRegularFile: Bool
    ) -> Bool {
        guard isRegularFile,
              let posixPermissions,
              posixPermissions & 0o002 == 0,
              posixPermissions & 0o111 != 0,
              let ownerID,
              ownerID == 0 || ownerID == currentUserID
        else { return false }
        let prefix = (searchDirectory as NSString)
            .deletingLastPathComponent
        guard prefix.hasPrefix("/") else { return false }
        let root = prefix == "/" ? "/" : prefix + "/"
        return resolvedPath.hasPrefix(root)
    }

    /// Filesystem wrapper for `isTrustedToolFile`:
    /// resolves symlinks, then stats the target.
    static func isTrustedToolFile(
        candidate: URL,
        searchDirectory: String,
        fileManager: FileManager = .default
    ) -> Bool {
        let resolved = candidate.resolvingSymlinksInPath()
        guard let attributes = try? fileManager
            .attributesOfItem(atPath: resolved.path)
        else { return false }
        return isTrustedToolFile(
            resolvedPath: resolved.path,
            searchDirectory: searchDirectory,
            posixPermissions: attributes[.posixPermissions]
                as? Int,
            ownerID: attributes[.ownerAccountID] as? Int,
            currentUserID: Int(getuid()),
            isRegularFile: (attributes[.type]
                as? FileAttributeType) == .typeRegular
        )
    }

    /// Hard cap on captured `--version` output (Phase 23):
    /// a real version banner is a few hundred bytes; a
    /// tool spewing more is killed, not buffered.
    static let maxVersionOutputBytes = 65_536
    /// `--version` probe timeout (Phase 22/23).
    static let versionTimeoutSeconds: TimeInterval = 10

    /// First line of `<tool> --version`, or nil if the tool
    /// cannot be run. Runs in its own process group with
    /// the allowlisted, HOME-isolated environment
    /// (Phase 22 M9/M11, Phase 23 tool-home), is
    /// terminated after `versionTimeoutSeconds`, and its
    /// captured output is capped at
    /// `maxVersionOutputBytes` — exceeding the cap kills
    /// the process group immediately and yields nil.
    public static func version(
        of executable: URL
    ) async -> String? {
        guard let environment = ToolHomeEnvironment
            .isolatedEnvironment()
        else { return nil }
        let capture = VersionCapture()
        let runner = ProcessGroupRunner(
            executable: executable,
            arguments: ["--version"],
            environment: environment,
            onStdout: { capture.append($0) },
            onStderr: { capture.append($0) }
        )
        capture.setOnOverflow { runner.terminate() }
        return await withCheckedContinuation { continuation in
            let box = ResumeOnceBox(continuation)
            runner.setOnExit { _ in
                box.resume(capture.firstLine)
            }
            do {
                try runner.launch()
            } catch {
                box.resume(nil)
                return
            }
            DispatchQueue.global().asyncAfter(
                deadline: .now() + versionTimeoutSeconds
            ) {
                if runner.isRunning {
                    runner.terminate()
                    box.resume(nil)
                }
            }
        }
    }

}

/// Resumes a continuation exactly once, from any thread.
/// `@unchecked Sendable` justification: the continuation is
/// taken under `lock`, so only one resume can happen.
final class ResumeOnceBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation:
        CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// Capped `--version` output capture (Phase 23): at most
/// `ToolDiscovery.maxVersionOutputBytes` are retained;
/// seeing more than the cap flags overflow, fires the
/// overflow handler once (the probe kills the process
/// group), and makes `firstLine` nil — output that large
/// is not a version banner. Internal (not private) so
/// tests can drive it directly.
/// `@unchecked Sendable` justification: access under `lock`;
/// the overflow handler is invoked outside the lock.
final class VersionCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var totalSeen = 0
    private var overflowedFlag = false
    private var overflowHandler: (@Sendable () -> Void)?

    var overflowed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return overflowedFlag
    }

    func setOnOverflow(
        _ handler: @escaping @Sendable () -> Void
    ) {
        lock.lock()
        overflowHandler = handler
        let alreadyOverflowed = overflowedFlag
        lock.unlock()
        if alreadyOverflowed { handler() }
    }

    func append(_ chunk: Data) {
        lock.lock()
        totalSeen += chunk.count
        let cap = ToolDiscovery.maxVersionOutputBytes
        if data.count < cap {
            data.append(chunk.prefix(cap - data.count))
        }
        var handler: (@Sendable () -> Void)?
        if totalSeen > cap, !overflowedFlag {
            overflowedFlag = true
            handler = overflowHandler
        }
        lock.unlock()
        handler?()
    }

    var firstLine: String? {
        lock.lock()
        let captured = data
        let overflow = overflowedFlag
        lock.unlock()
        guard !overflow else { return nil }
        let text = String(data: captured, encoding: .utf8)
            ?? ""
        guard let first = text
            .split(whereSeparator: { $0.isNewline })
            .first.map(String.init)
        else { return nil }
        // The banner is displayed in the UI: strip control
        // characters and bound its length.
        let cleaned = String(String.UnicodeScalarView(
            first.unicodeScalars.filter {
                $0.value >= 0x20 && $0.value != 0x7F
            }
        )).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(512))
    }
}

/// Phase 23: subprocess HOME isolation. yt-dlp/aria2c/
/// ffmpeg do not need the user's real HOME, and giving it
/// to them lets residue there steer downloads: yt-dlp
/// user plugins and config under `~/.config/yt-dlp` (or
/// `$XDG_CONFIG_HOME/yt-dlp`), `~/.netrc`, aria2's
/// `~/.aria2/aria2.conf`. `--ignore-config`/`--no-conf`
/// cover config files, but yt-dlp has no flag that
/// disables its default plugin directories
/// (`--plugin-dirs` only adds directories), so the
/// reliable switch is an empty HOME: children get
/// `~/Library/Application Support/Fluxora/tool-home`
/// (created 0700) as HOME, with XDG cache/config/data
/// inside it. Tool caches (yt-dlp extractor cache, aria2
/// DHT routing table) persist there across runs, which
/// is fine — Fluxora owns that directory. TMPDIR, PATH
/// and locale from the Phase 22 allowlist are preserved.
/// Duplicated in FluxoraTorrent as
/// `TorrentToolHomeEnvironment` (independent targets).
enum ToolHomeEnvironment {
    /// Pure: the tool-home for a real home directory, or
    /// nil when `realHome` is missing/relative (never
    /// guess a HOME from a relative path).
    static func toolHomeDirectory(
        realHome: String?
    ) -> URL? {
        guard let realHome, realHome.hasPrefix("/"),
              realHome.count > 1
        else { return nil }
        return URL(
            fileURLWithPath: realHome, isDirectory: true
        ).appendingPathComponent(
            "Library/Application Support/Fluxora/tool-home",
            isDirectory: true
        )
    }

    /// Pure: `base` (the Phase 22 allowlist) with HOME and
    /// the XDG directories pointed inside `toolHome`.
    /// Everything else (PATH, TMPDIR, LANG, LC_ALL) is
    /// preserved untouched.
    static func environment(
        base: [String: String],
        toolHome: URL
    ) -> [String: String] {
        var result = base
        result["HOME"] = toolHome.path
        result["XDG_CACHE_HOME"] = toolHome
            .appendingPathComponent(".cache", isDirectory: true)
            .path
        result["XDG_CONFIG_HOME"] = toolHome
            .appendingPathComponent(
                ".config", isDirectory: true
            ).path
        result["XDG_DATA_HOME"] = toolHome
            .appendingPathComponent(
                ".local/share", isDirectory: true
            ).path
        return result
    }

    /// The environment every media subprocess launch uses:
    /// Phase 22 allowlist + tool-home isolation. The
    /// tool-home is created (0700) before launch. Phase 32:
    /// if it cannot be prepared (unwritable Application
    /// Support, a planted symlink) this returns nil and
    /// callers refuse to launch (fail-closed).
    static func isolatedEnvironment(
        from environment: [String: String] =
            ProcessInfo.processInfo.environment
    ) -> [String: String]? {
        let base = SubprocessEnvironment.sanitized(
            from: environment
        )
        let realHome = base["HOME"] ?? NSHomeDirectory()
        // Phase 32 fail-closed: no tool-home, no launch.
        // Falling back to the real HOME would re-expose
        // user yt-dlp plugins/config, ~/.netrc and
        // ~/.aria2 residue exactly when something is
        // already wrong (planted symlink, unwritable
        // Application Support).
        guard let toolHome = toolHomeDirectory(
            realHome: realHome
        ), prepareToolHome(at: toolHome) else {
            return nil
        }
        return self.environment(base: base, toolHome: toolHome)
    }

    /// Creates the tool-home and its XDG subdirectories
    /// with 0700 permissions (tightening existing ones).
    /// Refuses (false) if any of them is a symlink, so a
    /// planted link cannot redirect tool writes into the
    /// real HOME. A symlink swapped in after this check
    /// by another same-user process is out of scope.
    @discardableResult
    static func prepareToolHome(
        at toolHome: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let directories = [
            toolHome,
            toolHome.appendingPathComponent(
                ".cache", isDirectory: true
            ),
            toolHome.appendingPathComponent(
                ".config", isDirectory: true
            ),
            toolHome.appendingPathComponent(
                ".local/share", isDirectory: true
            ),
        ]
        for directory in directories {
            if (try? fileManager.destinationOfSymbolicLink(
                atPath: directory.path
            )) != nil {
                return false
            }
            do {
                try fileManager.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                try fileManager.setAttributes(
                    [.posixPermissions: 0o700],
                    ofItemAtPath: directory.path
                )
            } catch {
                return false
            }
        }
        return true
    }
}

/// A dotted numeric tool version (Phase 22): yt-dlp dates
/// (`2026.06.09`), ffmpeg (`8.0.1`), aria2 (`1.37.0`).
/// Pure parsing/comparison, unit-tested.
public struct MediaToolVersion: Comparable, Equatable,
    Sendable
{
    public let components: [Int]

    public init(components: [Int]) {
        self.components = components
    }

    /// Extracts the first dotted version from a `--version`
    /// line, e.g. `2026.06.09`, `ffmpeg version 8.0.1 …`,
    /// `aria2 version 1.37.0`. Nil when there is no dotted
    /// numeric version, or when letters run straight into
    /// it (`2026.06.09rc1` is a pre-release of the floor,
    /// not the floor, and must not pass a floor check).
    public static func parse(
        _ text: String
    ) -> MediaToolVersion? {
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            guard characters[index].isNumber else {
                index += 1
                continue
            }
            var end = index
            while end < characters.count,
                  characters[end].isNumber
                      || characters[end] == "." {
                end += 1
            }
            // A letter glued to the version (rc1, -git is
            // fine, it starts with punctuation) makes the
            // exact release ambiguous: fail closed.
            if end < characters.count,
               characters[end].isLetter {
                return nil
            }
            let token = String(characters[index..<end])
                .trimmingCharacters(
                    in: CharacterSet(charactersIn: ".")
                )
            let parts = token.split(separator: ".")
            if parts.count >= 2,
               parts.allSatisfy({
                   !$0.isEmpty
                       && $0.allSatisfy { $0.isNumber }
               }) {
                let numbers = parts.compactMap {
                    Int($0)
                }
                if numbers.count == parts.count {
                    return MediaToolVersion(
                        components: numbers
                    )
                }
            }
            index = end
        }
        return nil
    }

    public static func < (
        lhs: MediaToolVersion, rhs: MediaToolVersion
    ) -> Bool {
        let count = max(
            lhs.components.count, rhs.components.count
        )
        for index in 0..<count {
            let left = index < lhs.components.count
                ? lhs.components[index] : 0
            let right = index < rhs.components.count
                ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        return false
    }

    public func isAtLeast(
        _ minimum: MediaToolVersion
    ) -> Bool {
        self >= minimum
    }

    /// Staleness display helper (Phase 22, M11): true when
    /// `versionText` is older than `minimum`, or cannot be
    /// parsed at all (unknown is shown as needing update,
    /// never as current).
    public static func isOlder(
        _ versionText: String?,
        than minimum: MediaToolVersion
    ) -> Bool {
        guard let versionText,
              let version = parse(versionText)
        else { return true }
        return version < minimum
    }
}

/// Phase 22 (H2): the aria2 external-downloader fast path
/// is only enabled on a yt-dlp new enough to route
/// protocols correctly (`--downloader dash,m3u8:native`)
/// and to accept the `NAME:ARGS` external-downloader-args
/// form. Below the floor, or when the version is unknown,
/// fast mode keeps `--concurrent-fragments` only.
public enum YtDlpVersionPolicy {
    public static let minimumExternalDownloaderVersion =
        MediaToolVersion(components: [2026, 6, 9])

    public static func supportsExternalDownloader(
        version: String?
    ) -> Bool {
        guard let version,
              let parsed = MediaToolVersion.parse(version)
        else { return false }
        return parsed.isAtLeast(
            minimumExternalDownloaderVersion
        )
    }
}
