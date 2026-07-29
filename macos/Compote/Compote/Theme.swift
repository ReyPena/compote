import SwiftUI
import CoreText
import os

// MARK: - Compote visual identity (design system §1, §2)
//
// The warm-jewel palette and the three type roles live here so views never
// hardcode hexes or font names. Colors come from the asset catalog (light+dark
// appearances, §1.4); the app follows the system appearance automatically.
// Body/UI text keeps SF Pro (native, expected on macOS); Fraunces is reserved
// for display/heading titles and JetBrains Mono for the SAS code specifically.

enum Compote {
    /// Named brand + semantic tokens, each resolving to an asset-catalog color set
    /// with Light/Dark values (§1.4). Referenced by name so both appearances follow
    /// the system automatically.
    enum Palette {
        /// Primary brand — "your phone", app tint, primary actions.
        static let mulberry = Color("BrandMulberry")
        /// Secondary brand — "your Mac", the Apricot side of the seam.
        static let apricot = Color("BrandApricot")
        /// Signature only — the blend/union moment. Never a status color.
        static let seam = Color("SeamCoral")
        /// Quiet berry-mauve accent (chips, highlights).
        static let fig = Color("AccentFig")
        /// Success (Basil) — connected / done.
        static let success = Color("SemSuccess")
        /// Warning (Honey) — degraded / caution.
        static let warning = Color("SemWarning")
        /// Danger (Chili) — errors, destructive.
        static let danger = Color("SemDanger")
        /// Opaque container base (QR / SAS backers).
        static let surface = Color("SurfaceBase")
        /// Fallback ink where `.primary` isn't right.
        static let ink = Color("InkPrimary")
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
