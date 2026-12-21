import AppKit
import SwiftUI

// MARK: - Theme (Phase 16 UI remake)
//
// Flat teal/orange palette over native macOS semantic colors.
// No gradients. SF Pro via system fonts only. No SwiftUI macros
// anywhere in this file (Command Line Tools build): view state
// lives in AppModel published properties, bindings via $model.x.

enum Theme {
    // MARK: Brand colors (Phase 24 light-mode audit)
    //
    // The Phase 16 fixed RGB values were tuned on dark
    // backgrounds: as small text/pills on white, teal
    // #14B8A6 and orange #EA580C fall under ~3:1
    // contrast. Each brand color is now dynamic: a
    // darker step in light mode (readable as text on
    // white, white text still readable on it as a
    // filled button), the original value in dark mode
    // (no dark-mode change at all).

    /// Dynamic color: `light` in light appearance,
    /// `dark` in dark appearance (and high-contrast
    /// variants follow their base appearance).
    private static func dynamicNSColor(
        light: (r: Double, g: Double, b: Double),
        dark: (r: Double, g: Double, b: Double)
    ) -> NSColor {
        NSColor(
            name: nil,
            dynamicProvider: { appearance in
                let isDark = appearance.bestMatch(
                    from: [.darkAqua, .aqua]
                ) == .darkAqua
                let value = isDark ? dark : light
                return NSColor(
                    srgbRed: value.r / 255,
                    green: value.g / 255,
                    blue: value.b / 255,
                    alpha: 1
                )
            }
        )
    }

    private static func dynamic(
        light: (r: Double, g: Double, b: Double),
        dark: (r: Double, g: Double, b: Double)
    ) -> Color {
        Color(nsColor: dynamicNSColor(light: light, dark: dark))
    }

    /// Phase 31: NSColor form for the AppKit hover layer.
    static let primaryNSColor = dynamicNSColor(
        light: (15, 118, 110), dark: (13, 148, 136)
    )

    /// Primary teal: #0F766E light / #0D9488 dark.
    static let primary = dynamic(
        light: (15, 118, 110), dark: (13, 148, 136)
    )
    /// Secondary teal: #0D9488 light / #14B8A6 dark.
    static let secondary = dynamic(
        light: (13, 148, 136), dark: (20, 184, 166)
    )
    /// Accent orange: #C2410C light / #EA580C dark.
    static let accent = dynamic(
        light: (194, 65, 12), dark: (234, 88, 12)
    )
    /// Destructive red: #B91C1C light / #DC2626 dark.
    static let destructive = dynamic(
        light: (185, 28, 28), dark: (220, 38, 38)
    )

    // MARK: Semantic colors (adapt to light/dark automatically)

    static let windowBackground =
        Color(nsColor: .windowBackgroundColor)
    /// Card / control surface sitting on the window background.
    static let controlBackground =
        Color(nsColor: .controlBackgroundColor)
    static let separator = Color(nsColor: .separatorColor)
    static let label = Color(nsColor: .labelColor)
    static let secondaryLabel =
        Color(nsColor: .secondaryLabelColor)
    static let tertiaryLabel =
        Color(nsColor: .tertiaryLabelColor)

    // MARK: Corner radii

    static let cornerSmall: CGFloat = 6
    static let cornerMedium: CGFloat = 10
    static let cornerLarge: CGFloat = 14

    // MARK: Spacing (8pt rhythm, 4pt half-step)

    static let spaceXS: CGFloat = 4
    static let spaceSM: CGFloat = 8
    static let spaceMD: CGFloat = 12
    static let spaceLG: CGFloat = 16
    static let spaceXL: CGFloat = 24

    // MARK: Typography & state semantics (Phase 26)
    // Semantic text styles only (Dynamic Type friendly);
    // no fixed point sizes for text.
    static let rowTitle = Font.body.weight(.semibold)
    static let rowDetail = Font.caption
    static let chipLabel = Font.caption.weight(.medium)
    static let pillLabel = Font.caption.weight(.semibold)

