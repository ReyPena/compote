# Compote — Visual Identity & Design System

> Status: **proposal for review** (branch `feat/visual-polish`). Nothing in the app changes
> until this is approved. Companion file: `compote-identity-preview.html` (open in a browser).

Compote joins an Android phone and a Mac into one workspace — messages, files, photos,
contacts, notifications, clipboard — with **everything on your LAN**: no account, no cloud.
The name is the dish: *compote*, two fruits stewed into one preserve. That is the whole
identity in one image — **two things become one, warmly, and stay yours.**

The system below is built from that image, not from a framework default. It replaces the
current look, which is the Material 3 **baseline purple** (`#6750A4`) plus a purple→blue
gradient hero — both are recognisable AI-generic defaults, and neither says "Compote."

---

## 0. The signature: the Blend Seam

**One idea carries the brand: two fruit hues meet and merge into a warm seam.** Mulberry
(a jam-red) is "your phone," Apricot (a warm gold) is "your Mac." Where they meet they blend
through **Coral**, the color a real compote turns where two fruits cook together.

The Seam is **reserved for the union moment** — it is not wallpaper:

- It appears at **pairing success** (the two device colors slide together and fuse), and as a
  thin accent underline on the "Connected" state.
- It is a **short, two-stop merge at a specific junction**, never a full-bleed hero wash.
- Everywhere else the palette is flat, calm, and legible.

Why this is not the purple→blue gradient it replaces: (1) the gradient here is *semantic* —
it exists only at the moment two devices become one, and is absent the rest of the time;
(2) the hues are specific cooked-fruit colors (raspberry-plum → coral → apricot), a warm
analogous arc, not the cool purple→blue diagonal every template ships; (3) it is a small
localized seam, not a 100%-width background behind a headline. Spend the boldness here and
keep everything around it quiet.

---

## 1. Color

### 1.1 Named brand + semantic tokens (the palette)

Seven named values define the identity. Brand accents and semantic (success/warning/danger)
colors are **kept separate on purpose** — status must never be confused with brand.

| Token | Role | Light | Dark |
|---|---|---|---|
| **Mulberry** | Primary brand — "your phone", primary actions | `#9A2B54` | `#FFB1C4` |
| **Apricot** | Secondary brand — "your Mac", supporting emphasis | `#8F4E1B` | `#F5B877` |
| **Coral Seam** | Signature only — the blend/union moment (not a status) | `#D2553F` | `#FFB59F` |
| **Fig** | Tertiary — quiet berry-mauve accent (chips, highlights) | `#7A4A63` | `#E9B3D0` |
| **Basil** | Success (grounded in the kitchen, not the brand accent) | `#2F7D57` | `#7FD6A6` |
| **Honey** | Warning — deliberately browner/deeper than Apricot | `#8A5A00` | `#F3C14B` |
| **Chili** | Danger — the single red; nothing else competes for it | `#B5372A` | `#FFB4A8` |

Neutrals are **chosen, not grey**: a plum-biased ramp (a whisper of Mulberry's hue at low
chroma). The light end is a **blush bone `#FBF7F8`** — deliberately *not* the AI-generic warm
cream `#F4F1EA` (ours is lighter, pinker, and far lower chroma); the dark end is an
**aubergine ink `#191114`**, warm-cool rather than a blue-grey or pure black.

| Neutral | Hex | Neutral | Hex |
|---|---|---|---|
| N-0 blush bone | `#FBF7F8` | N-60 | `#6B5A61` |
| N-5 | `#F6EBEE` | N-80 | `#3A2E33` |
| N-10 | `#EBDFE3` | N-90 aubergine | `#241A1E` |
| N-20 | `#D8C7CD` | N-95 ink | `#191114` |
| N-40 | `#9E8B92` | | |

**Distinctness check (why this is not the purple):** M3 baseline primary sits at hue ≈ 255°
(blue-violet). Mulberry sits at hue ≈ 338° (red-violet/raspberry). That is ~80° away — a
different family entirely, warm rather than cool, and impossible to mistake for the default.

### 1.2 SAS code + QR legibility

The SAS 6-digit code and the QR **always sit on their own opaque containers** (they already
do — keep it): QR on `#FFFFFF`, SAS on `surfaceContainerLowest` (light) / a raised opaque
`surfaceContainer` (dark). Brand color never tints these containers. Text on them is
`onSurface` (~15:1). The Seam and glass tints are forbidden here — trust UI stays flat and
maximally readable.

### 1.3 Material 3 ColorScheme role mapping

