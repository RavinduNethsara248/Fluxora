import Darwin
import Foundation

/// Filename determination and sanitization.
///
/// Priority: RFC 5987 `filename*` (UTF-8) from Content-Disposition,
/// then plain `filename=`, then the URL path's last component, then
/// the default name "download". Every candidate passes through
/// `sanitize`, so a hostile or broken server cannot make Fluxora
/// write outside the destination directory or create hidden /
/// reserved / absurdly long names. Unicode (including Sinhala) is
/// preserved.
public enum FilenameSanitizer {
    public static let defaultName = "download"
    /// Upper bound on the final name in UTF-8 bytes,
    /// measured in canonically DECOMPOSED form
    /// (Phase 34, L3). 180 leaves room under the
    /// 255-byte filesystem limit for the partial name
    /// (`.` + name + `.fluxora-partial-` + 36-char
    /// UUID = name + 54 <= 234) and for collision
    /// suffixes like " (12)". Previously 200 measured
    /// as-written: a 200-byte NFC name could expand
    /// past 255 decomposed (Hangul syllable 3 bytes
    /// NFC -> 9 bytes of jamo NFD), so partial
    /// creation failed ENAMETOOLONG for names the
    /// sanitizer had accepted.
    public static let maxUTF8Bytes = 180

    /// UTF-8 byte count of the canonically decomposed
    /// form — the length APFS/HFS+ effectively store
    /// and limit. Never smaller than the as-written
    /// count for the scripts that decompose.
    static func decomposedUTF8Count(_ name: String) -> Int {
        (name as NSString)
            .decomposedStringWithCanonicalMapping.utf8.count
    }

    // MARK: Determination

    /// Determines the (sanitized) download filename.
    public static func determineFilename(
        contentDisposition: String?,
        finalURL: URL
    ) -> String {
        if let disposition = contentDisposition,
           let name = filename(fromContentDisposition: disposition) {
            let sanitized = sanitize(name)
            if !sanitized.isEmpty {
                return sanitized
            }
        }
        let lastComponent = finalURL.lastPathComponent
        if !lastComponent.isEmpty, lastComponent != "/" {
            let decoded = lastComponent.removingPercentEncoding ?? lastComponent
            let sanitized = sanitize(decoded)
            if !sanitized.isEmpty {
                return sanitized
            }
        }
        return defaultName
    }

    /// Extracts the filename from a Content-Disposition header value.
    /// Returns the RFC 5987 extended form decoded when present,
    /// otherwise the plain `filename=` value, otherwise nil.
    /// The result is NOT yet sanitized.
    public static func filename(fromContentDisposition header: String) -> String? {
        let parameters = parseParameters(header)
        if let extended = parameters["filename*"],
           let decoded = decodeRFC5987(extended) {
            return decoded
        }
        if let plain = parameters["filename"] {
            return plain
        }
        return nil
    }

