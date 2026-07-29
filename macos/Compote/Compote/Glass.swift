import SwiftUI

// MARK: - Liquid Glass helpers (macOS 26 API, with a macOS 15 material fallback)
//
// Grounded against the current Apple SwiftUI docs (Xcode 26 / macOS 26):
//   • func glassEffect(_ glass: Glass = .regular, in shape: some Shape = DefaultGlassEffectShape())
//   • struct GlassEffectContainer<Content: View>            (@MainActor, macOS 26+)
//   • Glass.regular / .clear / .identity / .tint(_:) / .interactive(_:)
//   • .buttonStyle(.glass) / .buttonStyle(.glassProminent)
// All of the above are macOS 26.0+, so every use is gated behind `#available(macOS 26, *)`
// with a `.regularMaterial` / bordered-button fallback for the macOS 15 deployment floor.

/// When true, `compoteGlass` renders the `.regularMaterial` fallback even on
/// macOS 26. Only used by the debug snapshot tool (offscreen `ImageRenderer`
/// cannot composite content through the real `glassEffect`); production launches
/// always use the real Liquid Glass path.
private struct ForceMaterialGlassKey: EnvironmentKey { static let defaultValue = false }
/// True only inside the offscreen `ImageRenderer` snapshot path. `@FocusState`/`.focused` bindings
/// degenerate without a hosting window (they render as a stray bar), so the snapshot skips the
/// focus-move modifiers — pure keyboard/VoiceOver behavior with no visual content, so nothing is
/// lost in a still. The live app never sets this, so the §7.9 focus move always runs in production.
private struct SnapshotModeKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var compoteForceMaterialGlass: Bool {
        get { self[ForceMaterialGlassKey.self] }
        set { self[ForceMaterialGlassKey.self] = newValue }
    }
    var compoteSnapshotMode: Bool {
        get { self[SnapshotModeKey.self] }
        set { self[SnapshotModeKey.self] = newValue }
    }
}

private struct CompoteGlassModifier: ViewModifier {
    let cornerRadius: CGFloat
    let tint: Color?
    @Environment(\.compoteForceMaterialGlass) private var forceMaterial

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !forceMaterial {
            let glass: Glass = {
                let base = Glass.regular.interactive()
                return tint.map { base.tint($0) } ?? base
            }()
            content.glassEffect(glass, in: .rect(cornerRadius: cornerRadius))
        } else {
            content
                .background(.regularMaterial, in: .rect(cornerRadius: cornerRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius)
                        .strokeBorder(Compote.Palette.glassStroke, lineWidth: 0.5)
                )
        }
    }
}

extension View {
    /// Applies the Liquid Glass material to this view on macOS 26+, falling back to
    /// a `.regularMaterial` fill on macOS 15. Optionally tints the glass.
    func compoteGlass(cornerRadius: CGFloat = 24, tint: Color? = nil) -> some View {
        modifier(CompoteGlassModifier(cornerRadius: cornerRadius, tint: tint))
    }

    /// Liquid Glass button style on macOS 26+, bordered fallback on macOS 15.
    @ViewBuilder
    func compoteGlassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26, *) {
            if prominent { self.buttonStyle(.glassProminent) } else { self.buttonStyle(.glass) }
        } else {
            if prominent { self.buttonStyle(.borderedProminent) } else { self.buttonStyle(.bordered) }
        }
    }
}

/// A container that groups Liquid Glass shapes so they blend/morph correctly on
/// macOS 26. On macOS 15 it is a passthrough (the individual `compoteGlass`
/// fallbacks still render their material fills).
struct CompoteGlassContainer<Content: View>: View {
    var spacing: CGFloat = 20
    @ViewBuilder var content: Content

    var body: some View {
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}
