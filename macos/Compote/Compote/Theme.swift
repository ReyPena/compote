import SwiftUI
import CoreText
import os

// MARK: - Compote visual identity (fully-neutral glass direction)
//
// Per docs/superpowers/designs/compote-glass-direction.md — DECISION (2026-07-29):
// fully-neutral frosted glass, a neutral slate CTA (no Mulberry), and a
// green/gray/amber/red status language. The palette + the type roles live here so
// views never hardcode hexes or font names. Colors come from the asset catalog
// (Light/Dark appearances); the app follows the effective appearance automatically.
// Body/UI text keeps SF Pro (native, expected on macOS); Fraunces is reserved for
// display/heading titles and JetBrains Mono for the SAS code specifically.

enum Compote {
    /// Named neutral-glass + status tokens, each resolving to an asset-catalog color
    /// set with Light/Dark values. Referenced by name so both appearances follow the
    /// effective appearance automatically. No Mulberry, no Seam — the CTA is a
    /// neutral slate and surfaces are untinted frosted glass.
    enum Palette {
        /// Neutral slate ink / secondary-outline button color — dark slate on light,
        /// light slate on dark. No longer the app `.tint` (see `brand`/`ctaTeal`).
        static let cta = Color("BrandSlate")

        // MARK: Signal Teal — the brand accent ON the neutral glass (never a surface repaint).
        // Rule (see docs/superpowers/plans/2026-07-30-ux-brand-refresh.md): teal = brand +
        // interaction; green (`statusConnected`) = connection state only. All three hit AA on
        // their intended pairing (see the locked token table).

        /// Brand primary — brand fills/rings (non-text), selection, focus, progress, toggles-on,
        /// interactive glyph accents. `#0E9AAE` light / `#3ECEDF` dark. The app `.tint`.
        static let brand = Color("BrandTeal")
        /// Primary-action CTA fill — the ONE primary button per screen (Get started / Done /
        /// Send), WHITE text. `#0E7C8C` light (4.9:1 ✓) / `#127E90` dark.
        static let ctaTeal = Color("BrandTealCTA")
        /// Teal text / small glyphs — "Active" capability labels, links, plugin-entry glyphs.
        /// `#0B6E7C` light (5.4:1 ✓) / `#7FE0EC` dark (~8:1 ✓).
        static let tealText = Color("BrandTealText")
        /// Window base behind the frosted glass (soft cool neutral / near-black).
        static let pageBackground = Color("PageBackground")
        /// 1px translucent-white glass hairline border.
        static let glassStroke = Color("GlassStroke")
        /// Opaque container base for trust surfaces (QR / SAS backers) — never glass.
        static let trustBacker = Color("TrustBacker")

        /// Status — connected (active / synced). Icon + label, never color-alone.
        static let statusConnected = Color("StatusConnected")
        /// Status — paired but idle/offline. Not an error.
        static let statusOffline = Color("StatusOffline")
        /// Status — connecting / degraded (the in-between / caution state).
        static let statusAmber = Color("StatusAmber")
        /// Status — real errors only (pairing failure, identity changed).
        static let statusError = Color("StatusError")

        /// Warm amber notification-attention accent — a small unread pip ONLY (never a primary,
        /// never a fill). `#D9762E` light / `#E8934A` dark. Deliberately distinct from `statusAmber`
        /// (connecting/degraded): this is the "one new thing to look at" glint, per the locked palette.
        static let attention = Color("AttentionAmber")
    }
}

// MARK: - Appearance preference (Light / Dark / System)

/// User-facing theme preference, persisted via `@AppStorage("appearance")` and
/// applied with `.preferredColorScheme` at every scene root. `.system` maps to a
/// `nil` color scheme so the app follows the OS appearance.
enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }

    /// Segmented-control label.
    var label: String {
        switch self {
        case .system: return "System"
        case .light:  return "Light"
        case .dark:   return "Dark"
        }
    }

    /// The color scheme to force, or `nil` to follow the system appearance.
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light:  return .light
        case .dark:   return .dark
        }
    }
}

// MARK: - Type roles (§2)

extension Font {
    /// Fraunces display / heading face (soft-serif, weight 550–600). Falls back to a
    /// rounded system face if the bundled font failed to register, so headings never
    /// vanish. Used for the onboarding hero + screen titles only.
    @MainActor
    static func compoteDisplay(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        guard CompoteFonts.isRegistered(family: "Fraunces") else {
            return .system(size: size, weight: weight, design: .rounded)
        }
        return .custom("Fraunces", size: size).weight(weight)
    }

    /// JetBrains Mono — the SAS six-digit code specifically, so the digits look
    /// byte-identical on phone and Mac during a compare (a deliberate trust cue).
    /// Tabular by construction; apply `.monospacedDigit()` at the call site too.
    /// Falls back to a rounded monospaced system face if registration failed.
    @MainActor
    static func compoteSAS(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        guard CompoteFonts.isRegistered(family: "JetBrains Mono") else {
            return .system(size: size, weight: weight, design: .monospaced)
        }
        return .custom("JetBrains Mono", size: size).weight(weight)
    }
}

// MARK: - Font registration

/// Registers the bundled OFL fonts (Fraunces, JetBrains Mono) with CoreText at
/// launch and records which families actually resolved, so `Font.compote*` can
/// fall back cleanly if a face is missing. Registration is idempotent.
///
/// Main-actor isolated: `registerBundledFonts()` runs once from the (main-actor)
/// `App.init`, and every read happens while resolving a font inside a SwiftUI
/// `body` (also main-actor), so the mutable set needs no extra locking.
@MainActor
enum CompoteFonts {
    private static let log = Logger(subsystem: "com.compote.macos", category: "fonts")
    private static var registered: Set<String> = []

    static func isRegistered(family: String) -> Bool { registered.contains(family) }

    /// Registers every `.ttf` in the app bundle and logs the resolved family names.
    /// Safe to call more than once.
    static func registerBundledFonts() {
        let names = ["Fraunces", "JetBrainsMono"]
        for name in names {
            guard let url = Bundle.main.url(forResource: name, withExtension: "ttf") else {
                log.error("Font resource not found in bundle: \(name, privacy: .public).ttf")
                continue
            }
            var error: Unmanaged<CFError>?
            let ok = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
            if let family = familyName(of: url) { registered.insert(family) }
            if ok {
                log.notice("Registered font \(name, privacy: .public).ttf → family '\(familyName(of: url) ?? "?", privacy: .public)'")
            } else {
                // A duplicate-registration error still means the family is usable.
                let desc = error.map { String(describing: $0.takeUnretainedValue()) } ?? "unknown"
                log.notice("Font \(name, privacy: .public).ttf register returned false (\(desc, privacy: .public)); family '\(familyName(of: url) ?? "?", privacy: .public)' still usable")
            }
        }
        log.notice("Compote registered font families: \(registered.sorted().joined(separator: ", "), privacy: .public)")
        #if DEBUG
        NSLog("COMPOTE_FONTS_REGISTERED=%@", registered.sorted().joined(separator: ","))
        #endif
    }

    private static func familyName(of url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let provider = CGDataProvider(data: data as CFData),
              let cg = CGFont(provider) else { return nil }
        let ct = CTFontCreateWithGraphicsFont(cg, 12, nil, nil)
        return CTFontCopyName(ct, kCTFontFamilyNameKey) as String?
    }
}
