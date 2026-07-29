# Compote — Frosted Glass Direction (token deltas)

> Status: **proposal for review** (branch `feat/theme-and-palette-review`). Nothing in the app
> changes until approved. Companion preview: `compote-glass-direction-preview.html` (open in a
> browser; the in-page toggle shows light/dark live). This file lists only the **deltas** against
> the shipped warm-jewel system in `compote-design-system.md` — read that first for anything not
> restated here.

An alternate direction the user is exploring: **neutral white/gray frosted-glass surfaces
(glassmorphism)**, a **green = active / red = inactive** status language (refined below), and a
**Light / Dark / System** theme preference in Settings. This is a **hybrid**: the surface material
and status palette change; the **Mulberry brand accent is kept** so the product stays recognizable.

---

## 1. What changes vs. warm-jewel, and what's kept

| Area | Warm-jewel (shipped spec) | Glass direction (this proposal) |
|---|---|---|
| **Surface material** | Plum-biased tonal `surfaceContainer` fills (Android) / Liquid Glass tinted mulberry (macOS) | **Neutral frosted glass** — white-frost + gray-frost, blur 16px, 1px translucent-white border, layered depth. No plum bias in neutrals. |
| **Neutrals** | Plum-biased ramp (blush bone → aubergine ink) | **True cool-neutral** grays/whites so glass reads as frost, not tinted. |
| **Status colors** | Basil / Honey / Chili + muted N-40 | **Green / gray / amber / red** semantic set (below). |
| **Brand accent** | Mulberry `#9A2B54` primary + Apricot secondary + Coral Seam | **KEPT: Mulberry `#9A2B54` as brand/CTA.** Apricot + Coral Seam **dropped** in the pure-glass look (Seam optional — see §6). |
| **Theme** | Light + dark (system only) | **Light / Dark / System** user preference, persisted, exposed in Settings. |
| **Typography** | Fraunces / Hanken / JetBrains Mono | **Unchanged** — type roles carry over as-is. |
| **Trust surfaces** | QR/SAS on opaque backers | **Unchanged and load-bearing** — opaque backers, never behind blur (§4). |

**Kept from warm-jewel:** Mulberry brand hex, the type system, radius scale, "never color-alone"
status rule, opaque trust surfaces, reduced-motion respect, dynamic-color OFF.

---

## 2. Glass surface tokens (light + dark)

Glass is expressed as **fill + border + blur + shadow**. Values are CSS-authoritative (the preview
uses exactly these); per-platform mapping in §5.

### Light
| Token | Value | Notes |
|---|---|---|
| `page.bg` | `#EEF1F5` | soft cool neutral; a blurred color field sits behind glass |
| `glass.white.fill` | `rgba(255,255,255,0.55)` | primary surface |
| `glass.white.border` | `rgba(255,255,255,0.70)` | 1px hairline highlight |
| `glass.gray.fill` | `rgba(226,231,238,0.48)` | secondary/recessive surface |
| `glass.gray.border` | `rgba(255,255,255,0.55)` | |
| `glass.blur` | `16px` (saturate 140%) | 10–20px range per design DB |
| `glass.shadow` | `0 8px 30px rgba(30,41,59,.14)` + inset top highlight | layered depth |
| `ink` / `ink-2` / `ink-3` | `#141A21` / `#4A5560` / `#6B7683` | text on glass (AA, see §4) |
| `backer` (opaque trust) | `#FFFFFF`, ink `#111820` | QR/SAS only |

### Dark
| Token | Value | Notes |
|---|---|---|
| `page.bg` | `#0E1116` | |
| `glass.white.fill` | `rgba(255,255,255,0.09)` | primary surface (light frost on dark) |
| `glass.white.border` | `rgba(255,255,255,0.18)` | |
| `glass.gray.fill` | `rgba(30,36,45,0.55)` | secondary |
| `glass.gray.border` | `rgba(255,255,255,0.12)` | |
| `glass.blur` | `16px` (saturate 140%) | |
| `glass.shadow` | `0 10px 34px rgba(0,0,0,.55)` + inset top highlight | |
| `ink` / `ink-2` / `ink-3` | `#EEF2F7` / `#B7C0CC` / `#8B95A2` | |
| `backer` (opaque trust) | `#161B22`, ink `#F2F6FB` | QR/SAS only |

---

## 3. Status hexes + WCAG contrast

**Two layers:** a **text/icon color** (must pass contrast — used for labels and glyph strokes) and a
brighter **dot fill** (decorative graphic, reinforced by shape + label so it need not pass text
contrast). Contrast noted against the realistic composited surface (glass-white over `page.bg` ≈
`#F5F7FA` light / `#1B1F26` dark).

### Light (text/icon color)
| State | Hex | Contrast vs light surface | Meaning |
|---|---|---|---|
| Connected (green) | `#0F7A3D` | ~5.0:1 ✓ AA | active / synced |
| Offline (gray) | `#5B6470` | ~5.4:1 ✓ AA | paired but idle/away — **not** an error |
| Connecting / Degraded (amber) | `#9A5B00` | ~4.7:1 ✓ AA | in-between / stir |
| Error (red) | `#C0392B` | ~4.9:1 ✓ AA | failure / identity-changed **only** |