    /// State colours are semantic, never the sole signal:
    /// every state also carries a text label (and pill dot).
    static let stateActive = primary
    static let statePaused = accent
    static let stateFailed = destructive
    static let stateDone = Color.green
    static let stateIdle = Color.secondary
}

// MARK: - File kind

/// File-type classification from a filename extension, used for
/// the tinted icon square on download rows.
enum FileKind {
    case pdf
    case document
    case spreadsheet
    case presentation
    case archive
    case image
    case video
    case audio
    case ebook
    case torrent
    case other

    init(filename: String) {
        self.init(
            fileExtension: (filename as NSString).pathExtension
        )
    }

    init(fileExtension: String) {
        switch fileExtension.lowercased() {
        case "pdf":
            self = .pdf
        case "doc", "docx", "odt", "rtf", "txt", "md",
             "pages":
            self = .document
        case "xls", "xlsx", "ods", "csv", "numbers":
            self = .spreadsheet
        case "ppt", "pptx", "odp", "key":
            self = .presentation
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z",
             "rar":
            self = .archive
        case "png", "jpg", "jpeg", "gif", "heic", "webp",
             "svg", "tiff", "bmp":
            self = .image
        case "mp4", "mov", "mkv", "avi", "webm", "m4v":
            self = .video
        case "mp3", "m4a", "aac", "flac", "wav", "ogg",
             "opus":
            self = .audio
        case "epub", "mobi", "azw", "azw3":
            self = .ebook
        case "torrent":
            self = .torrent
        default:
            self = .other
        }
    }

    var systemImage: String {
        switch self {
        case .pdf: return "doc.richtext.fill"
        case .document: return "doc.text.fill"
        case .spreadsheet: return "tablecells.fill"
        case .presentation: return "rectangle.stack.fill"
        case .archive: return "archivebox.fill"
        case .image: return "photo.fill"
        case .video: return "film.fill"
        case .audio: return "music.note"
        case .ebook: return "book.fill"
        case .torrent: return "network"
        case .other: return "doc.fill"
        }
    }

    var color: Color {
        switch self {
        case .pdf: return Theme.destructive
        case .document: return .blue
        case .spreadsheet: return .green
        case .presentation: return Theme.accent
        case .archive: return .purple
        case .image: return .pink
        case .video: return Theme.primary
        case .audio: return Theme.accent
        case .ebook: return .brown
        case .torrent: return .indigo
        case .other: return Theme.secondaryLabel
        }
    }
}

// MARK: - File icon

/// 36pt tinted rounded square holding an SF Symbol. `muted`
/// desaturates the tint for completed rows.
struct FileIconView: View {
    let systemImage: String
    let color: Color
    var muted = false
    var size: CGFloat = 36

    init(filename: String, muted: Bool = false) {
        let kind = FileKind(filename: filename)
        self.systemImage = kind.systemImage
        self.color = kind.color
        self.muted = muted
    }

    init(
        systemImage: String,
        color: Color,
        muted: Bool = false,
        size: CGFloat = 36
    ) {
        self.systemImage = systemImage
        self.color = color
        self.muted = muted
        self.size = size
    }

    var body: some View {
        Image(systemName: systemImage)
            .symbolRenderingMode(.hierarchical)
            .font(.system(size: size * 0.44, weight: .medium))
            .foregroundStyle(
                muted ? Theme.secondaryLabel : color
            )
            .frame(width: size, height: size)
            .background(
                (muted ? Theme.secondaryLabel : color)
                    .opacity(0.12),
                in: RoundedRectangle(
                    cornerRadius: Theme.cornerSmall + 2
                )
            )
            .overlay {
                RoundedRectangle(
                    cornerRadius: Theme.cornerSmall + 2
                )
                .strokeBorder(
                    (muted ? Theme.secondaryLabel : color)
                        .opacity(0.22),
                    lineWidth: 1
                )
            }
            .accessibilityHidden(true)
    }
}

// MARK: - State pill

/// Small capsule label for download/media/torrent state.
struct StatePill: View {
    let label: String
    let color: Color

    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(label)
                .font(Theme.pillLabel)
                .contentTransition(.opacity)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.14), in: Capsule())
        .overlay {
            Capsule().strokeBorder(
                color.opacity(0.28), lineWidth: 1
            )
        }
        .fixedSize()
        .animation(reduceMotion ? nil : Motion.snappy, value: label)
    }
}

