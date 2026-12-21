import Darwin
import Foundation

/// Phase 22 (H1): `com.apple.quarantine` extended attribute.
///
/// Files Fluxora downloads must carry the same quarantine mark a
/// browser would set, so Gatekeeper/XProtect assess executables
/// and disk images on first open instead of trusting them
/// silently. The value format is the one LaunchServices uses:
///
///     <flags>;<hex unix timestamp>;<agent>;<uuid>
///
/// `0083` is the flag set browsers write for a downloaded file
/// that has not been assessed yet (quarantine + user-intent bits
/// as observed from Safari/Chrome downloads). Applying the mark
/// is best-effort and never throws: a filesystem that rejects
/// xattrs (some network volumes) must not fail an otherwise
/// verified download.
public enum Quarantine {
    /// Extended-attribute name.
    public static let attributeName = "com.apple.quarantine"

    /// Builds a quarantine value. `agent` is sanitized so it can
    /// never break the `;`-separated format (separators and
    /// control characters become `_`); an empty result falls
    /// back to "Fluxora".
    public static func value(
        agent: String = "Fluxora",
        date: Date = Date(),
        uuid: UUID = UUID()
    ) -> String {
        let sanitized = String(agent.map { character -> Character in
            if character == ";" || character.isNewline
                || character.unicodeScalars.contains(where: {
                    $0.value < 0x20 || $0.value == 0x7F
                }) {
                return "_"
            }
            return character
        }).trimmingCharacters(in: .whitespaces)
        let name = sanitized.isEmpty ? "Fluxora" : sanitized
        // Negative (pre-1970) timestamps clamp to 0: the field is
        // unsigned hex and a negative value would corrupt it.
        let seconds = max(0, Int64(date.timeIntervalSince1970))
        let hex = String(seconds, radix: 16)
        return "0083;\(hex);\(name);\(uuid.uuidString.lowercased())"
    }

    /// Sets the quarantine attribute on `url`, best-effort.
    /// Never throws and never follows a final-component symlink
    /// into marking some other file (`XATTR_NOFOLLOW`): callers
    /// apply this to the just-finalized regular file.
    /// Phase 34 (LOW-1): returns whether the mark landed
    /// (previously the `setxattr` result was discarded, so
    /// a volume rejecting xattrs failed silently).
    /// `@discardableResult` keeps every existing call
    /// site source-compatible.
    @discardableResult
    public static func apply(
        to url: URL,
        agent: String = "Fluxora"
    ) -> Bool {
        let value = value(agent: agent)
        return value.withCString { valuePointer in
            setxattr(
                url.path,
                attributeName,
                valuePointer,
                strlen(valuePointer),
                0,
                XATTR_NOFOLLOW
            ) == 0
        }
    }

    /// Phase 34 (H3): fd-based variant for finalize,
    /// where the partial is marked *before* it gains
    /// its final name. The descriptor pins the exact
    /// inode that will be linked, so no path swap can
    /// redirect the mark (or leave the linked file
    /// unmarked). Same best-effort/Bool contract.
    @discardableResult
    static func apply(
        toFileDescriptor descriptor: Int32,
        agent: String = "Fluxora"
    ) -> Bool {
        let value = value(agent: agent)
        return value.withCString { valuePointer in
            fsetxattr(
                descriptor,
                attributeName,
                valuePointer,
                strlen(valuePointer),
                0,
                0
            ) == 0
        }
    }

    /// Phase 34 (LOW-1): outcome of `applyAllReporting`.
    /// `markedFiles` counts only marks that landed;
    /// `failedFiles` counts regular files whose
    /// `setxattr` failed; `hitWalkCap` is true when
    /// the walk bound stopped marking with entries
    /// still unvisited (previously silent truncation).
    public struct ApplyAllReport: Sendable, Equatable {
        public var markedFiles: Int
        public var failedFiles: Int
        public var hitWalkCap: Bool
        public init(
            markedFiles: Int = 0,
            failedFiles: Int = 0,
            hitWalkCap: Bool = false
        ) {
            self.markedFiles = markedFiles
            self.failedFiles = failedFiles
            self.hitWalkCap = hitWalkCap
        }
    }

    /// Phase 32: quarantine EVERY output file, not just
    /// the top folder / last reported file. A directory
    /// mark does not propagate to its contents, so a
    /// multi-file torrent or playlist previously left
    /// most files unmarked for Gatekeeper.
    ///
    /// `paths` are tool-reported output paths (untrusted
    /// text): each must resolve — after symlink
    /// resolution of its existing portion — to
    /// `destinationDirectory` itself or inside it, or it
    /// is skipped (containment). Directories in the list
    /// are walked recursively (bounded, symlinks never
    /// followed or marked through: a symlinked entry is
    /// skipped entirely, since marking the link does
    /// nothing for Gatekeeper and following it could
    /// mark files outside the destination). Regular
    /// files are marked with `XATTR_NOFOLLOW`.
    /// Returns how many files were marked. Best-effort,
    /// never throws. Phase 34 (LOW-1): only marks that
    /// landed are counted; use `applyAllReporting`
    /// to also learn about failures / cap truncation.
    @discardableResult
    public static func applyAll(
        to paths: [String],
        containedIn destinationDirectory: URL,
        agent: String = "Fluxora"
    ) -> Int {
        applyAllReporting(
            to: paths,
            containedIn: destinationDirectory,
            agent: agent
        ).markedFiles
    }

