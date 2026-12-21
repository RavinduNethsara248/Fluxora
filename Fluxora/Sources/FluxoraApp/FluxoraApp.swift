import AppKit
import SwiftUI

/// Phase 27: standard Mac close behaviour. The red close
/// button closes the window only — Fluxora keeps running
/// (menu-bar mini mode, queue, scheduler) until Cmd+Q.
/// Clicking the Dock icon brings the window back.
/// Wired via @NSApplicationDelegateAdaptor (Phase 27,
/// verified under Command Line Tools — the adaptor is a
/// property wrapper, not a SwiftUI macro).
final class FluxoraAppDelegate: NSObject, NSApplicationDelegate {
    // Main-thread only (app delegate); no mutable state.
    nonisolated(unsafe) static let shared = FluxoraAppDelegate()

    // Strong reference so the closed main window survives
    // for Dock-click reopen (SwiftUI releases it otherwise).
    nonisolated(unsafe) static var mainWindow: NSWindow?
    nonisolated(unsafe) static var openMainWindow: (() -> Void)?
    /// Set by AppModel: active regular+media+torrent
    /// count for the quit confirmation (Phase 32).
    nonisolated(unsafe) static var activeDownloadCount:
        (@MainActor @Sendable () -> Int)?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowBecameMain(_:)),
            name: NSWindow.didBecomeMainNotification,
            object: nil
        )
    }

    @objc private func windowBecameMain(_ note: Notification) {
        // Phase 32: a sheet must never be adopted as
        // the main window (reopen would then target
        // the sheet). Sheets have a sheetParent and
        // cannot become main.
        guard let window = note.object as? NSWindow,
              window.sheetParent == nil,
              window.canBecomeMain,
              window.level == .normal,
              window.styleMask.contains(.titled),
              !(window is NSPanel) else { return }
        window.isReleasedWhenClosed = false
        Self.mainWindow = window
    }
    /// Phase 32: quitting with active downloads
    /// (including a seeding torrent) asks first.
    /// Regular downloads resume on relaunch; media/
    /// torrent jobs return interrupted.
    func applicationShouldTerminate(
        _ sender: NSApplication
    ) -> NSApplication.TerminateReply {
        // Delegate callbacks run on the main thread.
        let active = MainActor.assumeIsolated {
            Self.activeDownloadCount?() ?? 0
        }
        guard active > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = active == 1
            ? "1 download is still active"
            : "\(active) downloads are still active"
        alert.informativeText = "Regular downloads "
            + "resume when Fluxora relaunches. Media "
            + "and torrent downloads stop and return "
            + "as interrupted (seeding stops)."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Anyway")
        sender.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
            ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication
    ) -> Bool {
        false
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if !flag {
            // Re-show the single main window. Sheets/panels
            // are not main-capable windows; pick the first
            // window that can become main.
            let window = Self.mainWindow ?? sender.windows.first(
                where: {
                    $0.sheetParent == nil
                        && $0.canBecomeMain
                        && $0.level == .normal
                        && $0.styleMask.contains(.titled)
                        && !($0 is NSPanel)
                }
            )
            if let window {
                window.makeKeyAndOrderFront(nil)
            } else {
                Self.openMainWindow?()
            }
            sender.activate(ignoringOtherApps: true)
        }
        return true
    }
}

/// Fluxora native app (Phase 7, UI remake Phase 16,
/// fluxora:// scheme + shortcuts menu Phase 24).
///
/// Built as a plain SwiftPM executable target and bundled into
/// `Fluxora.app` by `Scripts/build-app.sh` — no Xcode project.
/// and the Phase 7 decision in DECISIONS.md
/// (personal-use build; revisit if public distribution happens).
@main
struct FluxoraApp: App {
    @StateObject private var model = AppModel()

    @NSApplicationDelegateAdaptor(FluxoraAppDelegate.self)
    private var appDelegate

    var body: some Scene {
        Window("Fluxora", id: "main") {
            ContentView(model: model)
                // Phase 24: fluxora://add?url=… links from
                // the browser extension (scheme registered
                // in Info.plist by Scripts/build-app.sh).
                // AppModel.handleSchemeURL validates via
                // FluxoraBridge and only ever opens a
                // confirmation sheet — never auto-starts.
                // Contract: NOTES-A.md (Phase 24 chunk A).
                .onOpenURL { url in
                    model.handleSchemeURL(url)
                }
        }
        .defaultSize(width: 920, height: 600)
        // Single window: URL events reuse it instead of
        // spawning a second window beside the launch one.
        .handlesExternalEvents(matching: ["*"])
        .windowResizability(.contentMinSize)
        .commands {
            // Single-window app: no "New Window" item. The model
            // owns one queue over one database (single-owner
            // contract, Phase 5), so extra windows would only
            // duplicate the same list. Cmd+N opens Add instead
            // (Phase 16; the toolbar button carries it too).
            // Phase 25: custom About sheet instead
            // of the default About panel.
            CommandGroup(replacing: .appInfo) {
                Button("About Fluxora") {
                    model.openAbout()
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("Add Download…") {
                    model.openAddSheet()
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            // Cmd+, opens the Settings sheet (the app has
            // no separate Settings scene).
            // View menu: sidebar toggle + filter shortcuts
            // (Cmd+1...Cmd+6). Without SidebarCommands the
            // View menu renders empty in this SwiftPM app.
            SidebarCommands()
            CommandGroup(after: .sidebar) {
                Divider()
                ForEach(
                    Array(
                        SidebarFilter.allCases.enumerated()
                    ),
                    id: \.element.id
                ) { index, filter in
                    Button {
                        model.sidebarFilter = filter
                    } label: {
                        if model.sidebarFilter == filter {
                            Label(
                                filter.label,
                                systemImage: "checkmark"
                            )
                        } else {
                            Text(filter.label)
                        }
                    }
                    .keyboardShortcut(
                        KeyEquivalent(
                            Character("\(index + 1)")
                        ),
                        modifiers: .command
                    )
                }
                Divider()
                Button("Clear Search") {
                    model.searchText = ""
                }
                .disabled(model.searchText.isEmpty)
            }
            CommandGroup(after: .windowArrangement) {
                Button("Show Fluxora Window") {
                    if let window = FluxoraAppDelegate.mainWindow,
                       window.sheetParent == nil,
                       window.canBecomeMain {
                        window.makeKeyAndOrderFront(nil)
                    } else {
                        FluxoraAppDelegate.openMainWindow?()
                    }
                    NSApplication.shared.activate(
                        ignoringOtherApps: true
                    )
                }
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    model.openSettings()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            // Phase 24: Cmd+/ opens the keyboard-shortcuts
            // sheet (ContentView binds model.showingShortcuts).
            CommandGroup(after: .help) {
                Button("Keyboard Shortcuts") {
                    model.openShortcuts()
                }
                .keyboardShortcut("/", modifiers: .command)
            }
        }
    }
}