// MARK: - Progress bar

/// Flat capsule progress bar. `fraction` nil = indeterminate:
/// a static partial fill (no pulsing animation — that would
/// need view state, and the State macro is unavailable in this build).
/// Determinate fill animates unless Reduce Motion is on.
struct ProgressBarView: View {
    let fraction: Double?
    var tint: Color = Theme.primary

    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion

    var body: some View {
        // Phase 31: scale transform instead of animated
        // frame width (layout + re-raster every frame).
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Theme.secondaryLabel.opacity(0.18))
            Capsule()
                .fill(tint.opacity(fraction == nil ? 0.45 : 1))
                .scaleEffect(
                    x: max(fillFraction, 0.001),
                    y: 1, anchor: .leading
                )
        }
        .frame(height: 6)
        .animation(
            reduceMotion
                ? nil
                : Motion.progress,
            value: fraction
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue(accessibilityValue)
    }

    private var fillFraction: CGFloat {
        guard let fraction else { return 0.3 }
        return CGFloat(min(max(fraction, 0), 1))
    }

    private var accessibilityValue: String {
        guard let fraction else { return "In progress" }
        return "\(Int((fraction * 100).rounded())) percent"
    }
}

// MARK: - Sheet header

/// Icon in a tinted rounded square + title + subtitle, for the
/// top of add/media/torrent/discover/settings sheets.
struct SheetHeader: View {
    let icon: String
    let title: String
    var subtitle: String?
    var tint: Color = Theme.primary

    var body: some View {
        HStack(spacing: Theme.spaceMD) {
            FileIconView(
                systemImage: icon,
                color: tint,
                size: 40
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.title3.weight(.semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }
}

// MARK: - Banner

/// Inline notice: icon + text on a tinted background with a
/// full border (never a one-sided accent bar).
struct BannerView: View {
    let icon: String
    let text: String
    var tint: Color = Theme.accent

    @Environment(\.accessibilityReduceTransparency)
    private var reduceTransparency

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.spaceSM) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(Theme.spaceMD)
        .background(
            reduceTransparency
                ? Theme.controlBackground
                : tint.opacity(0.10),
            in: RoundedRectangle(cornerRadius: Theme.cornerSmall + 2)
        )
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cornerSmall + 2)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        }
    }
}


// MARK: - Motion tokens (Phase 28)
//
// One vocabulary for all animation. Callers pass nil
// instead when Reduce Motion is on (existing pattern:
// `reduceMotion ? nil : Theme.Motion.row`).
enum Motion {
    /// Row insert/remove/reorder, pill changes.
    /// NOT hover: a spring chasing the pointer across
    /// rows lags and flickers (Phase 30).
    static let snappy = Animation.spring(
        response: 0.32, dampingFraction: 0.86
    )
    /// Hover tint/border/button fade. Near-instant:
    /// pointer feedback must track the pointer, and
    /// scroll-driven hover changes must not animate.
    static let hover = Animation.easeOut(duration: 0.08)
    /// Filter/search crossfade, banner slide.
    static let gentle = Animation.easeOut(duration: 0.22)
    /// Progress fill smoothing between polls.
    static let progress = Animation.easeInOut(duration: 0.35)
    /// Press feedback (fast in, springy out via style).
    static let press = Animation.easeOut(duration: 0.12)
    /// Completion checkmark pop.
    static let pop = Animation.spring(
        response: 0.38, dampingFraction: 0.55
    )
}

/// Press feedback for icon/borderless buttons: subtle
/// scale + fade while pressed. No state needed —
/// ButtonStyle configuration carries isPressed.
struct PressableButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(
                configuration.isPressed && !reduceMotion
                    ? 0.92 : 1
            )
            .opacity(configuration.isPressed ? 0.65 : 1)
            .animation(
                reduceMotion ? nil : Motion.press,
                value: configuration.isPressed
            )
    }
}
