import SwiftUI
import AppKit

/// Contents of the `MenuBarExtra` menu (`.menu` style). Provides the required
/// status line + Settings + About (with version) + Quit, plus quick-action
/// placeholders. Left-click here shows this menu; a left-popover / right-menu
/// split would require an `NSStatusItem` bridge (noted for later — not needed
/// for the Task-1 indicator + Settings/About/Quit requirement).
struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Status line (non-interactive).
        Text(model.connectionState.statusLine(peerName: model.pairedDeviceName))

        Divider()

        Button("Open Compote") { activateAndOpenOnboarding() }

        Button("Send File…") { /* placeholder — plugin sub-project */ }
            .disabled(true)

        #if DEBUG
        Menu("Demo: connection state") {
            ForEach(ConnectionState.allCases, id: \.self) { state in
                Button {
                    model.connectionState = state
                    model.pairedDeviceName = (state == .unpaired) ? nil : "Pixel 8"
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

    /// Standard AppKit About panel — shows CFBundleShortVersionString + build
    /// automatically, plus an explicit version line for good measure.
    private func showAboutPanel() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: "Compote",
            .init(rawValue: "Copyright"): "Local-network companion for Android and Mac."
        ])
    }
}