### Dark (text/icon color)
| State | Hex | Contrast vs dark surface | Meaning |
|---|---|---|---|
| Connected (green) | `#5FD98A` | ~8.4:1 ✓ AAA | |
| Offline (gray) | `#9BA4B0` | ~6.0:1 ✓ AA | |
| Connecting / Degraded (amber) | `#F5C451` | ~10:1 ✓ AAA | |
| Error (red) | `#FF8A7D` | ~6.6:1 ✓ AA | |

Dot fills (graphic only): light `#12A150 / #8B95A1 / #C77A08 / #D64535`, dark
`#4ECB7C / #7D8896 / #E7B23C / #F5695A`.

**Refinement of the user's literal request.** The user asked for *green = active / red = inactive*.
Recommended change: keep **green = active/connected**, but make **idle/offline gray**, not red —
red reads as "something is wrong," so painting a merely-away device red is a false alarm. Reserve
**red for real errors** (pairing failure, identity changed). **Amber** covers connecting/degraded.
The preview shows the literal two-state toggle beside this four-state version for comparison.

**Never color-alone (high severity, kept):** every state ships a **distinct icon/shape + text
label** — check-in-circle (connected), pause-in-circle (offline), rotating arc (connecting),
triangle (degraded), alert-in-circle (error). Color is redundant reinforcement, never the sole
signal.

---

## 4. Trust surfaces (unchanged, non-negotiable)

The **SAS 6-digit code and the QR sit on opaque backers** (`backer` token), never on glass, never
behind `backdrop-filter`. Backer is `#FFFFFF` (light) / `#161B22` (dark); QR always renders on a
solid white quiet-zone. Ink on backer ≥ 7:1. Glass tints and blur are **forbidden** on these two
elements — matches the shipped rule in the warm-jewel spec, and the reason glassmorphism does not
compromise pairing security.

---

## 5. Per-stack mapping

### Android — Jetpack Compose / Material 3
M3 has no glass primitive, so glass is a **surface treatment**, not a color role. Approach:

- **Dynamic color OFF** (unchanged). Ship a fixed neutral scheme.
- Map neutral glass to M3 roles by **compositing the fill over the scheme surface**, then apply the
  border + shadow manually:

| Glass token | M3 role / implementation |
|---|---|
| `page.bg` | `surface` = `#EEF1F5` (light) / `#0E1116` (dark) |
| `glass.white.fill` | `surfaceContainerLow`/`-Lowest` drawn at ~92–95% alpha in a `Surface` with `Modifier.graphicsLayer` + a `RenderEffect.createBlurEffect` (API 31+) over the content behind; pre-31 fall back to a near-opaque `surfaceContainerHighest` (no blur). |
| `glass.gray.fill` | `surfaceContainer` at reduced alpha |
| `glass.*.border` | 1px `Modifier.border` with `Color.White.copy(alpha=.55f/.12f)` |
| `ink / ink-2 / ink-3` | `onSurface` / `onSurfaceVariant` / `outline` |
| CTA | `primary` = **Mulberry** `#9A2B54` (light) / `#FFB1C4` (dark), `onPrimary` `#FFFFFF`/`#3A0D1F` — **kept** |
| Status | **`CompoteStatusColors` theme extension** (below), *not* M3 `error`/`tertiary`, so status never collides with brand or the M3 error role. Keep M3 `error` (`#B5372A`) for form/validation errors distinct from connection error if desired, or unify on the status red. |
| Trust backer | `surfaceContainerLowest` forced opaque; QR quiet-zone hard-coded `#FFFFFF` |

```kotlin
@Immutable
data class CompoteStatusColors(
  val connected: Color, val offline: Color, val amber: Color, val error: Color, // text/icon
  val connectedDot: Color, val offlineDot: Color, val amberDot: Color, val errorDot: Color
)
val LocalCompoteStatus = staticCompositionLocalOf { /* light defaults */ }
// light: connected #0F7A3D, offline #5B6470, amber #9A5B00, error #C0392B
// dark:  connected #5FD98A, offline #9BA4B0, amber #F5C451, error #FF8A7D
```

Blur note: real `RenderEffect` blur is API 31+. On older devices, degrade to a solid
`surfaceContainer` fill + the 1px border (documented graceful fallback — meaning never depends on
blur).

### macOS — SwiftUI (Liquid Glass) / asset catalog
Glass is native here — this direction is a **retint of glass to neutral**, dropping the mulberry
glass tint from the shipped spec.

- Surfaces: `.glassEffect(.regular)` / `.background(.regularMaterial)` **untinted** (neutral frost).
  The shipped `Glass.regular.tint(BrandMulberry)` on surfaces is **removed**; tint is reserved for
  the CTA only.
- CTA: `.buttonStyle(.glassProminent).tint(Color("BrandMulberry"))` — Mulberry **kept**.
- macOS 15 fallback: `.regularMaterial` (already present).

Asset-catalog color sets (Any / Dark) to add or change:

| Asset name | Light | Dark | Usage |
|---|---|---|---|
| `BrandMulberry` | `#9A2B54` | `#FFB1C4` | app `.tint`, `.glassProminent` CTA — **kept** |
| `PageBackground` | `#EEF1F5` | `#0E1116` | window base behind glass |
| `GlassStroke` | `#FFFFFF`@70% | `#FFFFFF`@18% | 1px glass border overlay |
| `StatusConnected` | `#0F7A3D` | `#5FD98A` | connected label/glyph |
| `StatusOffline` | `#5B6470` | `#9BA4B0` | idle/offline |
| `StatusAmber` | `#9A5B00` | `#F5C451` | connecting/degraded |
| `StatusError` | `#C0392B` | `#FF8A7D` | error only |
| `TrustBacker` | `#FFFFFF` | `#161B22` | opaque QR/SAS backer |

Text on macOS keeps SF **semantic** colors (`.primary`/`.secondary`/`.tertiary`); status colors are
applied only to status glyphs + their labels, never to body text. `BrandApricot` / `SeamCoral`
become **unused** in the pure-glass look (retain the assets; see §6).

---

## 6. Theme-preference model (Light / Dark / System)

A user-facing preference, default **System**, persisted, exposed in Settings › Appearance
(segmented control, System selected by default — see preview §03).

- **Android:** persist an enum `ThemeMode { LIGHT, DARK, SYSTEM }` in `DataStore`. At the Compose
  root choose `darkTheme = when(mode){ LIGHT->false; DARK->true; SYSTEM->isSystemInDarkTheme() }`
  and pass to `CompoteTheme(darkTheme = …)`. For process-level correctness call
  `AppCompatDelegate.setDefaultNightMode(MODE_NIGHT_NO/YES/FOLLOW_SYSTEM)`.
- **macOS:** persist to `@AppStorage("themeMode")`; apply with
  `.preferredColorScheme(mode == .system ? nil : (mode == .dark ? .dark : .light))` at the top of
  the scene. `nil` = follow the system appearance.
- **Web preview:** `[data-theme]` on `<html>`; `system` removes the attribute so
  `@media (prefers-color-scheme)` governs. Mirrors the two native models exactly.

## 6b. The Seam (optional carry-over)
The warm-jewel **Coral Seam** union moment is **not part of** the pure-glass direction. If the user
wants continuity with the shipped identity, the Seam can be kept **only** at pairing success as a
brief mulberry→coral accent, while everything else goes neutral glass. Default recommendation:
**drop it** in this direction for a cleaner, more "software" read; keep only if brand continuity is
prioritized.

---

## 7. Recommendation

Ship the **hybrid**: neutral frosted glass + **Mulberry `#9A2B54` CTA kept** + green/gray/amber/red
status. It adopts the glass look the user wants without throwing away brand recognition. The
**fully-neutral** alternative (slate `#2B3440` CTA, no Mulberry) is documented and swatched in the
preview for comparison, but reads generic. Verify all pairings against a WCAG AA checker once the
final composited surface alphas are locked — the §3 values are tuned for AA on the surfaces in the
preview.

---

## DECISION (user, 2026-07-29): FULLY-NEUTRAL glass + green/gray/amber/red + Light/Dark/System

This supersedes the warm-jewel palette in `compote-design-system.md` for surfaces + brand color.
- **Surfaces:** neutral frosted glass (white-frost + gray-frost), light + dark, per this doc's tokens. Trust surfaces (SAS/QR) stay OPAQUE.
- **Brand/CTA:** NEUTRAL slate/ink — **drop Mulberry entirely** (light CTA ~`#2B3440` on-white; pick a contrast-checked light-slate CTA for dark mode). No Mulberry anywhere.
- **Status:** green=connected, gray=offline/inactive, amber=connecting/degraded, red=errors only — reinforced with icon/shape + label (never color-alone).
- **Drop the Blend Seam** (it was the Mulberry/coral jewel signature; not part of this direction).
- **Type system KEPT:** Fraunces display + Hanken Grotesk / SF Pro body + JetBrains Mono SAS (unchanged; flag later if Fraunces feels too editorial on neutral glass).
- **Theme preference:** Light / Dark / System, System default, override in Settings (both apps).

## Applied + merged — follow-ups (non-blocking)
Both apps re-skinned to fully-neutral glass + Light/Dark/System (Android `f1e553f`, macOS `0163bc8`). Review READY TO MERGE (contrast passes both themes/platforms incl. dark slate CTA dark-on-light ~10:1; Mulberry/Seam grep-clean; theme pref System-default persists+applies; builds green; 6 Maestro flows green; pairing logic/a11y intact).
- Verify macOS `.glassProminent` CTA label on real macOS 26 hardware (screenshots used the ImageRenderer/.regularMaterial fallback).
- Regenerate doc screenshots on a live window for cleaner artifacts (offscreen renderer shows ProgressView/link washouts).
- Optional: harmonize Android `#C4CDD9` vs macOS `#C2CCD8` dark CTA (1–2/channel, visually identical).
- Superseded: `compote-design-system.md` (warm jewel) + its `task-a/task-b` screenshots are now historical; `compote-glass-direction.md` is authoritative.
