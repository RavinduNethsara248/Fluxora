import AppKit
import FluxoraDiscover
import FluxoraEngine
import FluxoraMedia
import FluxoraOrganize
import FluxoraTorrent
import FluxoraStore
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Main window (Phase 16 UI remake)
//
// NavigationSplitView with filter sidebar, summary strip, and
// card rows in the flat teal/orange theme (see Theme.swift).
// Sheets, Format, and AppModel live elsewhere; the coordinator
// merges this file into ContentView.swift. No SwiftUI macros
// (Command Line Tools build): all view state is in AppModel
// published properties, bound via $model.x / explicit Binding.

/// Phase 34 (#12): display sanitization for untrusted
/// text (server filenames, yt-dlp/aria2 titles and
/// errors, magnet display names, Discover metadata).
/// Strips bidi/format scalars and control characters
/// (same set as FluxoraOrganize TextSanitizer) so a
/// crafted name cannot spoof its extension or the
/// surrounding UI. Whitespace is preserved (paths);
/// errors additionally collapse via notificationText.
enum DisplayText {
    static func clean(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x061C, 0x200B...0x200F,
                 0x202A...0x202E, 0x2060,
                 0x2066...0x2069, 0xFEFF:
                continue
            default:
                if CharacterSet.controlCharacters
                    .contains(scalar) {
                    out.append(" ")
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }

    /// Error text: cleaned, whitespace-collapsed,
    /// length-capped (tool errors can be huge).
    static func error(_ text: String) -> String {
        TextSanitizer.notificationText(
            text, maxLength: 500
        )
    }

    /// Host + path only for display: query/fragment
    /// (signed-URL tokens) and userinfo never show.
    /// Magnets show no parameters at all.
    static func redactedURL(_ value: String) -> String {
        if value.lowercased().hasPrefix("magnet:?") {
            return "magnet link"
        }
        guard let url = URL(string: value),
              let host = url.host, !host.isEmpty
        else { return clean(value) }
        var display = host
        if let port = url.port {
            display += ":\(port)"
        }
        if !url.path.isEmpty, url.path != "/" {
            display += url.path
        }
        return clean(display)
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .tint(Theme.primary)
        .onAppear {
            // Phase 27: let the app delegate / Window menu
            // reopen the main window after red-button close.
            let open = openWindow
            FluxoraAppDelegate.openMainWindow = {
                open(id: "main")
            }
        }
        .frame(minWidth: 760, minHeight: 460)
        .navigationTitle(model.sidebarFilter.label)
        .toolbar { toolbarContent }
        .sheet(isPresented: $model.showingAddSheet) {
            AddDownloadView(model: model)
        }
        .sheet(isPresented: $model.showingMediaSheet) {
            MediaDownloadView(model: model)
        }
        .sheet(
            isPresented: $model.showingTorrentSheet,
            onDismiss: { model.torrentSheetDismissed() }
        ) {
            TorrentDownloadView(model: model)
        }
        .sheet(
            isPresented: $model.showingDiscoverSheet,
            onDismiss: { model.discoverSheetDismissed() }
        ) {
            DiscoverView(model: model)
        }
        .sheet(isPresented: $model.showingSettings) {
            SettingsView(model: model)
        }
        .sheet(isPresented: $model.showingShortcuts) {
            ShortcutsView(model: model)
        }
        .sheet(isPresented: $model.showingDetail) {
            DownloadDetailView(model: model)
        }
        .sheet(isPresented: $model.showingAbout) {
            AboutView(model: model)
        }
        .sheet(
            isPresented: $model.showingWelcome,
            onDismiss: { model.finishWelcome() }
        ) {
            WelcomeView(model: model)
        }
        // Phase 24 fluxora:// confirmation. Dismissing
        // the sheet any way other than Confirm cancels
        // the request (confirm clears it first, so the
        // onDismiss cancel is then a no-op).
        .sheet(
            isPresented: $model.showingSchemeConfirm,
            onDismiss: { model.schemeSheetDismissed() }
        ) {
            SchemeConfirmView(model: model)
        }
        .onDrop(
            of: [.url, .text],
            isTargeted: $model.isDropTargeted
        ) { providers in
            model.handleDrop(providers: providers)
        }
        .overlay {
            if model.isDropTargeted {
                ZStack {
                    RoundedRectangle(
                        cornerRadius: Theme.cornerMedium
                    )
                    .fill(Theme.primary.opacity(0.06))
                    RoundedRectangle(
                        cornerRadius: Theme.cornerMedium
                    )
                    .strokeBorder(
                        Theme.primary, lineWidth: 3
                    )
                    Label(
                        "Drop to add download",
                        systemImage: "arrow.down.circle.fill"
                    )
                    .font(.headline)
                    .foregroundStyle(Theme.primary)
                    .padding(.horizontal, Theme.spaceMD)
                    .padding(.vertical, Theme.spaceSM)
                    .background(.bar, in: Capsule())
                }
                .padding(4)
                .allowsHitTesting(false)
                .transition(
                    .opacity.combined(
                        with: .scale(scale: 0.995)
                    )
                )
            }
        }
        .animation(
            reduceMotion ? nil : Motion.gentle,
            value: model.isDropTargeted
        )
        .alert(
            "Fluxora",
            isPresented: Binding(
                get: { model.alertMessage != nil },
                set: { if !$0 { model.alertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                model.alertMessage = nil
            }
        } message: {
            Text(DisplayText.error(model.alertMessage ?? ""))
        }
        // Phase 23: clipboard Add for an insecure http
        // executable asks first (banner already warned).
        .alert(
            "Insecure download link",
            isPresented:
                $model.showingClipboardInsecureConfirm
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Add Anyway") {
                model.confirmAddClipboardLink()
            }
        } message: {
            Text(
                "This is a plain http link to an "
                    + "executable-type file. Anyone on "
                    + "the network path could substitute "
                    + "a different file. Only continue if "
                    + "you trust the source — prefer the "
                    + "https version of the link if one "
                    + "exists."
            )
        }
        // BUG-03: sequential downloads cannot resume
        // from progress; warn before discarding.
        .confirmationDialog(
            "Pause and discard downloaded portion?",
            isPresented:
                $model.showingNonResumablePauseConfirm,
            titleVisibility: .visible
        ) {
            Button("Pause Anyway", role: .destructive) {
                model.confirmNonResumablePause()
            }
            Button("Keep Downloading", role: .cancel) {
                model.cancelNonResumablePause()
            }
        } message: {
            Text(
                "This server does not support safe resume, "
                    + "so pausing discards what has "
                    + "downloaded so far. Resume will "
                    + "restart from the beginning."
            )
        }
        .confirmationDialog(
            "Clear finished downloads?",
            isPresented:
                $model.showingClearCompletedConfirm,
            titleVisibility: .visible
        ) {
            Button(
                "Clear Completed", role: .destructive
            ) {
                model.clearCompleted()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Completed, failed and cancelled items "
                    + "are removed from the list. "
                    + "Downloaded files are kept."
            )
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        let counts = model.sidebarCounts
        return List(
            selection: Binding<SidebarFilter?>(
                get: { model.sidebarFilter },
                set: { model.sidebarFilter = $0 ?? .all }
            )
        ) {
            ForEach(
                [
                    SidebarFilter.all, .downloading,
                    .completed, .failed, .media, .torrents,
                ],
                id: \.self
            ) { filter in
                Label(
                    filter.label,
                    systemImage: filter.systemImage
                )
                .badge(counts[filter] ?? 0)
                .tag(filter)
                .accessibilityLabel(
                    "\(filter.label), "
                        + "\(counts[filter] ?? 0) items"
                )
            }
        }
        .listStyle(.sidebar)
        .animation(
            reduceMotion ? nil : Motion.snappy,
            value: model.sidebarFilter
        )
        .navigationSplitViewColumnWidth(
            min: 180, ideal: 200, max: 260
        )
    }

    // MARK: Detail

    private var detail: some View {
        VStack(spacing: 0) {
            summaryStrip
            if !model.toolVersionWarnings.isEmpty,
               !model.toolWarningDismissed {
                toolWarningBanner
                    .transition(
                        .move(edge: .top)
                            .combined(with: .opacity)
                    )
            }
            if let feedback = model.addedFeedback {
                HStack(spacing: Theme.spaceMD) {
                    Image(systemName: "checkmark.circle")
                        .foregroundStyle(Theme.primary)
                        .accessibilityHidden(true)
                    Text(DisplayText.clean(feedback))
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                    Button("Show") {
                        model.showAddedDownload()
                    }
                    .buttonStyle(.bordered)
                    Button("Dismiss") {
                        model.dismissAddedFeedback()
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal, Theme.spaceMD)
                .padding(.vertical, Theme.spaceSM)
                .background(
                    Theme.primary.opacity(0.10),
                    in: RoundedRectangle(
                        cornerRadius: Theme.cornerSmall + 2
                    )
                )
                .padding(.horizontal, Theme.spaceMD)
                .padding(.bottom, Theme.spaceSM)
                .transition(
                    .move(edge: .top)
                        .combined(with: .opacity)
                )
            }
            if model.clipboardLink != nil {
                clipboardBanner
                    .transition(
                        .move(edge: .top)
                            .combined(with: .opacity)
                    )
            }
            Divider()
            content
        }
        .animation(
            reduceMotion ? nil : Motion.gentle,
            value: model.clipboardLink
        )
        .animation(
            reduceMotion ? nil : Motion.gentle,
            value: model.toolWarningDismissed
        )
        .background(Theme.windowBackground)
        .searchable(
            text: $model.searchText,
            prompt: "Search downloads"
        )
    }

    private var summaryStrip: some View {
        HStack(spacing: Theme.spaceSM) {
            statChip(
                systemImage: "arrow.down.circle.fill",
                text: "\(model.activeCount) active",
                tint: Theme.primary
            )
            statChip(
                systemImage: "speedometer",
                text: Format.speed(
                    model.combinedSpeedBytesPerSecond
                ),
                tint: Theme.secondary
            )
            statChip(
                systemImage: "clock.fill",
                text: "\(model.queuedCount) queued",
                tint: Theme.accent
            )
            if model.scheduleCapActiveNow {
                statChip(
                    systemImage: "moon.fill",
                    text: "Cap \(model.scheduleCap.displayName)",
                    tint: Theme.accent
                )
            }
            Spacer()
        }
        .padding(.horizontal, Theme.spaceMD)
        .padding(.vertical, Theme.spaceSM)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Download summary")
    }

    /// Phase 24 stale-tool banner (launch probe).
    /// Advisory only: names the tool, the floor, and
    /// the brew upgrade command; Fluxora never updates
    /// tools itself. Dismissal lasts the session.
    private var toolWarningBanner: some View {
        HStack(spacing: Theme.spaceMD) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(model.toolVersionWarnings) {
                    warning in
                    Text(DisplayText.clean(warning.message))
                        .font(.callout)
                        .fixedSize(
                            horizontal: false,
                            vertical: true
                        )
                }
                Text(
                    "Update with: brew upgrade "
                        + model.toolVersionWarnings
                            .map(\.brewFormula)
                            .joined(separator: " ")
                )
                .font(.system(
                    .caption, design: .monospaced
                ))
                .textSelection(.enabled)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Dismiss") {
                model.toolWarningDismissed = true
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, Theme.spaceMD)
        .padding(.vertical, Theme.spaceSM)
        .background(
            Theme.accent.opacity(0.10),
            in: RoundedRectangle(
                cornerRadius: Theme.cornerSmall + 2
            )
        )
        .overlay {
            RoundedRectangle(
                cornerRadius: Theme.cornerSmall + 2
            )
            .strokeBorder(
                Theme.accent.opacity(0.35), lineWidth: 1
            )
        }
        .padding(.horizontal, Theme.spaceMD)
        .padding(.bottom, Theme.spaceSM)
    }

    private func statChip(
        systemImage: String,
        text: String,
        tint: Color
    ) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.caption)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .animation(
                    reduceMotion ? nil : Motion.snappy,
                    value: text
                )
        }
        .padding(.horizontal, Theme.spaceSM)
        .padding(.vertical, Theme.spaceXS)
        .background(
            Theme.controlBackground, in: Capsule()
        )
        .overlay {
            Capsule().strokeBorder(
                Theme.separator, lineWidth: 1
            )
        }
        .accessibilityElement(children: .combine)
    }

