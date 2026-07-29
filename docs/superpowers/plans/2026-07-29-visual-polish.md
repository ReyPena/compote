# Plan: Visual Polish — apply the Compote identity to both apps

**Branch:** `feat/visual-polish` (off `main`). Identity APPROVED by user: **warm jewel palette + Fraunces display**.
**Design system:** `docs/superpowers/designs/compote-design-system.md` (palette light+dark, M3 role table + SwiftUI mapping, type scale, shapes, Blend-Seam signature). Preview: `compote-identity-preview.html`.

## Task A — Android: theme + fonts + apply (parallelizable)
Bundle the OFL fonts (Fraunces, Hanken Grotesk, JetBrains Mono), build a Material 3 theme (ColorScheme
light+dark from the palette, Typography with the faces, Shapes), dynamic color OFF, and apply across the
pairing screens (A1/D1/S1/S2/A7/hub + failure/recovery). SAS code in JetBrains Mono tabular; keep it on an
opaque high-contrast surface. Fix the WaitingScreen digit-by-digit a11y follow-up while here. Keep all 6
Maestro flows green (labels unchanged). Screenshots before/after.

## Task B — macOS: colors + fonts + apply + Blend Seam (parallelizable)
Add asset-catalog colors (light+dark) from the palette, bundle Fraunces (onboarding/headings) + JetBrains
Mono (SAS), body stays SF Pro. Apply across onboarding + pairing + MenuBarExtra, refining Liquid Glass use
per the system. Implement the **Blend Seam** signature at the union moment (pairing success / connected) —
restrained, not wallpaper. SAS/QR stay opaque. Screenshots.

## Task C — review + merge
Impartial review: identity applied faithfully (palette/type/shape both platforms), contrast/legibility on
trust surfaces preserved (WCAG on SAS/QR), a11y intact, Android Maestro still green, macOS builds + tests,
font licenses (OFL/Apache) vendored with license files, no regressions. Merge `--no-ff`. Screenshots to user.

## Out of scope
Real-peer wiring; further motion/animation beyond the Seam; icon/app-icon design (note if the app icon
should be a follow-up).

## Tracked follow-ups (from whole-branch review — none blocked merge)
- **Live macOS visual pass:** the ImageRenderer snapshots show button/glass/SF-Symbol washouts (offscreen
  limitation, not live-app defects). Do one on-device visual confirmation when Screen Recording is available.
- **Font subsetting:** both apps ship full variable TTFs (~680 KB Android / Fraunces+JBMono macOS). Subset/
  static-weight pass to trim APK/bundle before release (not urgent).
- **App icon:** still the platform default — design the Compote app icon (Mulberry/Seam motif) as a follow-up.
