import SwiftUI
import AppKit

/// Contents of the `MenuBarExtra` menu (`.menu` style). Provides the required
/// status line + Settings + About (with version) + Quit, plus quick-action
/// placeholders. Left-click here shows this menu; a left-popover / right-menu
/// split would require an `NSStatusItem` bridge (noted for later — not needed
/// for the Task-1 indicator + Settings/About/Quit requirement).
struct MenuBarContent: View {
    @Environment(AppState.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Status line (non-interactive) — reflects the LIVE session state. The
        // per-state SF Symbol reinforces the status (green/gray/amber/red) without
        // relying on color alone; the menu-bar glyph itself already varies by state.
        Label(model.statusLine, systemImage: model.connectionState.symbolName)

        Divider()

        Button("Open Compote") { activateAndOpenOnboarding() }

        // Files ride the Connected screen's drop zone / picker; the menu just brings that window
        // forward. Enabled only while the phone shares `files` over a live session.
        Button("Send File…") { activateAndOpenOnboarding() }
            .disabled(!model.filesEnabled)

        #if DEBUG
        Menu("Demo: connection state") {
            ForEach(ConnectionState.allCases, id: \.self) { state in
                Button {
                    model.setDemo(state)
                } label: {
                    Label(state.indicatorLabel, systemImage: state.symbolName)
                }
            }
        }
        #endif

        Divider()

        SettingsLink {
            Text("Settings…")
        }
        .keyboardShortcut(",", modifiers: .command)

        Button("About Compote") { showAboutPanel() }

        Divider()

        Button("Quit Compote") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q", modifiers: .command)
    }

    private func activateAndOpenOnboarding() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        openWindow(id: "onboarding")
    }

    /// Standard AppKit About panel. Passing no overrides means the panel reads the
    /// app name (`CFBundleName`), the "Version X (build)" line
    /// (`CFBundleShortVersionString` + `CFBundleVersion`), and the copyright
    /// (`NSHumanReadableCopyright`) straight from the bundle Info.plist — so the
    /// displayed version is the real bundle version, never a Swift hardcode.
    private func showAboutPanel() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        NSApplication.shared.orderFrontStandardAboutPanel(options: [:])
    }
}
