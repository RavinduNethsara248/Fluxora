import Foundation

/// Recognizes links to media *pages* (YouTube watch pages,
/// Vimeo, TikTok, ...) that the regular downloader would
/// fetch as HTML. The app routes these to the Media sheet
/// (yt-dlp) instead. Direct file links are never routed,
/// even on a media host.
public enum MediaLinkDetector {
    /// Hosts whose pages are media pages, matched exactly or
    /// as a parent domain (www.youtube.com, m.youtube.com).
    static let mediaHosts: Set<String> = [
        "youtube.com", "youtu.be", "youtube-nocookie.com",
        "vimeo.com", "dailymotion.com", "dai.ly",
        "twitch.tv", "tiktok.com", "instagram.com",
        "facebook.com", "fb.watch", "x.com", "twitter.com",
        "soundcloud.com", "bandcamp.com", "reddit.com",
        "streamable.com", "bilibili.com",
    ]

    /// Extensions that mean "this URL is already a file":
    /// the regular downloader handles it correctly.
    static let directFileExtensions: Set<String> = [
        "mp4", "mkv", "webm", "mov", "avi", "mp3", "m4a",
        "flac", "wav", "ogg", "opus", "pdf", "zip", "tar",
        "gz", "xz", "7z", "rar", "dmg", "pkg", "iso",
        "epub", "jpg", "jpeg", "png", "gif", "webp",
        "srt", "vtt",
    ]

    public static func isMediaPage(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased()
        else { return false }
        let ext = url.pathExtension.lowercased()
        if directFileExtensions.contains(ext) { return false }
        return mediaHosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}