Implementers should **generate the full tonal scheme from three seeds** (Material Theme
Builder / `dynamicColorScheme` **OFF** — dynamic/wallpaper color is disabled; the brand is the
brand). Seeds: primary `#9A2B54`, secondary `#8F4E1B`, tertiary `#7A4A63`, neutral biased to
`#241A1E`. The key roles below are the hand-tuned target values (use directly, and for the
HTML preview):

**Light**

| Role | Hex | Role | Hex |
|---|---|---|---|
| primary | `#9A2B54` | surface | `#FBF7F8` |
| onPrimary | `#FFFFFF` | onSurface | `#231A1D` |
| primaryContainer | `#FFD9E1` | surfaceVariant | `#F1DEE3` |
| onPrimaryContainer | `#3F0018` | onSurfaceVariant | `#524148` |
| secondary | `#8F4E1B` | surfaceContainerLowest | `#FFFFFF` |
| onSecondary | `#FFFFFF` | surfaceContainerLow | `#FBF1F3` |
| secondaryContainer | `#FFDCC2` | surfaceContainer | `#F6EBEE` |
| onSecondaryContainer | `#301400` | surfaceContainerHigh | `#F0E5E8` |
| tertiary | `#7A4A63` | surfaceContainerHighest | `#EADFE2` |
| onTertiary | `#FFFFFF` | outline | `#847377` |
| tertiaryContainer | `#FFD8EC` | outlineVariant | `#D6C2C7` |
| onTertiaryContainer | `#2F1123` | inverseSurface | `#382E31` |
| error | `#B5372A` | inverseOnSurface | `#FEEDEF` |
| onError | `#FFFFFF` | inversePrimary | `#FFB1C4` |
| errorContainer | `#FFDAD4` | scrim | `#000000` |
| onErrorContainer | `#410001` | | |

**Dark**

| Role | Hex | Role | Hex |
|---|---|---|---|
| primary | `#FFB1C4` | surface | `#191114` |
| onPrimary | `#5E1130` | onSurface | `#F0DEE2` |
| primaryContainer | `#7C2A49` | surfaceVariant | `#524148` |
| onPrimaryContainer | `#FFD9E1` | onSurfaceVariant | `#D6C2C7` |
| secondary | `#F5B877` | surfaceContainerLowest | `#130B0E` |
| onSecondary | `#4C2700` | surfaceContainerLow | `#211519` |
| secondaryContainer | `#6C3A0B` | surfaceContainer | `#251A1E` |
| onSecondaryContainer | `#FFDCC2` | surfaceContainerHigh | `#302328` |
| tertiary | `#E9B3D0` | surfaceContainerHighest | `#3B2E33` |
| onTertiary | `#46203A` | outline | `#9E8B92` |
| tertiaryContainer | `#603751` | outlineVariant | `#524148` |
| onTertiaryContainer | `#FFD8EC` | inverseSurface | `#F0DEE2` |
| error | `#FFB4A8` | inverseOnSurface | `#382E31` |
| onError | `#5F150B` | inversePrimary | `#9A2B54` |
| errorContainer | `#7A2117` | scrim | `#000000` |
| onErrorContainer | `#FFDAD4` | | |

**Custom tokens (no M3 role exists for these — add as a theme extension `CompoteColors`):**
`seamCoral` (`#D2553F` / `#FFB59F`), `success`/`onSuccess`/`successContainer` (Basil),
`warning`/`onWarning`/`warningContainer` (Honey). Seam is a brand flourish, **not** mapped to
`tertiary` so the tertiary/error reds never collide.

### 1.4 SwiftUI / asset-catalog mapping

Add an Asset Catalog color set (Any/Dark appearances) per token, referenced by name:

| Asset name | Light | Dark | Usage |
|---|---|---|---|
| `BrandMulberry` | `#9A2B54` | `#FFB1C4` | App `.tint(…)`, primary buttons/`.glassProminent` |
| `BrandApricot` | `#8F4E1B` | `#F5B877` | Secondary emphasis, "Mac side" of the seam |
| `SeamCoral` | `#D2553F` | `#FFB59F` | The blend gradient + Connected accent only |
| `AccentFig` | `#7A4A63` | `#E9B3D0` | Quiet accents, selected chips |
| `SemSuccess` | `#2F7D57` | `#7FD6A6` | Connected / done |
| `SemWarning` | `#8A5A00` | `#F3C14B` | Degraded |
| `SemDanger` | `#B5372A` | `#FFB4A8` | Errors, destructive |
| `SurfaceBase` | `#FBF7F8` | `#191114` | Opaque containers (QR/SAS backers) |
| `InkPrimary` | `#231A1D` | `#F0DEE2` | Fallback text where `.primary` isn't right |

Set app accent once: `.tint(Color("BrandMulberry"))`. On macOS, **text keeps SF semantic
colors** (`.primary`/`.secondary`/`.tertiary`) — brand enters through the accent tint and glass
tints, never by painting text mulberry. See §3 for how brand meets Liquid Glass.