    /// Phase 20 clipboard offer, under the summary
    /// strip. Teal BannerView styling with actions:
    /// Add routes through AppModel.addClipboardLink()
    /// (media/torrent links still confirm in their
    /// sheets); Dismiss remembers the link. Phase 22:
    /// only host + path show — never the query, which
    /// routinely carries tokens.
    private var clipboardBanner: some View {
        HStack(spacing: Theme.spaceMD) {
            Image(systemName: "link")
                .foregroundStyle(Theme.primary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    "Link copied: "
                        + DisplayText.clean(
                            model.clipboardLinkHost
                        )
                )
                .font(.callout.weight(.medium))
                Text(DisplayText.clean(model.clipboardLinkDisplay))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if model
                    .clipboardLinkNeedsInsecureWarning {
                    Label(
                        "Insecure http link to an "
                            + "executable — Add will ask "
                            + "for confirmation.",
                        systemImage:
                            "exclamationmark.triangle"
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.accent)
                }
            }
            Spacer(minLength: 0)
            Button("Dismiss") {
                model.dismissClipboardLink()
            }
            .buttonStyle(.bordered)
            Button("Add") {
                model.addClipboardLink()
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.primary)
        }
        .padding(.horizontal, Theme.spaceMD)
        .padding(.vertical, Theme.spaceSM)
        .background(
            Theme.primary.opacity(0.10),
            in: RoundedRectangle(
                cornerRadius: Theme.cornerSmall + 2
            )
        )
        .overlay {
            RoundedRectangle(
                cornerRadius: Theme.cornerSmall + 2
            )
            .strokeBorder(
                Theme.primary.opacity(0.35), lineWidth: 1
            )
        }
        .padding(.horizontal, Theme.spaceMD)
        .padding(.bottom, Theme.spaceSM)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            "Link copied from "
                + DisplayText.clean(model.clipboardLinkHost)
        )
    }

    // MARK: Content (list / empty state)

    // Phase 34 (#14): filtered arrays are computed
    // once per body pass in `content` and passed
    // down; the old computed properties re-filtered
    // (and re-lowercased every title for search) on
    // each of ~10 accesses per pass.

    private var isSearching: Bool {
        !model.searchText.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty
    }

    /// Section headers only in All when more than one kind is
    /// present (same rule as the pre-remake list, now applied
    /// to the filtered collections).
    private func showSections(
        rows: [DownloadRow],
        media: [MediaJob],
        torrents: [TorrentJob]
    ) -> Bool {
        guard model.sidebarFilter == .all else { return false }
        let kinds = [
            !media.isEmpty,
            !torrents.isEmpty,
            !rows.isEmpty,
        ].filter { $0 }.count
        return kinds > 1
    }

    @ViewBuilder
    private var content: some View {
        let rows = model.filteredRows
        let media = model.filteredMediaJobs
        let torrents = model.filteredTorrentJobs
        if rows.isEmpty && media.isEmpty
            && torrents.isEmpty {
            emptyState
                .transition(.opacity)
                .animation(
                    reduceMotion ? nil : Motion.gentle,
                    value: model.sidebarFilter
                )
        } else {
            let sections = showSections(
                rows: rows, media: media,
                torrents: torrents
            )
            List {
                if !media.isEmpty {
                    if sections {
                        Section("Media") {
                            mediaRows(media)
                        }
                    } else {
                        mediaRows(media)
                    }
                }
                if !torrents.isEmpty {
                    if sections {
                        Section("Torrents") {
                            torrentRows(torrents)
                        }
                    } else {
                        torrentRows(torrents)
                    }
                }
                if !rows.isEmpty {
                    if sections {
                        Section("Downloads") {
                            downloadRows(rows)
                        }
                    } else {
                        downloadRows(rows)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.automatic)
            .contentMargins(.top, 4, for: .scrollContent)
            .contentMargins(.bottom, 8, for: .scrollContent)
            // Phase 25: rows ease in/out on filter
            // and state changes (subtle; honours
            // Reduce Motion).
            .animation(
                reduceMotion ? nil : Motion.snappy,
                value: rows.map(\.id)
            )
            .animation(
                reduceMotion ? nil : Motion.snappy,
                value: media.map(\.id)
            )
            .animation(
                reduceMotion ? nil : Motion.snappy,
                value: torrents.map(\.id)
            )
        }
    }

    private func mediaRows(
        _ jobs: [MediaJob]
    ) -> some View {
        ForEach(jobs) { job in
            MediaRowView(
                model: model, job: job,
                isCancelling: model.cancellingJobIDs
                    .contains(job.id)
            )
                .equatable()
                .transition(
                    .opacity.combined(
                        with: .move(edge: .top)
                    )
                )
                .cardListRow()
                // Phase 24 drag-out (completed only;
                // Phase 34: containment re-validated
                // in dragOutFile at drag time).
                .dragOutFile(
                    job.state == .completed
                        ? job.filePath.map {
                            URL(fileURLWithPath: $0)
                        }
                        : nil,
                    in: job.destinationDirectory
                )
        }
    }

    private func torrentRows(
        _ jobs: [TorrentJob]
    ) -> some View {
        ForEach(jobs) { job in
            TorrentRowView(
                model: model, job: job,
                isCancelling: model.cancellingJobIDs
                    .contains(job.id)
            )
                .equatable()
                .transition(
                    .opacity.combined(
                        with: .move(edge: .top)
                    )
                )
                .cardListRow()
                .dragOutFile(
                    job.state == .completed
                        ? job.filePath.map {
                            URL(fileURLWithPath: $0)
                        }
                        : nil,
                    in: job.destinationDirectory
                )
        }
    }

    private func downloadRows(
        _ rows: [DownloadRow]
    ) -> some View {
        ForEach(rows) { row in
            DownloadRowView(
                model: model, row: row,
                isBusy: model.busyRowIDs.contains(row.id)
            )
                .equatable()
                .transition(
                    .opacity.combined(
                        with: .move(edge: .top)
                    )
                )
                .cardListRow()
                .dragOutFile(
                    row.record.state == .completed
                        ? row.record.finalPath.map {
                            URL(fileURLWithPath: $0)
                        }
                        : nil,
                    in: URL(
                        fileURLWithPath: row.record
                            .destinationDirectory,
                        isDirectory: true
                    )
                )
        }
    }

    // MARK: Empty states

    @ViewBuilder
    private var emptyState: some View {
        if isSearching {
            emptyStateLayout(
                systemImage: "magnifyingglass",
                tint: Theme.primary,
                headline: "No Matches",
                hint: "No downloads match "
                    + "“\(DisplayText.clean(model.searchText))”."
            ) {
                Button("Clear Search") {
                    model.searchText = ""
                }
                .buttonStyle(.bordered)
            }
        } else {
            switch model.sidebarFilter {
            case .all:
                emptyStateLayout(
                    systemImage: "arrow.down.circle",
                    tint: Theme.primary,
                    headline: "No Downloads",
                    hint: "Add a download with the + button. "
                        + "Downloads are saved to the folder "
                        + "you choose and can be paused and "
                        + "resumed. You can also drag a "
                        + "download link onto this window, "
                        + "the film button for video/audio, "
                        + "or the network button for torrents."
                ) {
                    VStack(spacing: Theme.spaceSM) {
                        Button {
                            model.openAddSheet()
                        } label: {
                            Label(
                                "Add Download",
                                systemImage: "plus"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.primary)
                        Text(
                            "or drag a link onto this "
                                + "window · ⌘N"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            case .downloading:
                emptyStateLayout(
                    systemImage: "arrow.down.circle",
                    tint: Theme.primary,
                    headline: "Nothing Downloading",
                    hint: "Active downloads will appear here "
                        + "while they transfer."
                ) { EmptyView() }
            case .completed:
                emptyStateLayout(
                    systemImage: "checkmark.circle",
                    tint: .green,
                    headline: "No Completed Downloads",
                    hint: "Finished downloads will appear "
                        + "here."
                ) { EmptyView() }
            case .failed:
                emptyStateLayout(
                    systemImage: "exclamationmark.triangle",
                    tint: Theme.accent,
                    headline: "No Failed Downloads",
                    hint: "Downloads that fail will appear "
                        + "here, with a retry option."
                ) { EmptyView() }
            case .media:
                emptyStateLayout(
                    systemImage: "film",
                    tint: Theme.primary,
                    headline: "No Media Downloads",
                    hint: "Download video or audio from a "
                        + "link with yt-dlp."
                ) {
                    Button {
                        model.openMediaSheet()
                    } label: {
                        Label(
                            "Media Download",
                            systemImage: "film"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.primary)
                }
            case .torrents:
                emptyStateLayout(
                    systemImage: "network",
                    tint: .indigo,
                    headline: "No Torrent Downloads",
                    hint: "Download from a magnet link or "
                        + ".torrent file with aria2."
                ) {
                    Button {
                        model.openTorrentSheet()
                    } label: {
                        Label(
                            "Torrent Download",
                            systemImage: "network"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.primary)
                }
            }
        }
    }

    private func emptyStateLayout<Actions: View>(
        systemImage: String,
        tint: Color,
        headline: String,
        hint: String,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(spacing: Theme.spaceMD) {
            FileIconView(
                systemImage: systemImage,
                color: tint,
                size: 56
            )
            Text(headline)
                .font(.title3.weight(.semibold))
            Text(hint)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            actions()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Theme.spaceXL)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                model.openAddSheet()
            } label: {
                Label("Add", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.primary)
            .help("Add a download (⌘N)")
            .accessibilityLabel("Add Download")
            .accessibilityHint("Opens the add download sheet")

            Button {
                model.openMediaSheet()
            } label: {
                Label("Media Download", systemImage: "film")
            }
            .help("Download video or audio (yt-dlp)")
            .accessibilityLabel("Media Download")

            Button {
                model.openTorrentSheet()
            } label: {
                Label(
                    "Torrent Download",
                    systemImage: "network"
                )
            }
            .help("Download a torrent (magnet link or "
                + ".torrent file, via aria2)")
            .accessibilityLabel("Torrent Download")

            Button {
                model.openDiscoverSheet()
            } label: {
                Label(
                    "Discover",
                    systemImage: "magnifyingglass"
                )
            }
            .help("Search Internet Archive and Project "
                + "Gutenberg")
            .accessibilityLabel("Discover")
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                model.pauseAll()
            } label: {
                Label(
                    "Pause Downloads",
                    systemImage: "pause.circle"
                )
            }
            .help(model.pauseDownloadsHelp)
            .accessibilityLabel("Pause Downloads")
            .disabled(!model.canPauseDownloads)

            Button {
                model.resumeAll()
            } label: {
                Label(
                    "Resume Downloads",
                    systemImage: "play.circle"
                )
            }
            .help(model.resumeDownloadsHelp)
            .accessibilityLabel("Resume Downloads")
            .disabled(!model.canResumeDownloads)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                model.requestClearCompletedConfirm()
            } label: {
                Label(
                    "Clear Completed",
                    systemImage: "trash"
                )
            }
            .help("Remove finished downloads from the "
                + "list (files are kept)")
            .accessibilityLabel("Clear Completed")
            .disabled(!model.hasTerminalItems)

            Button {
                model.exportHistory()
            } label: {
                Label(
                    "Export History",
                    systemImage: "square.and.arrow.up"
                )
            }
            .help("Export download history as CSV")
            .accessibilityLabel("Export History")
            // Phase 34 (#15): nothing to export yet.
            .disabled(
                model.rows.isEmpty
                    && model.mediaJobs.isEmpty
                    && model.torrentJobs.isEmpty
            )

            Button {
                model.openShortcuts()
            } label: {
                Label(
                    "Keyboard Shortcuts",
                    systemImage: "keyboard"
                )
            }
            .help("Keyboard shortcuts (⌘/)")
            .accessibilityLabel("Keyboard Shortcuts")

            Button {
                model.openSettings()
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .help("Settings")
            .accessibilityLabel("Settings")
        }
    }
}

// MARK: - Card list row styling

private extension View {
    /// Plain-list card row: no separator, clear background,
    /// 4pt vertical / 12pt horizontal insets (8pt between
    /// cards, 12pt from the window edges).
    func cardListRow() -> some View {
        self
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(
                EdgeInsets(
                    top: 3, leading: 12,
                    bottom: 3, trailing: 12
                )
            )
    }

    /// Phase 24 drag-out: completed files can be
    /// dragged to Finder/other apps. Phase 34: the
    /// provider is built only when `fileURL` is
    /// non-nil, contained in the job's destination
    /// (re-validated here — regular finalPath was
    /// never checked, media/torrent paths were only
    /// checked when set), and still exists;
    /// otherwise no drag starts.
    @ViewBuilder
    func dragOutFile(
        _ fileURL: URL?, in directory: URL
    ) -> some View {
        if let fileURL,
           AppModel.containedToolPath(
               fileURL.path, in: directory
           ) != nil,
           FileManager.default.fileExists(
               atPath: fileURL.path
           ) {
            self.onDrag {
                NSItemProvider(
                    object: fileURL as NSURL
                )
            }
        } else {
            self
        }
    }

    /// Card surface shared by all three row kinds.
    /// Phase 31: hover lives in an AppKit tracking-area
    /// layer (HoverCardBackground) — zero SwiftUI publish,
    /// zero parent invalidation per pointer crossing.
    /// The old model.hoveredRowID publish re-evaluated the
    /// whole window (sidebar/summary/List/filtering) twice
    /// per crossing, ~20x/s scrolling under the pointer.
    func rowCard(
        reduceMotion: Bool = false
    ) -> some View {
        self
            .padding(Theme.spaceMD)
            .background {
                HoverCardBackground(reduceMotion: reduceMotion)
            }
    }
}

// MARK: - Hover card background (Phase 31, fixed Phase 33)
//
// Phase 33: scrolling under a stationary pointer left
// tint on many rows. Enter/exit pairing is unreliable
// when content moves: exits are lost, and recreating
// the tracking area in updateTrackingAreas swallowed
// them. Fix: a shared coordinator owns the single-
// hover invariant (weak registry + weak current), and
// scroll bounds-change notifications re-derive the one
// row under the pointer. Still zero SwiftUI publish.

@MainActor
final class HoverCoordinator {
    static let shared = HoverCoordinator()
    private weak var current: HoverCardNSView?
    private let registry =
        NSHashTable<HoverCardNSView>.weakObjects()
    private var scrollTokens: [ObjectIdentifier: NSObjectProtocol] = [:]
    private var scrollViews: [ObjectIdentifier: WeakScrollView] = [:]
    private var recheckScheduled = false
    private var windowTokens: [NSObjectProtocol] = []

    private final class WeakScrollView {
        weak var view: NSScrollView?
        init(_ view: NSScrollView) { self.view = view }
    }

    private init() {
        let center = NotificationCenter.default
        windowTokens.append(center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clear() }
        })
        windowTokens.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.clear() }
        })
        windowTokens.append(center.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recheck(animated: false)
            }
        })
    }

    func register(_ view: HoverCardNSView) {
        registry.add(view)
        if let scroll = view.cachedScrollView
            ?? view.enclosingScrollView {
            view.cachedScrollView = scroll
            observe(scroll)
        }
        scheduleRecheck()
    }

    func unregister(_ view: HoverCardNSView) {
        registry.remove(view)
        if current === view { current = nil }
        view.applyHover(false, animated: false, force: true)
    }

    func claim(_ view: HoverCardNSView) {
        guard current !== view else {
            view.applyHover(true, animated: true)
            return
        }
        current?.applyHover(false, animated: true)
        current = view
        view.applyHover(true, animated: true)
    }

    func release(_ view: HoverCardNSView) {
        guard current === view else {
            view.applyHover(false, animated: false)
            return
        }
        current = nil
        view.applyHover(false, animated: true)
    }

    func clear() {
        current?.applyHover(false, animated: false)
        current = nil
        // Phase 34 (#14): one registry snapshot.
        for view in registry.allObjects {
            view.applyHover(false, animated: false)
        }
    }

    func scheduleRecheck() {
        guard !recheckScheduled else { return }
        recheckScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recheckScheduled = false
                self.recheck(animated: false)
            }
        }
    }

    func recheck(animated: Bool) {
        pruneScrollObservers()
        guard NSApp.isActive, let key = NSApp.keyWindow else {
            clear(); return
        }
        let point = key.mouseLocationOutsideOfEventStream
        // Phase 34 (#14): snapshot the registry once
        // (was allObjects x2 per scroll tick) and use
        // each view's cached scroll view instead of
        // walking the hierarchy per view per tick.
        // observe() is a dictionary hit after the
        // first call per scroll view.
        let snapshot = registry.allObjects
        var owner: HoverCardNSView?
        for view in snapshot
        where view.window === key && !view.isHidden {
            if let scroll = view.cachedScrollView
                ?? view.enclosingScrollView {
                if view.cachedScrollView !== scroll {
                    view.cachedScrollView = scroll
                }
                observe(scroll)
            }
            let local = view.convert(point, from: nil)
            if view.visibleRect.contains(local) {
                owner = view
                break
            }
        }
        for view in snapshot where view !== owner {
            view.applyHover(false, animated: animated)
        }
        current = owner
        owner?.applyHover(true, animated: animated)
    }

    private func observe(_ scroll: NSScrollView) {
        let id = ObjectIdentifier(scroll)
        guard scrollTokens[id] == nil else { return }
        scroll.contentView.postsBoundsChangedNotifications = true
        scrollViews[id] = WeakScrollView(scroll)
        scrollTokens[id] = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scroll.contentView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recheck(animated: false)
            }
        }
    }

    private func pruneScrollObservers() {
        for (id, box) in scrollViews where box.view == nil {
            if let token = scrollTokens[id] {
                NotificationCenter.default.removeObserver(token)
            }
            scrollTokens[id] = nil
            scrollViews[id] = nil
        }
    }
}