    /// Parses `key=value` parameters after the disposition type,
    /// respecting quoted strings (semicolons inside quotes do not
    /// split) and backslash escapes inside quotes. Keys are
    /// lowercased; values are unquoted and unescaped.
    static func parseParameters(_ header: String) -> [String: String] {
        var result: [String: String] = [:]
        // Split on semicolons that are not inside quotes.
        var segments: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false
        for character in header {
            if escaped {
                current.append(character)
                escaped = false
                continue
            }
            if character == "\\", inQuotes {
                current.append(character)
                escaped = true
                continue
            }
            if character == "\"" {
                inQuotes.toggle()
                current.append(character)
                continue
            }
            if character == ";", !inQuotes {
                segments.append(current)
                current = ""
                continue
            }
            current.append(character)
        }
        segments.append(current)

        // First segment is the disposition type ("attachment", ...).
        for segment in segments.dropFirst() {
            guard let equals = segment.firstIndex(of: "=") else { continue }
            let key = segment[..<equals]
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            var value = segment[segment.index(after: equals)...]
                .trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
                value = String(value.dropFirst().dropLast())
                // Unescape \" and \\ (and any other escaped char).
                var unescaped = ""
                var iterator = value.makeIterator()
                while let character = iterator.next() {
                    if character == "\\", let next = iterator.next() {
                        unescaped.append(next)
                    } else {
                        unescaped.append(character)
                    }
                }
                value = unescaped
            }
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    /// Decodes an RFC 5987 ext-value: `charset'lang'percent-encoded`.
    /// Only UTF-8 (and its common spellings) is supported; anything
    /// else returns nil so the caller falls back to `filename=`.
    static func decodeRFC5987(_ value: String) -> String? {
        let parts = value.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let charset = parts[0].lowercased()
        guard charset == "utf-8" || charset == "utf8" else { return nil }
        let encoded = String(parts[2])
        return encoded.removingPercentEncoding
    }

    // MARK: Sanitization

    /// Makes a candidate name safe to create inside a directory.
    ///
    /// Rules:
    /// - path separators (`/`, `\`) and `:` become `-`
    /// - control characters (including NUL) are removed
    /// - bidi controls / isolates (U+202A-202E, U+2066-2069,
    ///   U+061C), zero-width and format characters
    ///   (U+200B-200F, U+2060, U+FEFF) are removed (Phase 23):
    ///   a name like `report<U+202E>fdp.exe` must not display
    ///   as `reportexe.pdf` in Finder or notifications
    /// - leading dots are stripped (no hidden files, no `.`/`..`)
    /// - trailing dots and spaces are stripped
    /// - Windows reserved device names (CON, PRN, AUX, NUL,
    ///   COM1-9, LPT1-9, with or without extension) get a `_` prefix
    /// - length is bounded to `maxUTF8Bytes` UTF-8 bytes, preserving
    ///   the extension when there is one
    /// - returns "" when nothing usable remains; callers substitute
    ///   `defaultName`
    public static func sanitize(_ candidate: String) -> String {
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(candidate.unicodeScalars.count)
        for scalar in candidate.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == ":" {
                scalars.append("-")
            } else if CharacterSet.controlCharacters.contains(scalar)
                || Self.isDisallowedFormatScalar(scalar) {
                continue
            } else {
                scalars.append(scalar)
            }
        }
        var name = String(String.UnicodeScalarView(scalars))

        // Strip leading dots (hidden files, "." and ".." traversal).
        while name.hasPrefix(".") {
            name.removeFirst()
        }
        // Phase 32: a name starting with a combining mark
        // has no base character to render on (shows as a
        // dotted-circle glyph and sorts oddly); strip
        // leading marks. Interior marks (Sinhala vowel
        // signs etc.) are untouched.
        while let first = name.unicodeScalars.first,
              first.properties.generalCategory
                  == .nonspacingMark
                  || first.properties.generalCategory
                      == .enclosingMark {
            name.unicodeScalars.removeFirst()
        }
        // Strip surrounding whitespace and trailing dots/spaces.
        name = name.trimmingCharacters(in: .whitespaces)
        while name.hasSuffix(".") || name.hasSuffix(" ") {
            name.removeLast()
        }
        // Leading dots may be exposed again after trimming spaces.
        while name.hasPrefix(".") {
            name.removeFirst()
        }
        if name.isEmpty {
            return ""
        }

        // Reserved device names (case-insensitive, extension ignored).
        let stem = name.split(separator: ".", maxSplits: 1).first.map(String.init) ?? name
        let reserved: Set<String> = [
            "con", "prn", "aux", "nul",
            "com0", "com1", "com2", "com3", "com4", "com5",
            "com6", "com7", "com8", "com9",
            "lpt0", "lpt1", "lpt2", "lpt3", "lpt4", "lpt5",
            "lpt6", "lpt7", "lpt8", "lpt9",
            // Phase 32: superscript spellings Windows
            // also treats as COM1-3 / LPT1-3.
            "com\u{00B9}", "com\u{00B2}", "com\u{00B3}",
            "lpt\u{00B9}", "lpt\u{00B2}", "lpt\u{00B3}",
        ]
        if reserved.contains(stem.lowercased()) {
            name = "_" + name
        }

        return truncate(name, maxUTF8Bytes: maxUTF8Bytes)
    }