---

## 2. Typography

Three roles, all **freely licensable for commercial shipping**. We deliberately avoid
Inter / Space Grotesk (the "safe" AI faces) for a pairing with real character.

| Role | Typeface | License | Why |
|---|---|---|---|
| **Display / heading** | **Fraunces** (variable soft-serif) | **OFL 1.1** | A modern soft-serif with optical sizing and a gentle "SOFT/WONK" wobble — reads *hand-made preserve-label*, warm and premium, without being the generic high-contrast Didone. Used with restraint (onboarding hero, screen titles). |
| **Body / UI** | **Hanken Grotesk** | **OFL 1.1** | Friendly humanist grotesque; neutral enough for dense UI, warm enough to sit under Fraunces. Not Inter. |
| **Mono / code** | **JetBrains Mono** | **OFL 1.1** | Unambiguous digits (slashed zero) and true tabular figures — right for the SAS code, IP addresses, fingerprints. |

**Per-platform reality**

- **Android:** bundle **Fraunces** (display) + **Hanken Grotesk** (body) + **JetBrains Mono**
  (code) as app fonts. Ship the *static* weights you use (not the full variable file) to keep
  the APK small. Wire into a `Typography` with the roles below.
- **macOS:** use **SF Pro** natively for body/title/label (it's what Mac users expect and it's
  free with the platform) and **SF Mono** for incidental technical text. Bundle **Fraunces**
  *only* for the onboarding display titles, and bundle **JetBrains Mono** for the **SAS code
  specifically**, so the six digits look byte-identical on phone and Mac during a compare — a
  small, deliberate trust cue. Everything else stays SF.

**Type scale** (Major-Third-ish; px / line-height; maps to M3 role → iOS style)

| Token | Size/LH | Face | M3 role | iOS style |
|---|---|---|---|---|
| Display L | 57 / 64 | Fraunces 600 | displayLarge | (custom, Fraunces) |
| Display M | 45 / 52 | Fraunces 600 | displayMedium | `.largeTitle` |
| Display S | 36 / 44 | Fraunces 600 | displaySmall | `.title` |
| Headline L | 32 / 40 | Fraunces 550 | headlineLarge | `.title` |
| Headline M | 28 / 36 | Fraunces 550 | headlineMedium | `.title2` |
| Headline S | 24 / 32 | Fraunces 550 | headlineSmall | `.title3` |
| Title L | 22 / 28 | Hanken 600 / SF semibold | titleLarge | `.headline` |
| Title M | 16 / 24 | Hanken 600 / SF semibold | titleMedium | `.headline` |
| Body L | 16 / 24 | Hanken 400 / SF regular | bodyLarge | `.body` |
| Body M | 14 / 20 | Hanken 400 / SF regular | bodyMedium | `.subheadline` |
| Label L/M | 14/20 · 12/16 | Hanken 500 / SF medium | labelLarge/Medium | `.footnote`/`.caption` |
| **SAS code** | **44 / 48, +2 tracking** | **JetBrains Mono 600, tabular** | (custom) | (custom, JetBrains Mono) |

Weights: Fraunces optical size high, weight 550–600, SOFT ≈ 40, WONK 0 (restrained). Hanken
400/500/600. JetBrains Mono 500–700. Headings sentence case (matches the copy voice already in
the app: "Does this match the code on your Mac?").

---

## 3. Shape, elevation & material

### 3.1 Corner-radius scale (deliberate, not "rounded-lg on everything")

| Token | Radius | Applied to |
|---|---|---|
| xs | 4 | chips' inner marks, focus rings |
| sm | 8 | text fields, small controls |
| md | 12 | buttons |
| lg | 16 | cards, list rows |
| xl | 20 | the QR / SAS containers |
| 2xl | 28 | the onboarding glass card (Mac) / hero sheet |
| full | 999 | pills: status chips, the primary CTA on Android |

Rationale: preserve is soft, so the family leans rounded — but with a *scale*, so hierarchy
reads through radius (a 12 button inside a 16 card inside a 28 sheet), not a single flat
radius on everything.

### 3.2 Android — Material 3 tonal surfaces

- Convey elevation with **tonal `surfaceContainer` roles, not drop shadows.** The plum-biased
  neutrals mean raised surfaces warm slightly as they rise (Lowest → Highest above).
- Containers use the low-chroma **`primaryContainer` (mulberry tint)** / **`secondaryContainer`
  (apricot tint)** — brand present as a *tint of a surface*, never a slab of full-saturation
  brand.
- **Dynamic color OFF.** Ship the fixed scheme so every phone shows Compote's identity.
- Shadows only where M3 expects them (menus, dialogs, FAB), kept soft.

