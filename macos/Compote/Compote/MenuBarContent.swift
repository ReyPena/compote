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

        // Active plugins listed directly (A5 discoverability): while connected, the shared
        // capabilities appear as their own entries — not buried behind "Open Compote" — each of which
        // brings the Connected window (their host) forward. Only shown for capabilities the phone is
        // actively sharing over the live session.
        if model.connectionState == .connected {
            ForEach(Self.pluginMenuItems.filter { $0.isActive(model) }, id: \.title) { item in
                Button {
                    activateAndOpenOnboarding()
                } label: {
                    Label(item.title, systemImage: item.icon)
                }
            }
        }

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

    /// The plugin entries the menu lists directly while connected, in hub order.
    private struct PluginMenuItem {
        let title: String
        let icon: String
        let isActive: (AppState) -> Bool
    }
    private static let pluginMenuItems: [PluginMenuItem] = [
        PluginMenuItem(title: "Messages", icon: "message", isActive: { $0.messagesEnabled }),
        PluginMenuItem(title: "Photos", icon: "photo", isActive: { $0.photosEnabled }),
        PluginMenuItem(title: "Contacts", icon: "person.crop.circle", isActive: { $0.contactsEnabled }),
    ]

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
