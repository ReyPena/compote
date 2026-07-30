import SwiftUI
import AppKit

/// The glyph shown in the menu bar for the `MenuBarExtra`.
///
/// The menu bar is a **connection indicator** (user-mandated): every meaningful
/// state keeps its own distinct SF Symbol so it reads at a glance in the menu
/// bar's monochrome template rendering — green/gray/amber/red is only *redundant*
/// reinforcement (`§ never color-alone`).
///
/// The one exception is the first-run resting state (`.unpaired`): there is no
/// live device to report on yet, so instead of the generic `circle.dashed` we
/// show the **Compote brand mark** — the bundled monochrome menu-bar template
/// (`MenuBarIcon`, `template-rendering-intent = template`), which adapts to light
/// and dark menu bars automatically. If that asset is ever missing, we fall back
/// to the SF Symbol so the indicator can never vanish.
struct MenuBarLabel: View {
    let state: ConnectionState

    var body: some View {
        Group {
            if state == .unpaired, let brand = NSImage(named: "MenuBarIcon") {
                Image(nsImage: brand)
            } else {
                Image(systemName: state.symbolName)
            }
        }
        .accessibilityLabel(Text("Compote — \(state.indicatorLabel)"))
    }
}