    /// Truncates to at most `maxUTF8Bytes` UTF-8 bytes
    /// in decomposed form (Phase 34, L3) without
    /// splitting a grapheme cluster, preserving a
    /// short extension.
    static func truncate(_ name: String, maxUTF8Bytes: Int) -> String {
        if decomposedUTF8Count(name) <= maxUTF8Bytes {
            return name
        }
        // Preserve the extension when it is short and present.
        var stem = name
        var ext = ""
        if let dot = name.lastIndex(of: "."),
           dot != name.startIndex {
            let candidateExt = String(name[dot...]) // includes the dot
            if decomposedUTF8Count(candidateExt) <= 16 {
                stem = String(name[..<dot])
                ext = candidateExt
            }
        }
        let budget = max(
            1, maxUTF8Bytes - decomposedUTF8Count(ext)
        )
        var truncated = ""
        var used = 0
        for character in stem {
            let size = decomposedUTF8Count(String(character))
            if used + size > budget {
                break
            }
            truncated.append(character)
            used += size
        }
        // Avoid a trailing dot/space created by truncation.
        while truncated.hasSuffix(".") || truncated.hasSuffix(" ") {
            truncated.removeLast()
        }
        if truncated.isEmpty {
            truncated = "download"
        }
        return truncated + ext
    }

    /// Splits a sanitized name into stem and extension (extension
    /// includes the dot, or is empty). Used for collision suffixes:
    /// "file.zip" -> ("file", ".zip"), "archive.tar.gz" ->
    /// ("archive.tar", ".gz"), "README" -> ("README", "").
    public static func splitExtension(_ name: String) -> (stem: String, ext: String) {
        guard let dot = name.lastIndex(of: "."),
              dot != name.startIndex,
              name.index(after: dot) != name.endIndex
        else {
            return (name, "")
        }
        return (String(name[..<dot]), String(name[dot...]))
    }
}

extension FilenameSanitizer {
    /// Bidi/format scalars that can spoof how a filename
    /// renders without changing its bytes: embeddings and
    /// overrides (U+202A-202E), isolates (U+2066-2069),
    /// Arabic letter mark (U+061C), zero-width space /
    /// joiners / directional marks (U+200B-200F), word
    /// joiner (U+2060), and BOM/ZWNBSP (U+FEFF).
    static func isDisallowedFormatScalar(
        _ scalar: Unicode.Scalar
    ) -> Bool {
        switch scalar.value {
        case 0x061C, 0x200B...0x200F, 0x202A...0x202E,
             0x2060, 0x2066...0x2069, 0xFEFF,
             // Phase 32 additions: soft hyphen (invisible
             // break), Mongolian vowel separator,
             // deprecated format controls U+206A-206F,
             // interlinear annotation anchors
             // U+FFF9-FFFB, and tag characters
             // U+E0001 / U+E0020-E007F (invisible payload
             // carriers that render as nothing).
             0x00AD, 0x180E, 0x206A...0x206F,
             0xFFF9...0xFFFB, 0xE0001, 0xE0020...0xE007F:
            return true
        default:
            return false
        }
    }

    /// `sanitize` with the default-name fallback applied.
    /// Phase 23: every finalize path and the resumable
    /// engine's stored-name handling re-sanitize through
    /// here, so a record persisted by an older build (or
    /// tampered with in the database) cannot resurrect a
    /// bidi-spoofed or traversing final name.
    public static func sanitizedOrDefault(
        _ candidate: String
    ) -> String {
        let sanitized = sanitize(candidate)
        return sanitized.isEmpty ? defaultName : sanitized
    }
}