### 3.3 macOS — Liquid Glass

- Glass is the material; **brand enters as a glass *tint*, applied sparingly**:
  `Glass.regular.tint(Color("BrandMulberry"))` on the primary action / the onboarding card
  accent — not on every surface. Most glass stays untinted `.regular`.
- Primary action = `.buttonStyle(.glassProminent)` tinted mulberry; secondary = `.glass`.
- **Trust surfaces opt out of glass:** the QR and SAS keep their **opaque** backers (already
  implemented in `ShowCodeView` — keep exactly that). Never let translucency wash out modules
  or digits.
- macOS 15 fallback already present (`.regularMaterial`); the tint should degrade to a hairline
  brand-tinted border there.

### 3.4 One family, honestly

The two platforms share **the same hues, the same radius scale, the same three type roles, and
the same Seam moment.** They differ in *material*: Android expresses depth with **tonal fills**,
macOS with **tinted translucency**. We do **not** fake glass on Android or fake tonal elevation
on Mac — the resemblance is in palette/type/shape/motion, not in pretending the materials match.

---

## 4. Iconography

- **Rounded symbol sets on both platforms** for family resemblance: **SF Symbols** (regular/
  rounded weight) on macOS, **Material Symbols Rounded** on Android. Consistent optical weight,
  ~2px stroke feel.
- Line-based, not filled, except for state dots and the connection indicator.
- The connection indicator is **shape + color, never color alone** (accessibility): each state
  has a distinct glyph *and* a distinct hue.

| State (`ConnectionState`) | Glyph (current SF) | Color | Motion |
|---|---|---|---|
| `connected` | `checkmark.circle.fill` | Basil + Seam underline | settle-in once |
| `connecting` | `arrow.triangle.2.circlepath.circle` | Mulberry↔Apricot | slow two-tone "stir" rotation |
| `pairedOffline` | `pause.circle.fill` | N-40 (muted) | none |
| `degraded` | `exclamationmark.triangle.fill` | Honey (warning) | none |
| `unpaired` | `circle.dashed` | N-40 (muted) | none |

---

## 5. Motion

Quiet by default; **one orchestrated moment.**

- **The pairing blend (the signature moment):** on confirmed pairing, the phone's Mulberry mark
  and the Mac's Apricot mark travel toward center and **fuse into the Coral Seam** as the
  "Paired" / "Connected" state resolves. One deliberate ~600–800 ms ease; this is the payoff of
  the whole flow and the literal picture of the product.
- **Connecting "stir":** the menu-bar/indicator connecting state uses a slow two-tone rotation
  (mulberry into apricot) — subtle, ambient, ≤ 1 rotation / 1.5 s.
- **Everything else:** 180–260 ms standard easing, no bounce, no scattered flourishes.
- **`prefers-reduced-motion` / Reduce Motion:** the blend becomes a **crossfade to the Seam**
  (no travel), the stir becomes a static two-tone dot. Never gate meaning on motion.

---

## 6. Copy voice (already good — keep it)

The existing strings are on-voice: plain, active, from the user's side of the screen
("Show a new code", "Does this match the code on your Mac?", "Everything stays on your local
network"). Keep that register everywhere the polish touches. Errors direct, never apologize;
empty states invite action.

---

## 7. Secondary variant (only if the user wants it)

The primary direction is warm/jewel. A defensible **cooler secondary variant** exists if the
user finds the warm palette too "food-y" for a utility: swap Apricot's role-partner for a
**Quince green-gold** (`#6E7B2E` light / `#C9D68A` dark) as the "Mac side," making the Seam a
**gold-green → mulberry** merge. It keeps the two-fruit story and stays off the purple/blue
default, but reads more "software." Noted only as an option — the warm direction is the
recommendation.

---

## 8. What implementers get, at a glance

- **Android:** fixed M3 `ColorScheme` (light+dark, §1.3) with dynamic color off; `CompoteColors`
  extension for Seam/success/warning; `Typography` from §2; radius scale §3.1; Material Symbols
  Rounded. Bundle Fraunces/Hanken/JetBrains Mono statics.
- **macOS:** Asset-catalog colors (§1.4); app `.tint(BrandMulberry)`; glass tinting rules §3.3;
  SF Pro + bundled Fraunces (onboarding titles) + JetBrains Mono (SAS); SF Symbols rounded.
- **Both:** the Seam is reserved for the union moment; trust surfaces stay opaque; reduced
  motion respected.

> Verify final tokens against a WCAG AA contrast checker before shipping — the values here are
> tuned for AA on their intended pairings, but container tones should be re-checked once the
> full tonal ramp is generated from the seeds.