    /// `applyAll` with the full report (LOW-1).
    public static func applyAllReporting(
        to paths: [String],
        containedIn destinationDirectory: URL,
        agent: String = "Fluxora"
    ) -> ApplyAllReport {
        let base = destinationDirectory
            .resolvingSymlinksInPath().standardizedFileURL
        var report = ApplyAllReport()
        var budget = maxWalkEntries
        var seen: Set<String> = []
        for path in paths {
            guard budget > 0 else {
                report.hitWalkCap = true
                break
            }
            guard let contained = containedURL(
                path, in: base
            ) else { continue }
            markTree(
                at: contained,
                agent: agent,
                budget: &budget,
                seen: &seen,
                report: &report
            )
        }
        return report
    }

    /// Walk bound: a torrent/playlist with more entries
    /// than this is pathological; marking stops rather
    /// than walking forever.
    static let maxWalkEntries = 100_000

    private static func markTree(
        at url: URL,
        agent: String,
        budget: inout Int,
        seen: inout Set<String>,
        report: inout ApplyAllReport
    ) {
        guard budget > 0 else {
            report.hitWalkCap = true
            return
        }
        budget -= 1
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        let type = info.st_mode & S_IFMT
        if type == S_IFLNK {
            return // never follow, never mark through
        }
        if type == S_IFREG {
            guard seen.insert(url.path).inserted else {
                return
            }
            if apply(to: url, agent: agent) {
                report.markedFiles += 1
            } else {
                report.failedFiles += 1
            }
            return
        }
        guard type == S_IFDIR else { return }
        // Mark the directory too (previous top-folder
        // behavior), then every regular file inside.
        apply(to: url, agent: agent)
        let children = (
            try? FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil
            )
        ) ?? []
        for child in children.sorted(
            by: { $0.path < $1.path }
        ) {
            guard budget > 0 else {
                report.hitWalkCap = true
                break
            }
            markTree(
                at: child,
                agent: agent,
                budget: &budget,
                seen: &seen,
                report: &report
            )
        }
    }

    /// Resolved URL for `path` (absolute, or relative to
    /// `base`) when it stays inside `base` after symlink
    /// resolution; nil otherwise. Self-contained copy of
    /// the containment policy (FluxoraOrganize's
    /// `PathContainment` is a different target and the
    /// CLI does not link it): the longest existing
    /// prefix is resolved, dangling final symlinks
    /// resolve lexically against their parent.
    static func containedURL(
        _ path: String, in base: URL
    ) -> URL? {
        guard !path.isEmpty, !path.contains("\0") else {
            return nil
        }
        let candidate: URL
        if path.hasPrefix("/") {
            candidate = URL(fileURLWithPath: path)
        } else {
            candidate = base.appendingPathComponent(path)
        }
        let resolvedCandidate = resolved(
            candidate.standardizedFileURL
        )
        let basePath = base.path
        let candidatePath = resolvedCandidate.path
        if candidatePath == basePath {
            return resolvedCandidate
        }
        let prefix = basePath == "/" ? "/" : basePath + "/"
        guard candidatePath.hasPrefix(prefix) else {
            return nil
        }
        return resolvedCandidate
    }

    private static func resolved(
        _ url: URL, depth: Int = 0
    ) -> URL {
        let standardized = url.standardizedFileURL
        var existing = standardized
        var tail: [String] = []
        while true {
            var info = stat()
            if lstat(existing.path, &info) == 0 {
                if info.st_mode & S_IFMT == S_IFLNK {
                    guard let target = try? FileManager
                        .default.destinationOfSymbolicLink(
                            atPath: existing.path
                        )
                    else { break }
                    let targetURL: URL
                    if target.hasPrefix("/") {
                        targetURL = URL(
                            fileURLWithPath: target
                        )
                    } else {
                        targetURL = existing
                            .deletingLastPathComponent()
                            .appendingPathComponent(target)
                    }
                    var combined = targetURL
                        .standardizedFileURL
                    for component in tail.reversed() {
                        combined.appendPathComponent(component)
                    }
                    guard depth < 40 else { return combined }
                    return resolved(
                        combined, depth: depth + 1
                    )
                }
                break
            }
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path { break }
            tail.append(existing.lastPathComponent)
            existing = parent
        }
        var result = existing.resolvingSymlinksInPath()
            .standardizedFileURL
        for component in tail.reversed() {
            result.appendPathComponent(component)
        }
        return result.standardizedFileURL
    }
}