final class HoverCardNSView: NSView {
    private var tracking: NSTrackingArea?
    /// Phase 34 (#14): cached enclosing scroll view
    /// (weak; refreshed in viewDidMoveToWindow and
    /// by the coordinator when it changes).
    weak var cachedScrollView: NSScrollView?
    private(set) var isHovered = false
    var reduceMotion = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Theme.cornerMedium
        layer?.borderWidth = 1
        setAccessibilityElement(false)
        installTrackingArea()
        apply(animated: false)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func installTrackingArea() {
        guard tracking == nil else { return }
        // Created once: .inVisibleRect auto-updates with
        // clipping. Recreating it on every visible-rect
        // change (Phase 31) swallowed mouseExited.
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited,
                      .activeInKeyWindow, .inVisibleRect,
                      .enabledDuringMouseDrag],
            owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        // Verify geometry: a stale entered event can be
        // delivered after the row scrolled away.
        let local = convert(event.locationInWindow, from: nil)
        if visibleRect.contains(local) {
            HoverCoordinator.shared.claim(self)
        } else {
            HoverCoordinator.shared.scheduleRecheck()
        }
    }
    override func mouseExited(with event: NSEvent) {
        HoverCoordinator.shared.release(self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        apply(animated: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            cachedScrollView = nil
            HoverCoordinator.shared.unregister(self)
        } else {
            cachedScrollView = enclosingScrollView
            installTrackingArea()
            HoverCoordinator.shared.register(self)
        }
    }

    override func layout() {
        super.layout()
        // Cell-reuse frame jumps: coalesced async recheck
        // once sibling geometry is final.
        if window != nil {
            HoverCoordinator.shared.scheduleRecheck()
        }
    }

    func teardown() {
        HoverCoordinator.shared.unregister(self)
        if let tracking { removeTrackingArea(tracking) }
        tracking = nil
    }

    func applyHover(
        _ value: Bool, animated: Bool, force: Bool = false
    ) {
        guard force || value != isHovered else { return }
        isHovered = value
        apply(animated: animated && !reduceMotion)
    }

    private func apply(animated: Bool) {
        guard let layer else { return }
        let bg = isHovered
            ? Theme.primaryNSColor.withAlphaComponent(0.04)
            : NSColor.controlBackgroundColor
        let border = isHovered
            ? Theme.primaryNSColor.withAlphaComponent(0.35)
            : NSColor.separatorColor
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.08 : 0)
        if !animated {
            CATransaction.setDisableActions(true)
        }
        CATransaction.setAnimationTimingFunction(
            CAMediaTimingFunction(name: .easeOut))
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer.backgroundColor = bg.cgColor
            layer.borderColor = border.cgColor
        }
        CATransaction.commit()
    }
}

struct HoverCardBackground: NSViewRepresentable {
    let reduceMotion: Bool
    func makeNSView(context: Context) -> HoverCardNSView {
        let view = HoverCardNSView()
        view.reduceMotion = reduceMotion
        return view
    }
    func updateNSView(
        _ view: HoverCardNSView, context: Context
    ) {
        view.reduceMotion = reduceMotion
        HoverCoordinator.shared.scheduleRecheck()
    }
    static func dismantleNSView(
        _ view: HoverCardNSView, coordinator: ()
    ) { view.teardown() }
}

// MARK: - Download row

private struct DownloadRowView: View, Equatable {
    // Phase 29: plain reference, NOT @ObservedObject.
    // Observing the whole model re-rendered every row
    // on every 500 ms poll and every hover change.
    // Parent passes value inputs; .equatable() skips
    // unchanged rows. Actions still call the model.
    let model: AppModel
    let row: DownloadRow
    var isBusy = false

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.isBusy == b.isBusy &&
        a.row.id == b.row.id
            && a.row.record.state == b.row.record.state
            && a.row.record.filename
                == b.row.record.filename
            && a.row.downloadedBytes
                == b.row.downloadedBytes
            && a.row.record.totalBytes
                == b.row.record.totalBytes
            && a.row.record.errorDescription
                == b.row.record.errorDescription
            && a.row.record.priority
                == b.row.record.priority
            && a.row.record.finalPath
                == b.row.record.finalPath
            && a.row.record.destinationDirectory
                == b.row.record.destinationDirectory
            && a.row.record.queueEligibleAt
                == b.row.record.queueEligibleAt
            && a.row.record.nextRetryAt
                == b.row.record.nextRetryAt
            && a.row.record.retryCount
                == b.row.record.retryCount
            && a.row.record.url == b.row.record.url
            && a.row.record.finalURL
                == b.row.record.finalURL
            && a.row.record.segmentsUsed
                == b.row.record.segmentsUsed
            && a.row.isScheduleDue
                == b.row.isScheduleDue
            && a.row.isConnecting == b.row.isConnecting
            && speedBucket(a.row.speedBytesPerSecond)
                == speedBucket(b.row.speedBytesPerSecond)
            && etaBucket(a.row.etaSeconds)
                == etaBucket(b.row.etaSeconds)
    }

    private static func speedBucket(
        _ speed: Double?
    ) -> Int64 {
        guard let speed else { return -1 }
        return Int64(speed / 1024)
    }

    private static func etaBucket(
        _ eta: Double?
    ) -> Int64 {
        guard let eta else { return -1 }
        return Int64(eta)
    }

    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion

    private var record: DownloadRecord { row.record }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.spaceMD) {
            FileIconView(
                filename: record.filename,
                muted: record.state == .completed
                    || record.state == .cancelled
            )
            .overlay(alignment: .bottomTrailing) {
                if record.state == .completed {
                    Image(
                        systemName:
                            "checkmark.circle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.green)
                    .background(
                        Circle().fill(
                            Theme.controlBackground
                        )
                    )
                    .offset(x: 4, y: 4)
                    .transition(
                        .scale(scale: 0.4)
                            .combined(with: .opacity)
                    )
                    .accessibilityHidden(true)
                }
            }
            .animation(
                reduceMotion ? nil : Motion.pop,
                value: record.state
            )
            VStack(alignment: .leading, spacing: 6) {
                HStack(
                    alignment: .firstTextBaseline,
                    spacing: Theme.spaceSM
                ) {
                    Text(DisplayText.clean(record.filename))
                        .font(Theme.rowTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    StateBadge(
                        state: record.state,
                        isConnecting: row.isConnecting
                    )
                    if record.priority != 0 {
                        Text("Priority \(record.priority)")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    actionButtons
                        .opacity(0.8)
                }

                progressSection

                Text(detailLine)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let error = record.errorDescription,
                   record.state == .failed
                    || record.state == .paused {
                    HStack(
                        alignment: .firstTextBaseline,
                        spacing: Theme.spaceSM
                    ) {
                        Text(DisplayText.error(error))
                            .font(.caption)
                            .foregroundStyle(
                                record.state == .failed
                                    ? Theme.destructive
                                    : Color.secondary
                            )
                            .lineLimit(2)
                        Spacer()
                        if record.state == .failed {
                            Button("Retry") { retry() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .tint(Theme.primary)
                                .help("Retry this download")
                                .accessibilityLabel(
                                    "Retry "
                                        + DisplayText.clean(
                                            record.filename
                                        )
                                )
                        }
                    }
                }
            }
        }
        .rowCard(
            reduceMotion: reduceMotion
        )
        // Phase 34 (#11): context menu honours the
        // same in-flight disable as the buttons.
        .contextMenu {
            contextMenuItems.disabled(isBusy)
        }
        // Phase 25: one VoiceOver stop per row,
        // action buttons remain reachable inside.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            DisplayText.clean(record.filename)
                + ", " + record.state.rawValue
        )
    }

    private func retry() {
        // categorize: false — destinationDirectory is
        // already the categorized folder; re-applying
        // made Documents/Documents (Phase 32).
        // BUG-02: RetryRequest preserves the expected
        // SHA-256 (and segment count) from the record.
        let request = RetryRequest(record: record)
        model.add(
            urlString: request.urlString,
            destinationDirectory: request.destinationDirectory,
            priority: request.priority,
            segments: request.segments,
            categorize: false,
            expectedSHA256: request.expectedSHA256
        )
    }

    @ViewBuilder
    private var progressSection: some View {
        switch record.state {
        case .downloading, .verifying, .paused, .queued:
            if let fraction = row.fractionComplete {
                ProgressBarView(fraction: fraction)
            } else if record.state == .downloading
                || record.state == .verifying {
                ProgressBarView(fraction: nil)
            }
        case .completed, .failed, .cancelled:
            EmptyView()
        }
    }

    private var detailLine: String {
        var parts: [String] = []
        switch record.state {
        case .completed:
            if let total = record.totalBytes {
                parts.append(Format.bytes(total))
            }
            parts.append(
                "Saved to "
                    + DisplayText.clean(
                        record.destinationDirectory
                    )
            )
        case .downloading, .verifying, .paused:
            if let total = record.totalBytes {
                let percent = row.fractionComplete.map {
                    Int(($0 * 100).rounded())
                }
                var text = "\(Format.bytes(row.downloadedBytes))"
                    + " of \(Format.bytes(total))"
                if let percent {
                    text += " (\(percent)%)"
                }
                parts.append(text)
            } else {
                parts.append(
                    "\(Format.bytes(row.downloadedBytes)) downloaded"
                )
            }
            if record.state == .downloading,
               let speed = row.speedBytesPerSecond {
                var text = Format.speed(speed)
                if let eta = row.etaSeconds,
                   Format.eta(eta) != "—" {
                    text += "  ·  ~\(Format.eta(eta)) left"
                }
                parts.append(text)
            }
        case .queued:
            if let eligible = record.queueEligibleAt,
               eligible > Date() {
                if record.nextRetryAt != nil,
                   record.retryCount > 0 {
                    parts.append(
                        "Retry \(record.retryCount) at "
                            + Format.time(eligible)
                    )
                } else {
                    parts.append(
                        "Scheduled for \(Format.time(eligible))"
                    )
                }
            } else if row.isConnecting {
                parts.append("Connecting to server…")
            } else {
                parts.append("Waiting to start")
            }
            if let total = record.totalBytes {
                parts.append(Format.bytes(total))
            }
        case .failed, .cancelled:
            // Phase 34 (#12): host+path only —
            // the query routinely carries tokens.
            parts.append(
                DisplayText.redactedURL(record.url)
            )
        }
        return parts.joined(separator: "  ·  ")
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: Theme.spaceXS) {
            iconButton("info.circle", help: "Details") {
                model.openDetail(row: row)
            }
            switch record.state {
            case .downloading, .verifying, .queued:
                iconButton("pause.fill", help: "Pause") {
                    model.pause(id: record.id)
                }
                iconButton("xmark", help: "Cancel") {
                    model.cancel(id: record.id)
                }
            case .paused:
                iconButton("play.fill", help: "Resume") {
                    model.resume(id: record.id)
                }
                iconButton("xmark", help: "Cancel") {
                    model.cancel(id: record.id)
                }
            case .completed:
                iconButton("arrow.up.forward.app", help: "Open") {
                    model.openFile(record)
                }
                iconButton("folder", help: "Reveal in Finder") {
                    model.revealInFinder(record)
                }
                iconButton("trash", help: "Remove from list") {
                    model.remove(id: record.id)
                }
            case .failed, .cancelled:
                iconButton(
                    "arrow.clockwise", help: "Retry"
                ) { retry() }
                iconButton("trash", help: "Remove from list") {
                    model.remove(id: record.id)
                }
            }
        }
        .disabled(isBusy)
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        Button("Details…") {
            model.openDetail(row: row)
        }
        Divider()
        switch record.state {
        case .downloading, .verifying, .queued:
            Button("Pause") { model.pause(id: record.id) }
            Button("Cancel", role: .destructive) {
                model.cancel(id: record.id)
            }
        case .paused:
            Button("Resume") { model.resume(id: record.id) }
            Button("Cancel", role: .destructive) {
                model.cancel(id: record.id)
            }
        case .completed:
            Button("Open") { model.openFile(record) }
            Button("Reveal in Finder") {
                model.revealInFinder(record)
            }
            Divider()
            Button("Remove from List", role: .destructive) {
                model.remove(id: record.id)
            }
        case .failed:
            Button("Retry") { retry() }
            Divider()
            Button("Remove from List", role: .destructive) {
                model.remove(id: record.id)
            }
        case .cancelled:
            Button("Retry") { retry() }
            Divider()
            Button("Remove from List", role: .destructive) {
                model.remove(id: record.id)
            }
        }
    }

    private func iconButton(
        _ systemImage: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .help(help)
        // VoiceOver: name the file, not just "Pause".
        .accessibilityLabel(
            help + " "
                + DisplayText.clean(record.filename)
        )
        // Phase 34 (#15): no cursor manipulation.
        // Per-button set()/onDisappear fought each
        // other (exit of one button stomped enter of
        // the next; disappearing rows reset the
        // cursor under other controls), and native
        // macOS buttons keep the arrow cursor.
    }
}

