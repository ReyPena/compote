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

// MARK: - Plugin discoverability + empty/loading states (A5, A6)

/// A tappable plugin entry row on the Connected hub: an icon + title + subtitle with a trailing
/// chevron and a hover/pressed highlight, so a non-technical user can see it opens something (A5).
/// When `enabled` is false (offline) it renders muted and non-interactive with a "reconnect" subtitle.
/// The offscreen snapshot path draws the static styled row (a real `.plain` button + `.onHover` need a
/// hosting window); the chevron + teal accent still read as an entry point in stills.
struct PluginEntryCard: View {
    let icon: String
    let title: String
    let subtitle: String
    let enabled: Bool
    let snapshotMode: Bool
    /// VoiceOver action label, e.g. "Open Rey's Pixel 8's messages".
    let accessibilityAction: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        let active = enabled && hovering
        let inner = HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 22))
                .frame(width: 26)
                .foregroundStyle(enabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(enabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                .accessibilityHidden(true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(active ? AnyShapeStyle(Compote.Palette.brand.opacity(0.10))
                           : AnyShapeStyle(.quaternary.opacity(0.4)),
                    in: .rect(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16)
            .strokeBorder(Compote.Palette.brand.opacity(active ? 0.35 : 0), lineWidth: 1))
        .contentShape(.rect(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(enabled ? accessibilityAction : "\(title). \(subtitle)")
        .accessibilityAddTraits(enabled ? .isButton : [])

        if snapshotMode || !enabled {
            inner
        } else {
            Button(action: action) { inner }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
        }
    }
}

/// A friendly, centered empty state for a plugin window ("No messages yet") — never a blank window
/// that reads as broken (A5/§empty-states). Icon + title + a one-line reassurance.
struct PluginEmptyState: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 40))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Text(title).font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title). \(message)")
    }
}

/// A brief, centered loading state for a plugin window (shown before the first page arrives) so the
/// window never flashes empty/blank.
struct PluginLoadingState: View {
    var label: String = "Loading…"

    var body: some View {
        VStack(spacing: 12) {
            ProgressView().controlSize(.large)
            Text(label).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel(label)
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