/// Phase 23: finalize move that can never overwrite or
/// follow an existing entry at the candidate path.
///
/// `FileManager.fileExists` is false for a dangling
/// symlink, and `moveItem` (rename) would silently replace
/// that symlink; a symlink swapped in between the check
/// and the move had the same problem. `link(2)` fails
/// with EEXIST for *any* existing entry, dangling symlink
/// included, so link-then-unlink-partial is an atomic
/// no-overwrite finalize on filesystems with hard links
/// (APFS/HFS+). Where hard links are unavailable (e.g.
/// exFAT), it falls back to an lstat check plus
/// `moveItem`; the residual race there is a same-user
/// local attacker, documented in NOTES-engine.md.
enum FinalizeMove {
    /// Phase 34 (H3): prepare the partial *before* it
    /// gains its final name — quarantine mark and
    /// final 0644 permissions applied through an
    /// `O_NOFOLLOW` descriptor pinning the exact inode
    /// that will be linked. Previously the candidate
    /// was linked first and marked/chmodded after by
    /// path: a window where the final name exposed an
    /// unquarantined file, and `setAttributes` by path
    /// follows a symlink swapped in during that window
    /// (chmodding someone else's file). Now the file
    /// is never visible under its final name without
    /// the mark already on the inode, and no path
    /// lookup is involved after the open.
    ///
    /// A non-regular partial (symlink planted at the
    /// partial path, FIFO, ...) is a hard failure:
    /// it is never linked into place. Mark/chmod
    /// failures stay best-effort (a volume without
    /// xattrs/POSIX permissions must not fail a
    /// verified download — the pre-Phase-34 policy);
    /// on such volumes the exposure window is
    /// unchanged, which is a property of the volume,
    /// not an ordering choice. Idempotent: collision
    /// retries re-prepare harmlessly. Trade-off: if
    /// every candidate collides and finalize throws,
    /// the hidden partial is left quarantined/0644 —
    /// it holds verified bytes and stays hidden, so
    /// this is preferable to the exposure window.
    static func preparePartialForFinalize(
        _ partialURL: URL
    ) throws {
        let descriptor = open(
            partialURL.path, O_RDONLY | O_NOFOLLOW
        )
        guard descriptor >= 0 else {
            throw DownloadError.filesystem(
                "could not open partial file "
                    + "\(partialURL.lastPathComponent) "
                    + "for finalize: "
                    + String(cString: strerror(errno))
            )
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG
        else {
            throw DownloadError.filesystem(
                "partial file "
                    + "\(partialURL.lastPathComponent) "
                    + "is not a regular file; refusing "
                    + "to finalize it"
            )
        }
        // Quarantine first, then widen permissions:
        // the inode must never be both world-readable
        // and unmarked, even under its hidden name.
        _ = Quarantine.apply(
            toFileDescriptor: descriptor
        )
        _ = fchmod(descriptor, mode_t(0o644))
    }

    /// True when anything exists at `url`, including a
    /// dangling symlink (lstat, never follows).
    static func existsIncludingDanglingSymlink(
        at url: URL
    ) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// Moves `partialURL` to `candidateURL` without
    /// overwriting. Returns false on collision (caller
    /// tries the next suffix); throws
    /// `DownloadError.filesystem` on other failures.
    /// The partial is quarantine-marked and chmodded
    /// before any name is created for it (H3), so
    /// callers' post-move `Quarantine.apply` is now
    /// belt-and-braces, not the only mark.
    static func moveWithoutOverwriting(
        partialURL: URL,
        candidateURL: URL
    ) throws -> Bool {
        try preparePartialForFinalize(partialURL)
        if link(partialURL.path, candidateURL.path) == 0 {
            // The candidate now names the verified,
            // already-quarantined bytes; drop the
            // partial name. A failed unlink only leaves
            // a hidden leftover, never wrong data.
            _ = unlink(partialURL.path)
            return true
        }
        let linkError = errno
        if linkError == EEXIST {
            return false
        }
        // Phase 34 (L3): hard links unavailable
        // (EPERM/EXDEV/ENOTSUP...). Before the racy
        // lstat+moveItem fallback, try an atomic
        // no-overwrite rename: renameatx_np with
        // RENAME_EXCL fails EEXIST if anything —
        // dangling symlink included — occupies the
        // candidate, closing the check-then-move
        // TOCTOU on filesystems that support it.
        if renameatx_np(
            AT_FDCWD, partialURL.path,
            AT_FDCWD, candidateURL.path,
            UInt32(RENAME_EXCL)
        ) == 0 {
            return true
        }
        let renameError = errno
        if renameError == EEXIST {
            return false
        }
        // Last resort (cross-volume, or a filesystem
        // supporting neither hard links nor
        // RENAME_EXCL): lstat + moveItem, still
        // refusing any existing entry we can see.
        // Residual race: an entry created between the
        // lstat and the rename is replaced by ours —
        // same-user local race, documented in
        // NOTES-B.md (Phase 34).
        if existsIncludingDanglingSymlink(at: candidateURL) {
            return false
        }
        do {
            try FileManager.default.moveItem(
                at: partialURL, to: candidateURL
            )
            return true
        } catch {
            if existsIncludingDanglingSymlink(
                at: candidateURL
            ) {
                return false
            }
            throw DownloadError.filesystem(
                "could not finalize download as "
                    + "\(candidateURL.lastPathComponent): "
                    + error.localizedDescription
            )
        }
    }
}
