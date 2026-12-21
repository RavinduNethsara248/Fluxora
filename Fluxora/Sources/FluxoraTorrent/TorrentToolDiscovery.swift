import Darwin
import Foundation

/// The external command-line tool the torrent engine shells
/// out to. aria2 is NOT bundled with Fluxora (personal use;
/// installed via Homebrew — see Docs/TORRENTS.md). Chosen over
/// linking libtorrent: no C++ dependency in the app, a small
/// well-tested binary, and the same subprocess pattern as the
/// Phase 9 media engine (yt-dlp).
public enum TorrentTool: String, Sendable {
    case aria2c = "aria2c"

    public var installCommand: String {
        "brew install aria2"
    }
}

/// Result of looking for aria2c on this Mac.
public struct TorrentTools: Sendable, Equatable {
    public var aria2c: URL?

    public init(aria2c: URL? = nil) {
        self.aria2c = aria2c
    }

    public var canDownload: Bool { aria2c != nil }
}

/// Locates `aria2c` (Phase 22, M11: absolute-path
/// discovery only, same policy as FluxoraMedia's
/// ToolDiscovery). Only fixed trusted directories are
/// searched; PATH is never consulted, and a search
/// directory must be absolute and not world-writable.
public enum TorrentToolDiscovery {
    public static let defaultSearchPaths: [String] = [
        "/opt/homebrew/bin",   // Apple Silicon Homebrew
        "/usr/local/bin",      // Intel Homebrew / manual
        "/usr/bin",
    ]

    /// Finds the aria2c executable in `searchPaths`.
    /// `environment` is accepted for source compatibility
    /// but deliberately unused (PATH is not a tool source).
    /// Injectable for tests.
    public static func locate(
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
            ).appendingPathComponent(TorrentTool.aria2c.rawValue)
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
    ) -> TorrentTools {
        TorrentTools(
            aria2c: locate(
                searchPaths: searchPaths,
                environment: environment,
                fileManager: fileManager
            )
        )
    }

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

    /// Hard cap on captured `--version` output (Phase 23).
    static let maxVersionOutputBytes = 65_536
    /// `--version` probe timeout (Phase 22/23).
    static let versionTimeoutSeconds: TimeInterval = 10

    /// First line of `aria2c --version`
    /// (e.g. "aria2 version 1.37.0"), or nil if the tool
    /// cannot be run. Own process group, allowlisted
    /// HOME-isolated environment, terminated after
    /// `versionTimeoutSeconds`, captured output capped at
    /// `maxVersionOutputBytes` — exceeding the cap kills
    /// the process group immediately and yields nil
    /// (Phase 22 M9/M11, Phase 23).
    public static func version(
        of executable: URL
    ) async -> String? {
        guard let environment = TorrentToolHomeEnvironment
            .isolatedEnvironment()
        else { return nil }
        let capture = TorrentVersionCapture()
        let runner = ProcessGroupRunner(
            executable: executable,
            arguments: ["--version"],
            environment: environment,
            onStdout: { capture.append($0) },
            onStderr: { capture.append($0) }
        )
        capture.setOnOverflow { runner.terminate() }
        return await withCheckedContinuation { continuation in
            let box = TorrentResumeOnceBox(continuation)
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
/// (Duplicated from FluxoraMedia rather than shared: the two
/// engines are independent targets with no dependencies.)
final class TorrentResumeOnceBox<T: Sendable>:
    @unchecked Sendable
{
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

/// Capped `--version` output capture (Phase 23, see
/// FluxoraMedia's `VersionCapture`): at most
/// `TorrentToolDiscovery.maxVersionOutputBytes` retained;
/// more than the cap flags overflow, fires the handler
/// once (probe kills the process group), `firstLine` nil.
/// Internal so tests can drive it directly.
/// `@unchecked Sendable` justification: access under
/// `lock`; handler invoked outside the lock.
final class TorrentVersionCapture: @unchecked Sendable {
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
        let cap = TorrentToolDiscovery.maxVersionOutputBytes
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
        let cleaned = String(String.UnicodeScalarView(
            first.unicodeScalars.filter {
                $0.value >= 0x20 && $0.value != 0x7F
            }
        )).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(512))
    }
}

/// Phase 23: subprocess HOME isolation for aria2c,
/// duplicated from FluxoraMedia's `ToolHomeEnvironment`
/// (independent targets, no shared dependency — keep in
/// sync). aria2c does not need the real HOME; giving it
/// one lets `~/.aria2/aria2.conf` residue steer it
/// (`--no-conf` covers that file, but the DHT routing
/// table and any future HOME-relative state also move).
/// Children get
/// `~/Library/Application Support/Fluxora/tool-home`
/// (0700) as HOME with XDG dirs inside it — the same
/// tool-home the media engine uses, so aria2's DHT table
/// persists in one Fluxora-owned place. TMPDIR/PATH/
/// locale from the Phase 22 allowlist are preserved.
enum TorrentToolHomeEnvironment {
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

    /// Allowlist + tool-home isolation for every torrent
    /// subprocess launch. Phase 32: nil when the
    /// tool-home cannot be prepared; callers refuse to
    /// launch rather than fall back to the real HOME.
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

    /// Creates tool-home + XDG subdirectories at 0700,
    /// refusing symlinks (see FluxoraMedia).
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

/// Dotted numeric tool version + staleness helper for
/// aria2 display (Phase 22, M11). Duplicated from
/// FluxoraMedia's `MediaToolVersion` (independent targets).
public struct TorrentToolVersion: Comparable, Equatable,
    Sendable
{
    public let components: [Int]

    public init(components: [Int]) {
        self.components = components
    }

    public static func parse(
        _ text: String
    ) -> TorrentToolVersion? {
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
                let numbers = parts.compactMap { Int($0) }
                if numbers.count == parts.count {
                    return TorrentToolVersion(
                        components: numbers
                    )
                }
            }
            index = end
        }
        return nil
    }

    public static func < (
        lhs: TorrentToolVersion, rhs: TorrentToolVersion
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

    /// True when older than `minimum` or unparseable
    /// (unknown is shown as needing update).
    public static func isOlder(
        _ versionText: String?,
        than minimum: TorrentToolVersion
    ) -> Bool {
        guard let versionText,
              let version = parse(versionText)
        else { return true }
        return version < minimum
    }
}
