import Darwin
import Foundation

/// Phase 23 path/text safety helpers shared by the app:
/// containment checks for user/server-supplied paths,
/// the plain-http executable warning classifier, and
/// notification text sanitization. Pure except for the
/// filesystem reads containment needs (lstat/symlink
/// resolution); no state.

/// Whether a path stays inside a directory after lexical
/// standardization *and* symlink resolution of the
/// existing portion. Use before opening/deleting/
/// revealing a path that came from a server, a database
/// record, or an archive listing.
public enum PathContainment {
    /// True when `path` (absolute, or relative to
    /// `directory`) resolves to `directory` itself or
    /// somewhere inside it. Empty paths and paths
    /// containing NUL are never contained. A symlinked
    /// component that escapes — including a dangling
    /// final symlink pointing outside — is not contained,
    /// and neither is a not-yet-existing path under a
    /// symlinked parent that escapes.
    public static func isContained(
        _ path: String,
        in directory: URL
    ) -> Bool {
        containedURL(path, in: directory) != nil
    }

    /// The resolved absolute URL for `path` when it is
    /// contained in `directory`, else nil. The returned
    /// URL has symlinks in its existing portion resolved,
    /// so callers should operate on it rather than
    /// re-joining the raw string.
    public static func containedURL(
        _ path: String,
        in directory: URL
    ) -> URL? {
        guard !path.isEmpty, !path.contains("\0") else {
            return nil
        }
        let base = resolved(directory)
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
        // Trailing-slash prefix: "/tmp/foo2" must not
        // count as inside "/tmp/foo". Root is its own
        // prefix.
        let prefix = basePath == "/" ? "/" : basePath + "/"
        guard candidatePath.hasPrefix(prefix) else {
            return nil
        }
        return resolvedCandidate
    }

    /// Standardizes `url` and resolves symlinks in the
    /// longest existing prefix (the final component may
    /// be a dangling symlink: its target is resolved
    /// lexically against its parent). Non-existing tail
    /// components are appended lexically, with `..`
    /// already collapsed by standardization.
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
                    // Resolve the link itself, including
                    // dangling targets, then re-walk: the
                    // target may contain further links or
                    // `..` components.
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
                    // Symlink loop: stop resolving; the
                    // lexical path is compared as-is and
                    // any real open would fail with ELOOP.
                    guard depth < 40 else {
                        return combined
                    }
                    return resolved(combined, depth: depth + 1)
                }
                break
            }
            let parent = existing.deletingLastPathComponent()
            if parent.path == existing.path {
                break // reached root; nothing exists
            }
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

/// Phase 23: warn before downloading an executable or
/// archive over plain http, where a network attacker can
/// substitute the bytes that will later be run/unpacked.
/// Classification is by URL path extension only (query
/// and fragment ignored); https and non-executable
/// extensions never warn. The app owns presenting the
/// warning and remembering any user override.
public enum InsecureDownloadWarning {
    public static let riskyExtensions: Set<String> = [
        "app", "pkg", "dmg", "zip", "sh", "command",
        "mpkg", "xip", "tar", "gz", "tgz", "7z", "rar",
        "iso", "exe", "msi", "jar", "scpt", "workflow",
    ]

    public static func needsWarning(url: URL) -> Bool {
        guard url.scheme?.lowercased() == "http" else {
            return false
        }
        // pathExtension ignores query/fragment, so
        // "file.zip?token=…" and "file?x=.zip" classify
        // by the real path.
        return riskyExtensions.contains(
            url.pathExtension.lowercased()
        )
    }
}

/// Sanitization for text that lands in notifications
/// (and other single-line UI): filenames and titles are
/// server-controlled and must not spoof rendering with
/// bidi overrides or break layout with newlines.
public enum TextSanitizer {
    /// Strips control characters and bidi/format scalars
    /// (same set as `FilenameSanitizer`: U+061C,
    /// U+200B-200F, U+202A-202E, U+2060, U+2066-2069,
    /// U+FEFF), collapses every whitespace run to one
    /// space, trims, and caps at `maxLength` characters
    /// with a trailing ellipsis when truncated.
    /// `maxLength <= 0` yields "".
    public static func notificationText(
        _ text: String,
        maxLength: Int = 120
    ) -> String {
        guard maxLength > 0 else { return "" }
        var cleaned = ""
        cleaned.reserveCapacity(text.count)
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if isDisallowedFormatScalar(scalar) {
                continue
            }
            if CharacterSet.whitespacesAndNewlines
                .contains(scalar)
                || CharacterSet.controlCharacters
                    .contains(scalar) {
                pendingSpace = !cleaned.isEmpty
                continue
            }
            if pendingSpace {
                cleaned.append(" ")
                pendingSpace = false
            }
            cleaned.unicodeScalars.append(scalar)
        }
        guard cleaned.count > maxLength else {
            return cleaned
        }
        if maxLength == 1 {
            return "…"
        }
        return String(cleaned.prefix(maxLength - 1)) + "…"
    }

    private static func isDisallowedFormatScalar(
        _ scalar: Unicode.Scalar
    ) -> Bool {
        switch scalar.value {
        case 0x061C, 0x200B...0x200F, 0x202A...0x202E,
             0x2060, 0x2066...0x2069, 0xFEFF:
            return true
        default:
            return false
        }
    }
}