// MARK: - State badge

private struct StateBadge: View {
    let state: StoredDownloadState
    var isConnecting = false

    var body: some View {
        StatePill(label: label, color: color)
    }

    private var label: String {
        if isConnecting { return "Connecting…" }
        switch state {
        case .queued: return "Queued"
        case .downloading: return "Downloading"
        case .paused: return "Paused"
        case .verifying: return "Verifying"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    private var color: Color {
        if isConnecting { return Theme.primary }
        switch state {
        case .queued: return Theme.stateIdle
        case .downloading, .verifying: return Theme.stateActive
        case .paused: return Theme.statePaused
        case .completed: return Theme.stateDone
        case .failed: return Theme.stateFailed
        case .cancelled: return Theme.stateIdle
        }
    }
}

// MARK: - Media row

private struct MediaRowView: View, Equatable {
    // Phase 29: see DownloadRowView — plain model
    // reference + value inputs + .equatable().
    let model: AppModel
    let job: MediaJob
    var isCancelling = false

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.isCancelling == b.isCancelling
            && a.job.id == b.job.id
            && a.job.state == b.job.state
            && a.job.title == b.job.title
            && a.job.percent == b.job.percent
            && a.job.statusText == b.job.statusText
            && a.job.filePath == b.job.filePath
            && a.job.errorMessage
                == b.job.errorMessage
            && a.job.speedText == b.job.speedText
            && a.job.etaText == b.job.etaText
            && a.job.sizeText == b.job.sizeText
            && a.job.destinationDirectory
                == b.job.destinationDirectory
            && a.job.urlString == b.job.urlString
            && a.job.playlist == b.job.playlist
    }

    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion


    var body: some View {
        HStack(alignment: .top, spacing: Theme.spaceMD) {
            // Phase 24 icon refinement: playlists,
            // audio variants, and (once the output
            // name is known) the real file kind.
            FileIconView(
                systemImage: mediaIconName,
                color: mediaIconColor,
                muted: job.state == .completed
                    || job.state == .cancelled
            )
            VStack(alignment: .leading, spacing: 6) {
                HStack(
                    alignment: .firstTextBaseline,
                    spacing: Theme.spaceSM
                ) {
                    Text(DisplayText.clean(job.title))
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    StatePill(
                        label: badgeLabel, color: badgeColor
                    )
                    Spacer()
                    actionButtons
                        .opacity(0.8)
                }

                if job.isRunning {
                    if let percent = job.percent {
                        ProgressBarView(
                            fraction: percent / 100
                        )
                    } else {
                        ProgressBarView(fraction: nil)
                    }
                }

                Text(detailLine)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let error = job.errorMessage,
                   job.state == .failed {
                    Text(DisplayText.error(error))
                        .font(.caption)
                        .foregroundStyle(Theme.destructive)
                        .lineLimit(2)
                }
            }
        }
        .rowCard(
            reduceMotion: reduceMotion
        )
        .contextMenu {
            contextMenuItems.disabled(isCancelling)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            DisplayText.clean(job.title)
                + ", " + badgeLabel
        )
    }

    private var mediaIconName: String {
        if job.playlist {
            return "rectangle.stack.fill"
        }
        // Known output filename: show its real kind
        // (mp4/m4a/mp3/…) instead of a generic film.
        let ext = (job.title as NSString).pathExtension
        if !ext.isEmpty {
            let kind = FileKind(fileExtension: ext)
            if kind == .video || kind == .audio {
                return kind.systemImage
            }
        }
        switch job.format {
        case .audioMP3: return "music.note"
        case .audioM4A: return "waveform"
        case .bestVideo: return "play.rectangle.fill"
        default: return "film.fill"
        }
    }

    private var mediaIconColor: Color {
        job.format.isAudio ? Theme.accent : Theme.primary
    }

    private var badgeLabel: String {
        switch job.state {
        case .running:
            return job.statusText.map(
                DisplayText.clean
            ) ?? "Downloading"
        case .interrupted: return "Interrupted"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    private var badgeColor: Color {
        switch job.state {
        case .running: return Theme.primary
        case .interrupted: return Theme.accent
        case .completed: return .green
        case .failed: return Theme.destructive
        case .cancelled: return .secondary
        }
    }

    private var detailLine: String {
        var parts: [String] = [job.format.displayName]
        if job.state == .interrupted {
            parts.append(
                "Interrupted — Resume to continue"
            )
        }
        if job.isRunning {
            if let percent = job.percent {
                parts.append(
                    String(format: "%.1f%%", percent)
                )
            }
            if let size = job.sizeText {
                parts.append(size)
            }
            if let speed = job.speedText {
                parts.append(speed)
            }
            if let eta = job.etaText {
                parts.append("ETA \(eta)")
            }
        } else if job.state == .completed {
            parts.append(
                "Saved to "
                    + DisplayText.clean(
                        job.destinationDirectory.path
                    )
            )
        } else {
            // Phase 34 (#12): never the raw URL
            // (query tokens) in the row.
            parts.append(
                DisplayText.redactedURL(job.urlString)
            )
        }
        return parts.joined(separator: "  ·  ")
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: Theme.spaceXS) {
            if job.isRunning {
                iconButton(
                    "xmark",
                    help: isCancelling
                        ? "Cancelling…" : "Cancel"
                ) {
                    model.cancelMedia(id: job.id)
                }
                .disabled(isCancelling)
            } else {
                if job.state == .interrupted
                    || job.state == .failed
                    || job.state == .cancelled {
                    iconButton(
                        job.state == .interrupted
                            ? "play.fill" : "arrow.clockwise",
                        help: job.state == .interrupted
                            ? "Resume" : "Retry"
                    ) {
                        model.resumeMedia(id: job.id)
                    }
                }
                if job.state == .completed {
                    // Phase 23: Open only when a contained
                    // file path survived validation;
                    // Reveal always offers the folder.
                    if job.filePath != nil {
                        iconButton(
                            "arrow.up.forward.app",
                            help: "Open"
                        ) { model.openMedia(job) }
                    }
                    iconButton(
                        "folder", help: "Reveal in Finder"
                    ) { model.revealMedia(job) }
                }
                iconButton("trash", help: "Remove from list") {
                    model.removeMedia(id: job.id)
                }
            }
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        if job.isRunning {
            Button("Cancel", role: .destructive) {
                model.cancelMedia(id: job.id)
            }
            .disabled(isCancelling)
        } else {
            if job.state == .interrupted
                || job.state == .failed
                || job.state == .cancelled {
                Button(
                    job.state == .interrupted
                        ? "Resume" : "Retry"
                ) {
                    model.resumeMedia(id: job.id)
                }
                Divider()
            }
            if job.state == .completed {
                if job.filePath != nil {
                    Button("Open") {
                        model.openMedia(job)
                    }
                }
                Button("Reveal in Finder") {
                    model.revealMedia(job)
                }
                Divider()
            }
            Button("Remove from List", role: .destructive) {
                model.removeMedia(id: job.id)
            }
        }
    }

    private func iconButton(
        _ systemImage: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .help(help)
        .accessibilityLabel(
            help + " " + DisplayText.clean(job.title)
        )
        // Phase 34 (#15): see DownloadRowView —
        // no per-button cursor manipulation.
    }
}

// MARK: - Torrent row

private struct TorrentRowView: View, Equatable {
    // Phase 29: see DownloadRowView — plain model
    // reference + value inputs + .equatable().
    let model: AppModel
    let job: TorrentJob
    var isCancelling = false

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.isCancelling == b.isCancelling
            && a.job.id == b.job.id
            && a.job.state == b.job.state
            && a.job.title == b.job.title
            && a.job.percent == b.job.percent
            && a.job.statusText == b.job.statusText
            && a.job.filePath == b.job.filePath
            && a.job.errorMessage
                == b.job.errorMessage
            && a.job.downloadedText
                == b.job.downloadedText
            && a.job.totalText == b.job.totalText
            && a.job.peers == b.job.peers
            && a.job.seeds == b.job.seeds
            && a.job.downloadSpeedText
                == b.job.downloadSpeedText
            && a.job.uploadSpeedText
                == b.job.uploadSpeedText
            && a.job.etaText == b.job.etaText
            && a.job.seedMinutes == b.job.seedMinutes
            && a.job.destinationDirectory
                == b.job.destinationDirectory
            && a.job.selectedFileIndices
                == b.job.selectedFileIndices
    }

    private var isSeeding: Bool {
        job.isRunning && job.seedMinutes > 0
            && job.statusText == "Seeding…"
    }

    @Environment(\.accessibilityReduceMotion)
    private var reduceMotion


    var body: some View {
        HStack(alignment: .top, spacing: Theme.spaceMD) {
            FileIconView(
                systemImage: "network",
                color: .indigo,
                muted: job.state == .completed
                    || job.state == .cancelled
            )
            VStack(alignment: .leading, spacing: 6) {
                HStack(
                    alignment: .firstTextBaseline,
                    spacing: Theme.spaceSM
                ) {
                    Text(DisplayText.clean(job.title))
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    StatePill(
                        label: badgeLabel, color: badgeColor
                    )
                    Spacer()
                    actionButtons
                        .opacity(0.8)
                }

                if job.isRunning {
                    if let percent = job.percent {
                        ProgressBarView(
                            fraction: percent / 100
                        )
                    } else {
                        ProgressBarView(fraction: nil)
                    }
                }

                Text(detailLine)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let error = job.errorMessage,
                   job.state == .failed {
                    Text(DisplayText.error(error))
                        .font(.caption)
                        .foregroundStyle(Theme.destructive)
                        .lineLimit(2)
                }
            }
        }
        .rowCard(
            reduceMotion: reduceMotion
        )
        .contextMenu {
            contextMenuItems.disabled(isCancelling)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            DisplayText.clean(job.title)
                + ", " + badgeLabel
        )
    }

    private var badgeLabel: String {
        switch job.state {
        case .running:
            return job.statusText.map(
                DisplayText.clean
            ) ?? "Downloading"
        case .interrupted: return "Interrupted"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    private var badgeColor: Color {
        switch job.state {
        case .running: return Theme.primary
        case .interrupted: return Theme.accent
        case .completed: return .green
        case .failed: return Theme.destructive
        case .cancelled: return .secondary
        }
    }

    private var detailLine: String {
        var parts: [String] = []
        if job.isRunning {
            if let downloaded = job.downloadedText,
               let total = job.totalText {
                var text = "\(downloaded) of \(total)"
                if let percent = job.percent {
                    text += String(
                        format: " (%.0f%%)", percent
                    )
                }
                parts.append(text)
            }
            if let peers = job.peers {
                var text = "\(peers) peers"
                if let seeds = job.seeds {
                    text += ", \(seeds) seeds"
                }
                parts.append(text)
            }
            if let speed = job.downloadSpeedText {
                parts.append("↓ \(speed)")
            }
            if let speed = job.uploadSpeedText {
                parts.append("↑ \(speed)")
            }
            if let eta = job.etaText {
                parts.append("ETA \(eta)")
            }
            if let selected = job.selectedFileIndices {
                parts.append(
                    selected.count == 1
                        ? "1 file selected"
                        : "\(selected.count) files selected"
                )
            }
            if parts.isEmpty {
                parts.append(
                    DisplayText.clean(
                        job.source.displayTitle
                    )
                )
            }
        } else if job.state == .completed {
            if let total = job.totalText {
                parts.append(total)
            }
            parts.append(
                "Saved to "
                    + DisplayText.clean(
                        job.destinationDirectory.path
                    )
            )
        } else if job.state == .interrupted {
            parts.append(
                "Interrupted — Resume to continue "
                    + "(seeding off)"
            )
        } else {
            parts.append(
                DisplayText.clean(
                    job.source.displayTitle
                )
            )
        }
        return parts.joined(separator: "  ·  ")
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: Theme.spaceXS) {
            if job.isRunning {
                iconButton(
                    "xmark",
                    help: isCancelling
                        ? "Cancelling…"
                        : isSeeding
                            ? "Stop seeding" : "Cancel"
                ) {
                    model.cancelTorrent(id: job.id)
                }
                .disabled(isCancelling)
            } else {
                if job.state == .interrupted
                    || job.state == .failed
                    || job.state == .cancelled {
                    iconButton(
                        job.state == .interrupted
                            ? "play.fill" : "arrow.clockwise",
                        help: job.state == .interrupted
                            ? "Resume (seeding off)"
                            : "Retry (seeding off)"
                    ) {
                        model.resumeTorrent(id: job.id)
                    }
                }
                if job.state == .completed {
                    if job.filePath != nil {
                        iconButton(
                            "arrow.up.forward.app",
                            help: "Open"
                        ) { model.openTorrent(job) }
                    }
                    iconButton(
                        "folder", help: "Reveal in Finder"
                    ) { model.revealTorrent(job) }
                }
                iconButton("trash", help: "Remove from list") {
                    model.removeTorrent(id: job.id)
                }
            }
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        if job.isRunning {
            Button(
                isSeeding ? "Stop Seeding" : "Cancel",
                role: .destructive
            ) {
                model.cancelTorrent(id: job.id)
            }
            .disabled(isCancelling)
        } else {
            if job.state == .interrupted
                || job.state == .failed
                || job.state == .cancelled {
                Button(
                    job.state == .interrupted
                        ? "Resume (seeding off)"
                        : "Retry (seeding off)"
                ) {
                    model.resumeTorrent(id: job.id)
                }
                Divider()
            }
            if job.state == .completed {
                if job.filePath != nil {
                    Button("Open") {
                        model.openTorrent(job)
                    }
                }
                Button("Reveal in Finder") {
                    model.revealTorrent(job)
                }
                Divider()
            }
            Button("Remove from List", role: .destructive) {
                model.removeTorrent(id: job.id)
            }
        }
    }

    private func iconButton(
        _ systemImage: String,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .help(help)
        .accessibilityLabel(
            help + " " + DisplayText.clean(job.title)
        )
        // Phase 34 (#15): see DownloadRowView —
        // no per-button cursor manipulation.
    }
}

// MARK: - Media sheet (Phase 9)

private struct MediaDownloadView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private var validationError: String? {
        let trimmed = model.mediaURLString.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if trimmed.isEmpty { return nil }
        do {
            _ = try SequentialDownloadEngine.validate(
                urlString: trimmed
            )
            return nil
        } catch {
            return "\(error)"
        }
    }

    private var atConcurrencyCap: Bool {
        model.runningMediaCount
            >= AppModel.maxConcurrentMediaJobs
    }

    private var canDownload: Bool {
        model.mediaTools.canDownload
            && !atConcurrencyCap
            && !model.mediaURLString.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty
            && validationError == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: "film",
                title: "Media Download",
                subtitle: "Download video or audio from a "
                    + "media page with yt-dlp."
            )

            if !model.mediaTools.canDownload {
                VStack(alignment: .leading, spacing: 8) {
                    BannerView(
                        icon: "exclamationmark.triangle",
                        text: "yt-dlp is not installed\n"
                            + "Fluxora uses the external "
                            + "yt-dlp tool for media "
                            + "downloads. Install it "
                            + "(and ffmpeg) with "
                            + "Homebrew, then reopen "
                            + "this sheet:",
                        tint: Theme.destructive
                    )
                    Text(MediaTool.ytDlp.installCommand)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 4)
                }
            }

            Form {
                TextField(
                    "Video / audio page URL",
                    text: $model.mediaURLString,
                    prompt: Text("https://…")
                )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                if let validationError {
                    BannerView(
                        icon: "exclamationmark.circle",
                        text: validationError,
                        tint: Theme.destructive
                    )
                }
                if model.mediaBridgeOriginated {
                    BannerView(
                        icon: "link",
                        text: "This link was sent from "
                            + "the browser, so private "
                            + "and local-network "
                            + "addresses are blocked "
                            + "for this download.",
                        tint: Theme.accent
                    )
                }

                Picker("Format", selection: $model.mediaFormat) {
                    ForEach(MediaFormat.allCases, id: \.self) {
                        format in
                        Text(format.displayName).tag(format)
                    }
                }
                .pickerStyle(.menu)

                Toggle(
                    "Download whole playlist",
                    isOn: $model.mediaPlaylist
                )

                LabeledContent("Save to") {
                    HStack(spacing: 8) {
                        Text(model.mediaDestination.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…") { chooseDestination() }
                    }
                }
                if model.settingsCategorize {
                    Text(
                        "Will save to "
                            + model
                                .effectiveMediaDestination()
                                .path
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tint(Theme.primary)

            if atConcurrencyCap {
                BannerView(
                    icon: "exclamationmark.triangle",
                    text: "Already running "
                        + "\(AppModel.maxConcurrentMediaJobs) "
                        + "media downloads. Wait for one "
                        + "to finish, then Download.",
                    tint: Theme.accent
                )
            }
            if let error = model.mediaSheetError {
                BannerView(
                    icon: "exclamationmark.circle",
                    text: error,
                    tint: Theme.destructive
                )
            }
            if model.mediaTools.canDownload,
               model.mediaTools.ffmpeg == nil {
                BannerView(
                    icon: "exclamationmark.triangle",
                    text: "ffmpeg not found: merging and "
                        + "audio extraction may fail. "
                        + "Install with: "
                        + MediaTool.ffmpeg.installCommand,
                    tint: Theme.accent
                )
            }
            if let version = model.mediaToolVersion {
                Text("yt-dlp \(version)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(
                "Only download media you have the right to "
                    + "save; site terms are your responsibility."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Download") {
                    // Failed start: sheet stays open
                    // with the inline error above.
                    if model.startMediaDownload() {
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.primary)
                .keyboardShortcut(.defaultAction)
                .disabled(!canDownload)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = model.mediaDestination
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            model.mediaDestination = url
        }
    }
}

// MARK: - Add sheet

private struct AddDownloadView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss


    /// Live validation with the same rules as the CLI
    /// (http/https, host required, credentials rejected).
    /// A valid magnet link is not an error: it routes to
    /// the Torrent sheet (Phase 11).
    private var validationError: String? {
        let trimmed = model.addURLString.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if trimmed.isEmpty { return nil }
        // Batch mode: unusable links are skipped and
        // reported in the summary, not blocked here.
        if model.addSheetIsBatch { return nil }
        if MagnetLinkParser.looksLikeMagnetLink(trimmed) {
            do {
                _ = try MagnetLinkParser.parse(trimmed)
                return nil
            } catch {
                return "\(error)"
            }
        }
        do {
            _ = try SequentialDownloadEngine.validate(
                urlString: trimmed
            )
            return nil
        } catch {
            return "\(error)"
        }
    }

    /// Valid magnet or torrent-file link: Add routes to
    /// the Torrent sheet.
    private var isMagnetLink: Bool {
        if model.addSheetIsBatch { return false }
        let trimmed = model.addURLString.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        if (try? MagnetLinkParser.parse(trimmed)) != nil {
            return true
        }
        guard let url = URL(string: trimmed) else {
            return false
        }
        return TorrentFileLinkDetector
            .isTorrentFileLink(url)
    }

    /// Phase 24 mirror validation (single regular
    /// download only). Empty = no mirror, not an error.
    private var mirrorValidationError: String? {
        let trimmed = model.addMirrorURLString
            .trimmingCharacters(
                in: .whitespacesAndNewlines
            )
        if trimmed.isEmpty || model.addSheetIsBatch
            || isMagnetLink || isMediaLink {
            return nil
        }
        do {
            _ = try SequentialDownloadEngine.validate(
                urlString: trimmed
            )
            return nil
        } catch {
            return "Mirror URL: \(error)"
        }
    }

    private var canAdd: Bool {
        if model.addSheetIsBatch {
            return !model.addSheetLinks.isEmpty
        }
        return !model.addURLString.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty && validationError == nil
            && mirrorValidationError == nil
    }

    private var addButtonTitle: String {
        if model.addSheetIsBatch {
            let count = model.addSheetLinks.count
            return "Add \(count) Download"
                + (count == 1 ? "" : "s")
        }
        if isMagnetLink { return "Open in Torrent…" }
        if isMediaLink { return "Open in Media…" }
        return "Add"
    }

    /// Media page link (YouTube etc.): the regular
    /// downloader would only fetch page HTML, so Add
    /// routes to the Media sheet instead.
    private var isMediaLink: Bool {
        if model.addSheetIsBatch { return false }
        let trimmed = model.addURLString.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard let url = URL(string: trimmed) else {
            return false
        }
        return MediaLinkDetector.isMediaPage(url)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: "plus.circle",
                title: "Add Download",
                subtitle: "Paste one or more links — media "
                    + "and torrent links route "
                    + "automatically."
            )

            // Phase 14: multiline editor — one link
            // behaves as before, several links (one per
            // line or space-separated, junk tolerated)
            // add as a batch.
            VStack(alignment: .leading, spacing: 6) {
                Text("Link(s)")
                    .font(.callout.weight(.semibold))
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $model.addURLString)
                        .font(.system(
                            .callout, design: .monospaced
                        ))
                        .autocorrectionDisabled()
                        .frame(height: 84)
                        .padding(4)
                        .scrollContentBackground(.hidden)
                        .background(
                            Theme.controlBackground
                        )
                        .clipShape(
                            RoundedRectangle(cornerRadius: 8)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(
                                    Theme.separator
                                )
                        )
                    if model.addURLString.isEmpty {
                        Text(
                            "https://example.com/file.zip"
                                + "\nPaste one or more links, "
                                + "one per line."
                        )
                        .font(.system(
                            .callout, design: .monospaced
                        ))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 12)
                        .allowsHitTesting(false)
                    }
                }
                if model.addSheetIsBatch {
                    BannerView(
                        icon: "link",
                        text: "\(model.addSheetLinks.count) "
                            + "links found (duplicates "
                            + "removed). Media and "
                            + "torrent links start right "
                            + "away; regular links queue.",
                        tint: Theme.primary
                    )
                }
                if let validationError {
                    BannerView(
                        icon: "exclamationmark.circle",
                        text: validationError,
                        tint: Theme.destructive
                    )
                }
                if let error = model.addSheetError {
                    BannerView(
                        icon: "exclamationmark.circle",
                        text: error,
                        tint: Theme.destructive
                    )
                }
                // Phase 23: insecure http executable(s).
                // Warning only; batch submit additionally
                // asks for confirmation (count listed).
                if model.addSheetInsecureCount > 0 {
                    BannerView(
                        icon: "exclamationmark.triangle",
                        text: model.addSheetInsecureCount
                            == 1
                            ? "Insecure link: this is a "
                                + "plain http link to an "
                                + "executable-type file. "
                                + "Anyone on the network "
                                + "path could substitute a "
                                + "different file. Prefer "
                                + "the https version if "
                                + "one exists."
                            : "Insecure links: "
                                + "\(model.addSheetInsecureCount) "
                                + "of these are plain http "
                                + "links to executable-type "
                                + "files. Anyone on the "
                                + "network path could "
                                + "substitute different "
                                + "files. Adding will ask "
                                + "for confirmation.",
                        tint: Theme.accent
                    )
                }
                if isMediaLink {
                    BannerView(
                        icon: "film",
                        text: "Media page link — this "
                            + "opens in the Media sheet "
                            + "(yt-dlp) instead of "
                            + "downloading page HTML.",
                        tint: Theme.primary
                    )
                }
                if isMagnetLink {
                    BannerView(
                        icon: "network",
                        text: "Torrent link — this opens "
                            + "in the Torrent sheet "
                            + "(aria2).",
                        tint: Theme.primary
                    )
                }
            }

            Form {
                LabeledContent("Save to") {
                    HStack(spacing: 8) {
                        Text(model.addDestination.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…") { chooseDestination() }
                    }
                }

                if model.settingsCategorize {
                    Text(
                        model.addSheetIsBatch
                            ? "Auto-categorize files each "
                                + "link into its subfolder "
                                + "inside "
                                + model.addDestination.path
                            : "Will save to "
                                + model
                                    .effectiveAddDestination()
                                    .path
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                // Phase 24: optional mirror for a single
                // regular download. Hidden for batch /
                // media / torrent routing, where it
                // would be silently ignored.
                if !model.addSheetIsBatch,
                   !isMagnetLink, !isMediaLink {
                    TextField(
                        "Mirror URL (optional)",
                        text: $model.addMirrorURLString,
                        prompt: Text(
                            "Alternate link to the same file"
                        )
                    )
                    .autocorrectionDisabled()
                    if let mirrorValidationError {
                        BannerView(
                            icon:
                                "exclamationmark.circle",
                            text: mirrorValidationError,
                            tint: Theme.destructive
                        )
                    }
                    Text(
                        "If the main link fails, Fluxora "
                            + "retries once from this "
                            + "mirror of the same file."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Stepper(
                    "Priority: \(model.addPriority)",
                    value: $model.addPriority, in: -5...5
                )
                Stepper(
                    model.addSegments == 0
                        ? "Segments: Auto"
                        : "Segments: \(model.addSegments)",
                    value: $model.addSegments, in: 0...16
                )

                Toggle(
                    "Start later",
                    isOn: $model.addStartLater
                )
                if model.addStartLater {
                    DatePicker(
                        "Start at",
                        selection: $model.addScheduledDate,
                        in: Date()...,
                        displayedComponents: [
                            .date, .hourAndMinute,
                        ]
                    )
                    Text(
                        "Applies to regular downloads"
                            + (model.addSheetIsBatch
                                ? " (same time for all)"
                                : "")
                            + ". Media and torrent "
                            + "downloads start immediately."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tint(Theme.primary)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(addButtonTitle) {
                    // Phase 23: false = batch insecure-link
                    // confirmation is showing; keep the
                    // sheet open behind its alert.
                    if model.submitAddSheet() {
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.primary)
                .keyboardShortcut(.defaultAction)
                .disabled(!canAdd)
            }
        }
        .padding(20)
        .frame(width: 520)
        // Phase 23 batch confirmation: count first,
        // nothing starts until Add Anyway.
        .alert(
            "Insecure download links",
            isPresented:
                $model.showingBatchInsecureConfirm
        ) {
            Button("Cancel", role: .cancel) {
                model.cancelBatchAdd()
            }
            Button("Add Anyway") {
                model.confirmBatchAdd()
            }
        } message: {
            Text(
                "\(model.batchInsecureCount) of these links are plain http links to executable-type files. Anyone on the network path could substitute different files. Only continue if you trust the sources."             
                     
                         
                         
                     
                     
                     
                     
                     
            )
        }
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = model.addDestination
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            model.addDestination = url
        }
    }
}


// MARK: - Torrent sheet (Phase 11)

private struct TorrentDownloadView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    /// Live validation: magnet syntax, or an existing
    /// .torrent file path. Empty input is not an error yet.
    private var validationError: String? {
        let trimmed = model.torrentInputString
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        do {
            _ = try TorrentSource.parse(trimmed)
            return nil
        } catch {
            return "\(error)"
        }
    }

    private var atConcurrencyCap: Bool {
        model.runningTorrentCount
            >= AppModel.maxConcurrentTorrentJobs
    }

    private var canDownload: Bool {
        model.torrentTools.canDownload
            && !atConcurrencyCap
            && !model.torrentInputString
                .trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty
            && validationError == nil
            // Phase 15: not while the file list is still
            // loading (selection unknown yet), and not
            // with a fetched list but nothing selected.
            && !model.torrentFileListLoading
            && !(!model.torrentFileList.isEmpty
                && model.torrentSelectedFileIndices.isEmpty)
    }

    /// Phase 15: the picker needs a parseable input and
    /// aria2c, same as Download.
    private var canChooseFiles: Bool {
        model.torrentTools.canDownload
            && !model.torrentInputString
                .trimmingCharacters(
                    in: .whitespacesAndNewlines
                ).isEmpty
            && validationError == nil
            && !model.torrentFileListLoading
    }

    private var isMagnetInput: Bool {
        MagnetLinkParser.looksLikeMagnetLink(
            model.torrentInputString
        )
    }

    /// Phase 32 (L5): hash-only magnets gain public
    /// trackers/DHT — warn before Download, in-sheet.
    private var peerDiscoveryWarning: String? {
        let trimmed = model.torrentInputString
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard MagnetLinkParser
            .looksLikeMagnetLink(trimmed),
            let link = try? MagnetLinkParser
                .parse(trimmed)
        else { return nil }
        return link.peerDiscoveryWarning
    }

    /// Explicit height so the scroll view lays out inside
    /// the grouped form (it has no intrinsic height).
    private var fileListHeight: CGFloat {
        min(
            max(
                CGFloat(model.torrentFileList.count) * 26,
                52
            ),
            208
        )
    }

    /// Checkbox binding without view-state macros
    /// (view state lives in AppModel; see its macro note).
    private func fileSelectionBinding(
        _ entry: TorrentFileEntry
    ) -> Binding<Bool> {
        Binding(
            get: {
                model.torrentSelectedFileIndices
                    .contains(entry.index)
            },
            set: { _ in
                model.toggleTorrentFile(index: entry.index)
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: "network",
                title: "Torrent Download",
                subtitle: "Download from a magnet link or "
                    + ".torrent file with aria2."
            )

            if !model.torrentTools.canDownload {
                VStack(alignment: .leading, spacing: 8) {
                    BannerView(
                        icon: "exclamationmark.triangle",
                        text: "aria2c is not installed\n"
                            + "Fluxora uses the external "
                            + "aria2 tool for torrents. "
                            + "Install it with Homebrew, "
                            + "then reopen this sheet:",
                        tint: Theme.destructive
                    )
                    Text(TorrentTool.aria2c.installCommand)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(.horizontal, 4)
                }
            }

            Form {
                TextField(
                    "Magnet link or .torrent file path",
                    text: $model.torrentInputString,
                    prompt: Text("magnet:?xt=urn:btih:…")
                )
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                if let validationError {
                    BannerView(
                        icon: "exclamationmark.circle",
                        text: validationError,
                        tint: Theme.destructive
                    )
                }
                if let peerDiscoveryWarning {
                    BannerView(
                        icon: "exclamationmark.triangle",
                        text: peerDiscoveryWarning,
                        tint: Theme.accent
                    )
                }
                LabeledContent("Torrent file") {
                    Button("Choose .torrent…") {
                        chooseTorrentFile()
                    }
                }

                LabeledContent("Files") {
                    Button(
                        model.torrentFileListLoading
                            ? "Loading…"
                            : "Choose files…"
                    ) {
                        model.loadTorrentFileList()
                    }
                    .disabled(!canChooseFiles)
                }
                if isMagnetInput,
                   model.torrentFileList.isEmpty {
                    Text(
                        "For a magnet link, Fluxora first "
                            + "fetches the file list from "
                            + "peers (no files are "
                            + "downloaded). If no peers "
                            + "answer within a minute, "
                            + "downloading without choosing "
                            + "gets all files."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                if model.torrentFileListLoading {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Fetching file list…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let fileListError =
                    model.torrentFileListError {
                    BannerView(
                        icon: "exclamationmark.circle",
                        text: fileListError,
                        tint: Theme.destructive
                    )
                }
                if !model.torrentFileList.isEmpty {
                    HStack(spacing: 8) {
                        Text(
                            "\(model.torrentSelectedFileIndices.count)"
                                + " of "
                                + "\(model.torrentFileList.count)"
                                + " selected"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Spacer()
                        Button("Select All") {
                            model.selectAllTorrentFiles()
                        }
                        Button("Select None") {
                            model.selectNoTorrentFiles()
                        }
                    }
                    ScrollView {
                        LazyVStack(
                            alignment: .leading,
                            spacing: 4
                        ) {
                            ForEach(
                                model.torrentFileList
                            ) { entry in
                                Toggle(
                                    isOn: fileSelectionBinding(
                                        entry
                                    )
                                ) {
                                    HStack(spacing: 8) {
                                        Text(DisplayText.clean(entry.path))
                                            .lineLimit(1)
                                            .truncationMode(
                                                .head
                                            )
                                        Spacer()
                                        Text(
                                            entry.sizeBytes
                                                .map {
                                                    Format
                                                        .bytes(
                                                            $0
                                                        )
                                                }
                                                ?? entry
                                                    .sizeText
                                                ?? ""
                                        )
                                        .font(.caption)
                                        .foregroundStyle(
                                            .secondary
                                        )
                                    }
                                }
                                .toggleStyle(.checkbox)
                            }
                        }
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                    }
                    .frame(height: fileListHeight)
                    Text(
                        "Unselected files are skipped. "
                            + "aria2 may still fetch pieces "
                            + "shared with neighbouring "
                            + "files."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Toggle(
                    "Seed for 30 minutes after completion",
                    isOn: $model.torrentSeedAfterComplete
                )
                Text(
                    "Off by default: Fluxora stops as soon as "
                        + "the download completes. Seeding "
                        + "uploads to other peers."
                )
                .font(.caption)
                .foregroundStyle(.secondary)

                LabeledContent("Save to") {
                    HStack(spacing: 8) {
                        Text(model.torrentDestination.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…") {
                            chooseDestination()
                        }
                    }
                }
                if model.settingsCategorize {
                    Text(
                        "Will save to "
                            + model
                                .effectiveTorrentDestination()
                                .path
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tint(Theme.primary)

            if atConcurrencyCap {
                BannerView(
                    icon: "exclamationmark.triangle",
                    text: "Already running "
                        + "\(AppModel.maxConcurrentTorrentJobs) "
                        + "torrent downloads. Wait for one "
                        + "to finish, then Download.",
                    tint: Theme.accent
                )
            }
            if let error = model.torrentSheetError {
                BannerView(
                    icon: "exclamationmark.circle",
                    text: error,
                    tint: Theme.destructive
                )
            }
            if let version = model.torrentToolVersion {
                Text(version)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(
                "Only download content you have the right "
                    + "to save. Torrent peers can see your "
                    + "IP address while downloading/seeding."
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    model.torrentSheetDismissed()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("Download") {
                    if model.startTorrentDownload() {
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.primary)
                .keyboardShortcut(.defaultAction)
                .disabled(!canDownload)
            }
        }
        .padding(20)
        .frame(width: 480)
        .alert(
            "Torrent file not added",
            isPresented: Binding(
                get: {
                    model.torrentFileAlertMessage != nil
                },
                set: {
                    if !$0 {
                        model.torrentFileAlertMessage = nil
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {
                model.torrentFileAlertMessage = nil
            }
        } message: {
            Text(DisplayText.error(model.torrentFileAlertMessage ?? ""))
        }
    }

    private func chooseTorrentFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let torrentType = UTType(filenameExtension: "torrent") {
            panel.allowedContentTypes = [torrentType]
        }
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            // Phase 23: >10 MiB rejected with an alert
            // before the path reaches the input/aria2.
            model.acceptPickedTorrentFile(at: url)
        }
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = model.torrentDestination
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            model.torrentDestination = url
        }
    }
}

// MARK: - Settings (Phase 8)

private struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: "gearshape",
                title: "Settings",
                subtitle: "Preferences for downloads, "
                    + "speed, organization, and "
                    + "notifications."
            )

            Form {
                Section {
                    LabeledContent("Default folder") {
                        HStack(spacing: 8) {
                            Text(
                                model.settingsDefaultDestination.path
                            )
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            Button("Choose…") {
                                chooseFolder()
                            }
                        }
                    }

                    Stepper(
                        "Max concurrent downloads: "
                            + "\(model.settingsMaxConcurrent)",
                        value: $model.settingsMaxConcurrent,
                        in: 1...8
                    )
                } header: {
                    Text("Downloads")
                } footer: {
                    Text(
                        "Applies on next launch (the queue "
                            + "takes this limit when it "
                            + "starts)."
                    )
                }

                Section {
                    Picker(
                        "Speed limit",
                        selection: $model.settingsSpeedLimit
                    ) {
                        ForEach(
                            SpeedLimit.allCases, id: \.self
                        ) { limit in
                            Text(limit.displayName)
                                .tag(limit)
                        }
                    }

                    Toggle(
                        "Fast media downloads (aria2)",
                        isOn: $model.fastMediaEnabled
                    )
                    Text(
                        "Downloads media streams with "
                            + "aria2 using multiple "
                            + "connections at once, which "
                            + "is usually much faster than "
                            + "yt-dlp on its own. Requires "
                            + "aria2 (brew install aria2). "
                            + "Setting a speed limit above "
                            + "disables fast downloads: "
                            + "the limit wins."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } header: {
                    Text("Speed")
                } footer: {
                    Text(
                        "Regular downloads share this cap "
                            + "(applied live). Media and "
                            + "torrent jobs each get it as "
                            + "their own cap when started."
                    )
                }

                Section {
                    Toggle(
                        "Cap speed on a schedule",
                        isOn: $model.scheduleEnabled
                    )
                    if model.scheduleEnabled {
                        Picker(
                            "From",
                            selection:
                                $model.scheduleStartHour
                        ) {
                            ForEach(0...23, id: \.self) {
                                hour in
                                Text(
                                    String(
                                        format: "%02d:00",
                                        hour
                                    )
                                )
                                .tag(hour)
                            }
                        }
                        Picker(
                            "Until",
                            selection:
                                $model.scheduleEndHour
                        ) {
                            ForEach(0...23, id: \.self) {
                                hour in
                                Text(
                                    String(
                                        format: "%02d:00",
                                        hour
                                    )
                                )
                                .tag(hour)
                            }
                        }
                        Picker(
                            "Schedule cap",
                            selection: $model.scheduleCap
                        ) {
                            ForEach(
                                SpeedLimit.allCases
                                    .filter { $0 != .off },
                                id: \.self
                            ) { limit in
                                Text(limit.displayName)
                                    .tag(limit)
                            }
                        }
                        Text(
                            model.scheduleCapActiveNow
                                ? "The schedule cap is in "
                                    + "effect now."
                                : "The schedule cap is not "
                                    + "in effect right now."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Bandwidth Schedule")
                } footer: {
                    Text(
                        "Between these hours (overnight "
                            + "windows like 22:00–06:00 "
                            + "work; equal start and end "
                            + "means never), downloads are "
                            + "capped at the lower of the "
                            + "schedule cap and the speed "
                            + "limit above. Regular "
                            + "downloads adjust live; media "
                            + "and torrent jobs take the "
                            + "cap when they start."
                    )
                }

                Section {
                    Toggle(
                        "Auto-categorize into subfolders",
                        isOn: $model.settingsCategorize
                    )
                    Text(
                        "Saves into Documents, Archives, "
                            + "Media, Images, Torrents or "
                            + "Other inside the chosen "
                            + "folder."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Toggle(
                        "Extract archives after download",
                        isOn: $model.settingsExtractArchives
                    )
                    Text(
                        "Extracts .zip, .tar, "
                            + ".tar.gz/.tgz, .tar.bz2 and "
                            + ".tar.xz into a new folder "
                            + "next to the archive. The "
                            + "archive is kept and "
                            + "existing folders are never "
                            + "overwritten. .7z and .rar "
                            + "are extracted only when 7z "
                            + "25.00 or newer is installed "
                            + "(for example: brew install "
                            + "sevenzip); without it, or "
                            + "with an older 7z, they are "
                            + "skipped."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } header: {
                    Text("Organization")
                }

                Section {
                    Toggle(
                        "Notify when downloads finish",
                        isOn: $model.settingsNotifyOnFinish
                    )
                } header: {
                    Text("Notifications")
                } footer: {
                    Text(
                        "Posts a notification when a "
                            + "download completes or "
                            + "fails. macOS asks for "
                            + "permission the first time "
                            + "one finishes; you can "
                            + "change it later in System "
                            + "Settings > Notifications > "
                            + "Fluxora."
                    )
                }

                Section {
                    Toggle(
                        "Watch clipboard for links",
                        isOn: $model.clipboardWatchEnabled
                    )
                } header: {
                    Text("Clipboard")
                } footer: {
                    Text(
                        "When you copy a download, "
                            + "media, or magnet link, "
                            + "Fluxora offers to add it "
                            + "with a banner under the "
                            + "summary strip. Nothing "
                            + "downloads until you click "
                            + "Add, and links you dismiss "
                            + "or already have are not "
                            + "offered again. The "
                            + "clipboard is only checked "
                            + "while Fluxora is the "
                            + "active app."
                    )
                }

                Section {
                    LabeledContent("yt-dlp") {
                        Text(
                            model.mediaToolVersion
                                ?? (model.mediaTools.canDownload
                                    ? "Installed"
                                    : "Not installed")
                        )
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    LabeledContent("ffmpeg") {
                        Text(
                            model.ffmpegToolVersion
                                ?? (model.mediaTools.ffmpeg
                                    != nil
                                    ? "Installed"
                                    : "Not installed")
                        )
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    LabeledContent("aria2c") {
                        Text(
                            model.torrentToolVersion
                                ?? (model.torrentTools
                                    .canDownload
                                    ? "Installed"
                                    : "Not installed")
                        )
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    ForEach(model.toolVersionWarnings) {
                        warning in
                        BannerView(
                            icon:
                                "exclamationmark.triangle",
                            text: warning.message
                                + " Update with: "
                                + warning.upgradeCommand,
                            tint: Theme.accent
                        )
                    }
                } header: {
                    Text("Tools")
                } footer: {
                    Text(
                        "Checked at launch and when "
                            + "Settings opens. Fluxora "
                            + "never updates tools itself; "
                            + "old versions are a warning, "
                            + "not a block."
                    )
                }

                Section {
                    LabeledContent("Version") {
                        Text(AppModel.appVersion)
                            .foregroundStyle(.secondary)
                    }
                    Button("About Fluxora…") {
                        model.presentAboutFromSettings()
                    }
                } header: {
                    Text("About")
                } footer: {
                    Text(
                        "Fluxora is free and open-source "
                            + "software (GPL-3.0-or-later), "
                            + "built natively for macOS."
                    )
                }
            }
            .formStyle(.grouped)
            .tint(Theme.primary)

            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.primary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = model.settingsDefaultDestination
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            model.settingsDefaultDestination = url
        }
    }
}

// MARK: - Formatting

enum Format {
    /// Phase 22 (M7): every formatter guards finiteness
    /// and magnitude before any Int/Int64 conversion
    /// (which traps on NaN/inf/huge). Absurd values
    /// render as a placeholder, never a crash or a
    /// nonsense number.
    static let maxSaneETA: Double = 604_800 // 7 days
    static let maxSaneSpeed: Double = 1_000_000_000_000

    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(
            fromByteCount: max(count, 0), countStyle: .file
        )
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite,
              bytesPerSecond >= 1,
              bytesPerSecond <= maxSaneSpeed
        else { return "0 KB/s" }
        return ByteCountFormatter.string(
            fromByteCount: Int64(bytesPerSecond),
            countStyle: .file
        ) + "/s"
    }

    /// "—" for non-finite, negative, or >7-day ETAs.
    static func eta(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0,
              seconds <= maxSaneETA
        else { return "—" }
        if seconds < 60 {
            return "\(max(Int(seconds.rounded()), 1)) sec"
        }
        if seconds < 3600 {
            return "\(Int((seconds / 60).rounded())) min"
        }
        let hours = Int(seconds) / 3600
        let minutes = (Int(seconds) % 3600) / 60
        return minutes > 0
            ? "\(hours) hr \(minutes) min" : "\(hours) hr"
    }

    static func time(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}


/// Phase 13 discovery sheet: search the Internet Archive
/// or Project Gutenberg and download a result through the
/// regular queue. Phase 32 (MM7): search is NOT filtered
/// by license; the sheet shows the source's rightsNotice
/// and each result's declared license (or unknown).
private struct DiscoverView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: "magnifyingglass",
                title: "Discover",
                subtitle: model.discoverSource
                    .rightsNotice
            )

            HStack {
                TextField(
                    "Search title or author",
                    text: $model.discoverQuery
                )
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.runDiscoverSearch() }
                Picker(
                    "Source",
                    selection: $model.discoverSource
                ) {
                    ForEach(DiscoverSource.allCases) { source in
                        Text(source.label).tag(source)
                    }
                }
                .labelsHidden()
                .frame(width: 180)
                Button("Search") {
                    model.runDiscoverSearch()
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.primary)
                .keyboardShortcut(.defaultAction)
                .disabled(model.discoverSearching)
            }

            if model.discoverSearching {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Searching…")
                        .foregroundStyle(.secondary)
                }
            }
            if let error = model.discoverError {
                BannerView(
                    icon: "exclamationmark.circle",
                    text: error,
                    tint: Theme.destructive
                )
            }

            if model.discoverResults.isEmpty
                && !model.discoverSearching {
                VStack(spacing: 12) {
                    Image(systemName: "magnifyingglass")
                        .font(.largeTitle)
                        .foregroundStyle(
                            Theme.primary.opacity(0.55)
                        )
                        .accessibilityHidden(true)
                    Text(
                        "Try \"sherlock holmes\" — books, "
                            + "audio, film and more. "
                            + "Results are not filtered "
                            + "by license; check each "
                            + "item's rights."
                    )
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                }
                .frame(
                    maxWidth: .infinity,
                    maxHeight: .infinity
                )
            } else {
                List(model.discoverResults) { result in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(
                            alignment: .leading,
                            spacing: 2
                        ) {
                            Text(DisplayText.clean(result.title))
                                .lineLimit(2)
                            Text(DisplayText.clean(subtitle(for: result)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Text(result.source.badge)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.primary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(
                                    Theme.primary
                                        .opacity(0.14)
                                )
                            )
                        if model.discoverResolvingID
                            == result.id {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            // Phase 23: resolves first,
                            // then confirms. Phase 32:
                            // disabled with a reason while
                            // another resolve/search runs
                            // instead of silently dead.
                            Button("Download…") {
                                model.downloadDiscovered(
                                    result
                                )
                            }
                            .buttonStyle(.bordered)
                            .tint(Theme.primary)
                            .disabled(
                                model.discoverSearching
                                    || model
                                        .discoverResolvingID
                                        != nil
                                    || model.discoverPending
                                        != nil
                            )
                            .help(discoverDownloadHelp)
                            .accessibilityLabel(
                                "Download "
                                    + DisplayText.clean(
                                        result.title
                                    )
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.inset)
            }

            HStack {
                Spacer()
                Button("Close", role: .cancel) {
                    model.closeDiscoverSheet()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 620, height: 520)
        // Phase 23 confirmation: filename, size (extra
        // warning past 4 GB), destination. Download is
        // the only enqueue path.
        .alert(
            "Download this file?",
            isPresented: $model.showingDiscoverConfirm
        ) {
            Button("Cancel", role: .cancel) {
                model.cancelDiscoverDownload()
            }
            Button("Download") {
                model.confirmDiscoverDownload()
            }
        } message: {
            Text(
                DisplayText.clean(
                    model.discoverPending?
                        .confirmationMessage ?? ""
                )
            )
        }
        // Phase 23 failure: no automatic browser-open;
        // the details page opens only from this button.
        .alert(
            "Could not resolve a file",
            isPresented: $model.showingDiscoverFailure
        ) {
            Button("OK", role: .cancel) {
                model.dismissDiscoverFailure()
            }
            Button("Open details page") {
                model.openDiscoverDetailsPage()
            }
        } message: {
            Text(DisplayText.error(model.discoverFailure?.message ?? ""))
        }
    }

    private var discoverDownloadHelp: String {
        if model.discoverSearching {
            return "Wait for the search to finish"
        }
        if model.discoverResolvingID != nil
            || model.discoverPending != nil {
            return "Finish the current download "
                + "confirmation first"
        }
        return "Resolve and confirm this download"
    }

    private func subtitle(
        for result: DiscoverResult
    ) -> String {
        var parts: [String] = []
        if let creator = result.creator, !creator.isEmpty {
            parts.append(creator)
        }
        if let year = result.year {
            parts.append(String(year))
        }
        if let format = result.formatLabel {
            parts.append(format)
        }
        // Phase 32 (MM7): declared license, or honest
        // unknown — never implied rights-cleared.
        if let license = result.license,
           !license.isEmpty {
            parts.append("License: " + license)
        } else {
            parts.append(
                "License unknown — check rights"
            )
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Keyboard shortcuts overlay (Phase 24, Cmd+/)

/// Lists only shortcuts that actually exist (toolbar /
/// menu commands in FluxoraApp.swift + sheet defaults).
/// If the coordinator adds menu shortcuts, add them
/// here in the same change.
private struct ShortcutsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private let shortcuts: [(keys: String, action: String)] = [
        ("⌘N", "Add download"),
        ("⌘1 – ⌘6", "Sidebar filter (All … Torrents)"),
        ("⌘,", "Settings"),
        ("⌘/", "This shortcuts list"),
        ("Return", "Confirm in a sheet — cancels a link confirmation"),
        ("Esc", "Cancel / close a sheet"),
        ("⌘Q", "Quit Fluxora"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: "keyboard",
                title: "Keyboard Shortcuts",
                subtitle: "Fluxora \(AppModel.appVersion)"
            )
            VStack(spacing: 0) {
                ForEach(
                    Array(shortcuts.enumerated()),
                    id: \.offset
                ) { _, shortcut in
                    HStack(spacing: Theme.spaceMD) {
                        Text(shortcut.keys)
                            .font(.system(
                                .callout,
                                design: .monospaced
                            ))
                            .frame(
                                width: 90,
                                alignment: .leading
                            )
                        Text(shortcut.action)
                        Spacer()
                    }
                    .padding(.vertical, 7)
                    Divider()
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.primary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

// MARK: - Download detail sheet (Phase 24)

/// Live detail for one regular download: the row is
/// looked up by id on every refresh, so speed/ETA/
/// progress keep updating while the sheet is open.
/// Host + path only — the URL query (tokens) is never
/// shown, same rule as the clipboard banner.
private struct DownloadDetailView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let row = model.detailRow {
                SheetHeader(
                    icon: "info.circle",
                    title: DisplayText.clean(
                        row.record.filename
                    ),
                    subtitle: stateLabel(row)
                )
                if let fraction = row.fractionComplete,
                   row.record.state == .downloading
                    || row.record.state == .paused
                    || row.record.state == .queued
                    || row.record.state == .verifying {
                    ProgressBarView(fraction: fraction)
                }
                Form {
                    LabeledContent("Host") {
                        Text(hostText(row))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    LabeledContent("Downloaded") {
                        Text(downloadedText(row))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    LabeledContent("Speed") {
                        Text(
                            row.speedBytesPerSecond
                                .map(Format.speed) ?? "—"
                        )
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }
                    LabeledContent("Time left") {
                        Text(
                            row.etaSeconds
                                .map(Format.eta) ?? "—"
                        )
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }
                    LabeledContent("Segments") {
                        Text(segmentsText)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("Priority") {
                        Text("\(row.record.priority)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if row.record.retryCount > 0 {
                        LabeledContent("Retries") {
                            Text(
                                "\(row.record.retryCount)"
                            )
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        }
                    }
                    LabeledContent("Destination") {
                        Text(
                            DisplayText.clean(
                                row.record.finalPath
                                    ?? row.record
                                        .destinationDirectory
                            )
                        )
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    }
                    LabeledContent("Added") {
                        Text(
                            Format.time(
                                row.record.createdAt
                            )
                        )
                        .foregroundStyle(.secondary)
                    }
                    if let error = row.record
                        .errorDescription,
                       row.record.state == .failed {
                        BannerView(
                            icon:
                                "exclamationmark.circle",
                            text: DisplayText.error(error),
                            tint: Theme.destructive
                        )
                    }
                }
                .formStyle(.grouped)
                .tint(Theme.primary)
            } else {
                SheetHeader(
                    icon: "info.circle",
                    title: "Download Details",
                    subtitle: "This download is no "
                        + "longer in the list."
                )
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.primary)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var segmentsText: String {
        guard let count = model.detailSegmentCount,
              count > 0
        else { return "Auto (adaptive)" }
        return count == 1
            ? "1 segment" : "\(count) segments"
    }

    private func stateLabel(_ row: DownloadRow) -> String {
        if row.isConnecting { return "Connecting…" }
        switch row.record.state {
        case .queued: return "Queued"
        case .downloading: return "Downloading"
        case .paused: return "Paused"
        case .verifying: return "Verifying"
        case .completed: return "Completed"
        case .failed: return "Failed"
        case .cancelled: return "Cancelled"
        }
    }

    private func hostText(_ row: DownloadRow) -> String {
        let value = row.record.finalURL ?? row.record.url
        guard let url = URL(string: value),
              let host = url.host, !host.isEmpty
        else { return "—" }
        var display = host
        if let port = url.port {
            display += ":\(port)"
        }
        if !url.path.isEmpty, url.path != "/" {
            display += url.path
        }
        return DisplayText.clean(display)
    }

    private func downloadedText(
        _ row: DownloadRow
    ) -> String {
        if let total = row.record.totalBytes {
            var text = Format.bytes(row.downloadedBytes)
                + " of " + Format.bytes(total)
            if let fraction = row.fractionComplete {
                text += " (\(Int((fraction * 100).rounded()))%)"
            }
            return text
        }
        return Format.bytes(row.downloadedBytes)
    }
}

// MARK: - fluxora:// scheme confirmation (Phase 24)

/// Consent sheet for a link handed to Fluxora by
/// another app/website. Shows host + path only (never
/// the query), warns on insecure http executables, and
/// states exactly what Confirm does. Cancel (or
/// dismissing the sheet) drops the request; nothing
/// has been enqueued yet at this point.
private struct SchemeConfirmView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeader(
                icon: "link",
                title: "Add this download?",
                subtitle: "Another app sent this link "
                    + "to Fluxora. Nothing downloads "
                    + "until you confirm."
            )
            if let request = model.pendingSchemeRequest {
                VStack(alignment: .leading, spacing: 8) {
                    Text(
                        DisplayText.clean(
                            request.displayText
                        )
                    )
                        .font(.system(
                            .callout, design: .monospaced
                        ))
                        .lineLimit(3)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Text(actionText(request))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(
                            horizontal: false,
                            vertical: true
                        )
                }
                if request.needsInsecureWarning {
                    BannerView(
                        icon: "exclamationmark.triangle",
                        text: "Insecure link: this is a "
                            + "plain http link to an "
                            + "executable-type file. Anyone "
                            + "on the network path could "
                            + "substitute a different file. "
                            + "Only continue if you trust "
                            + "the source.",
                        tint: Theme.accent
                    )
                }
            } else {
                Text("This request is no longer available.")
                    .foregroundStyle(.secondary)
            }
            Text(
                "Return cancels. Click "
                    + "\(confirmTitle) only if you "
                    + "recognize this link."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            HStack {
                Spacer()
                // Phase 32 (audit H6): Cancel is the
                // default/Return action; confirming a
                // link from another app must be a
                // deliberate click, never a stray
                // Return aimed at whatever was focused.
                Button("Cancel", role: .cancel) {
                    model.cancelSchemeRequest()
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.primary)
                .keyboardShortcut(.defaultAction)
                Button(confirmTitle) {
                    model.confirmSchemeRequest()
                }
                .buttonStyle(.bordered)
                .disabled(
                    model.pendingSchemeRequest == nil
                )
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private var confirmTitle: String {
        guard let request = model.pendingSchemeRequest
        else { return "Add" }
        if request.isMagnet { return "Open in Torrent…" }
        if request.mediaHint { return "Open in Media…" }
        return "Add Download"
    }

    private func actionText(
        _ request: AppModel.PendingSchemeRequest
    ) -> String {
        if request.isMagnet {
            return "Confirming opens the Torrent sheet "
                + "(seeding off unless you turn it on "
                + "there)."
        }
        if request.mediaHint {
            return "Confirming opens the Media sheet "
                + "so you can choose a format."
        }
        return "Confirming adds it to "
            + DisplayText.clean(
                model.settingsDefaultDestination.path
            )
            + "."
    }
}


// MARK: - About (Phase 25)

/// Custom About sheet: icon, name, version, credits.
/// Replaces the default About panel (.appInfo group
/// in FluxoraApp.swift toggles model.showingAbout).
private struct AboutView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: Theme.spaceMD) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            Text("Fluxora")
                .font(.largeTitle.weight(.bold))
            Text("Version \(AppModel.appVersion)")
                .foregroundStyle(.secondary)
            Text("A native download manager for macOS")
                .font(.headline)
            Text(
                "Segmented downloads with crash-safe "
                    + "resume, media via yt-dlp, and "
                    + "torrents via aria2 — with no "
                    + "seeding after completion by "
                    + "default."
            )
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)
            Divider()
            Text(
                "Designed and built for Ravindu's Mac. "
                    + "Free and open-source software "
                    + "under the GNU General Public "
                    + "License v3.0 or later."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)
            Button("Done") { dismiss() }
                .buttonStyle(.borderedProminent)
                .tint(Theme.primary)
                .keyboardShortcut(.defaultAction)
        }
        .padding(Theme.spaceXL)
        .frame(width: 420)
    }
}

// MARK: - Welcome (Phase 25)

/// First-launch welcome, shown once until
/// model.finishWelcome() sets fluxora.welcomed.
private struct WelcomeView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spaceLG) {
            HStack(spacing: Theme.spaceMD) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to Fluxora")
                        .font(.title.weight(.bold))
                    Text(
                        "A native download manager "
                            + "for macOS"
                    )
                    .foregroundStyle(.secondary)
                }
            }
            welcomeRow(
                icon: "folder",
                title: "Downloads land in your folder",
                text: "Files save to your Downloads "
                    + "folder by default — change it "
                    + "any time in Settings. Fluxora "
                    + "never overwrites an existing "
                    + "file."
            )
            welcomeRow(
                icon: "puzzlepiece.extension",
                title: "Right-click in Chrome",
                text: "With the Fluxora extension "
                    + "loaded, right-click any link "
                    + "and choose Download link with "
                    + "Fluxora. Nothing downloads "
                    + "until you confirm here."
            )
            welcomeRow(
                icon: "film",
                title: "Media and torrents too",
                text: "The film button downloads "
                    + "video/audio (yt-dlp); the "
                    + "network button handles magnet "
                    + "links and .torrent files "
                    + "(aria2), with no seeding "
                    + "after completion by default."
            )
            HStack {
                Spacer()
                Button("Get Started") {
                    model.finishWelcome()
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.primary)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(Theme.spaceXL)
        .frame(width: 480)
    }

    private func welcomeRow(
        icon: String, title: String, text: String
    ) -> some View {
        HStack(alignment: .top, spacing: Theme.spaceMD) {
            FileIconView(
                systemImage: icon,
                color: Theme.primary,
                size: 40
            )
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(text)
                    .foregroundStyle(.secondary)
                    .fixedSize(
                        horizontal: false,
                        vertical: true
                    )
            }
        }
    }
}
