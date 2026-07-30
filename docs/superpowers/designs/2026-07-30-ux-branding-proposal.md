# Compote — UX review, brand color & icon proposal (v1)

**Method.** (1) Heuristic screen-by-screen review of both apps against the current screenshots in
`docs/superpowers/designs/`, judged for a **non-technical user's** confidence/clarity; (2) the `ui-ux-pro-max`
design-system pass for this product category; (3) sourced competitive + color research
(`2026-07-30 research brief`, 15 products). This doc is the PROPOSAL — it goes to our designer for review, then
becomes an implementation plan.

---

## Part A — UX findings (severity-ranked)

### High — erodes trust or leaks developer UI to end users
- **A1. 🚫 emoji used as the "waiting" status on the Mac pairing screen** (`reskin-macos-m3-showcode`). A red
  "no-entry" glyph sits next to *"Waiting for your phone…"* and again as a filled **yellow bar with a 🚫**. A
  prohibition sign next to "waiting" reads as *blocked/error* — the opposite of the calm, reassuring state this
  moment needs, and it's the highest-anxiety screen in the app (first-run pairing). Also violates the "no emoji
  as icons" rule. **Fix:** a neutral pulsing dot / indeterminate progress in **amber** (not red-circle) + plain
  text "Waiting for your phone…"; the countdown stays.
- **A2. Developer affordances visible in primary flows.** Android welcome (`reskin-android-a1`) lists
  **"Developer self-tests"** and **"Developer: pairing scenarios"** as menu items; the Mac show-code screen shows
  **"DEBUG — simulate a phone: SAS pair / QR pair / Reject / Identity changed."** A non-technical user must never
  see these. **Fix:** verify all are strictly `BuildConfig.DEBUG` / `#if DEBUG` gated and absent from release
  builds (a release-build screenshot audit).

### Medium
- **A3. `reys-macbook-pro.local:0`** on the pairing screen — the `:0` ephemeral-port artifact looks broken to a
  layperson. **Fix:** hide the port, or drop the raw hostname in favor of the friendly device name only.
- **A4. Connected hub: Disconnect and Done are equal-weight filled dark buttons** (`connected-macos`). A
  reversible action shouldn't visually match the primary. **Fix:** Done = primary (teal, see Part B); Disconnect
  = secondary (tinted/outline); "Forget this device" stays as the low-emphasis destructive text link (good).
- **A5. Feature discoverability.** The "What your phone shares" rows ARE the entry points to Messages / Photos /
  Contacts / Files, but nothing signals they're tappable (no chevron, hover, or affordance). Non-technical users
  may never find the plugins. **Fix:** add a chevron + hover/pressed state to each *active* row; grey/disable
  rows whose capability is off with a "Turn on in Settings" hint.
- **A6. Permission-toggle rationale.** Each capability toggle should state *why* it needs the permission
  ("Messages — read & send SMS from your Mac") so granting feels safe. Verify on `FeaturesScreen`.

### Low / polish
- **A7.** Large empty regions on some phone screens (Appearance, Welcome) — center/tighten the content column.
- **A8.** Serif display (Fraunces) is premium and differentiating but editorial for a utility — **keep** as a
  deliberate brand signal; just confirm it never hurts scannability at small sizes (it doesn't in review).
- **A9.** Audit for any other emoji-as-icon usage; standardize on SF Symbols (macOS) / vector assets (Android).

### What's already good (keep)
Clean single-column onboarding with honest copy ("no account, no cloud"); the Connected hub's battery ring +
status pill; the iMessage-style Messages layout (green outbound, monogram avatars, unread badges); the Photos
grid with video badges; the tidy menu-bar menu; consistent frosted-glass system + Light/Dark/System.

---

## Part B — Brand color

**Recommendation: introduce a single brand color — "Signal Teal" — as an accent ON the existing neutral frosted
glass (NOT a repaint).** Two independent analyses converge on teal: the category color is the trusted-blue
family (KDE Connect #3DAEE9, Phone Link #0078D4, Samsung, Intel, AirDrop, Quick Share — 9/15 products blue),
with **green as the secondary "connected/active/sync-success" cue** (Pushbullet, LocalSend, Warpinator). **Teal
blends both** and steps off the crowded corporate-blue center owned by Microsoft/Apple, differentiating Compote
while staying unmistakably "connectivity/trust." It also harmonizes with the green status system already in the
app and with the name (*Compote = distinct things blended into one* → a "merge" story).

### Tokens (proposed)
| Role | Light | Dark | Notes |
|---|---|---|---|
| **Brand / Primary** | `#0E9AAE` | `#3ECEDF` | "Signal Teal." Mid-cyan-teal. Between the ui-ux pick `#0D9488` (greener) and research `#14B5C9` (cyaner). |
| **Primary text-on / small glyphs (AA)** | `#0E7C8C` | `#7FE0EC` | Darker/lighter variants that hit 4.5:1 for text + menu-bar template tint. |
| **Primary action (CTA fill)** | `#0E7C8C` | `#127E90` | Replaces the slate `#2B3440` fill for the ONE primary action per screen (Get started, Done, Send). White text = AA. |
| **Neutral ink / secondary CTA** | slate `#2B3440` | `#C4CDD9` | Keep slate as ink + secondary/outline buttons. |
| **Surfaces** | frosted neutral (unchanged) | frosted neutral | Bias the grays a hair cool (toward teal) so neutrals read *chosen*, not default. |
| **Status — connected/success** | green `#1E9E4F` | `#34C759` | Keep green for the binary connection pill + success checks. |
| **Status — connecting/degraded** | amber `#B8791A` | `#F5A623` | Unchanged. |
| **Status — error/destructive** | red `#C0392B` | `#FF6B5D` | Unchanged. |
| **Warm accent (sparingly)** | `#D9762E` | `#E8934A` | A warm amber "compote" note for the notification/attention pip and the icon seam glint — never a primary. |

### The teal-vs-green tension (decide with the designer)
Teal (brand) and green (connected) sit near each other. Proposed rule to avoid overload:
- **Green = only the literal connection state** (the "Connected" pill, success checkmarks, battery "charging").
- **Teal = brand + primary actions + interactive accents** ("Active" capability labels, links, progress bars,
  selection, focus rings, the Photos/selection highlights). This *reduces* green usage vs today and gives the
  brand a consistent interactive color.
This keeps the two colors doing distinct jobs (green = state, teal = brand/interaction). Accessibility: all
text/background pairs above target ≥4.5:1; the teal CTA uses the darker `#0E7C8C`.

---

## Part C — Icon (Mac app · Android adaptive · menu-bar)

**Concept "Merge" (recommended).** Two rounded forms — one **portrait** (phone), one **landscape** (Mac) —
overlapping and **fusing into one continuous surface**; the overlap is a brighter teal **seam** with a faint
warm-amber glint. It says *two devices become one continuous experience* AND encodes the name (*blend/preserve
of distinct things into one*). This is an **evolution of the current mark** (already "two overlapping frosted
rounded squares with a luminous seam"), not a throwaway — we recolor it teal and tune the two forms to read
phone + Mac. Concept SVGs: `icon/concepts/merge-app.svg`, `icon/concepts/merge-menubar.svg`.

- **macOS app icon** — teal-gradient forms on the macOS squircle: near-white frosted tile (light-forward, since
  macOS icons render on both), subtle top-light, the seam a lighter cyan with the amber glint; consistent optical
  margins per the macOS icon grid. 1024→16px set.
- **Android adaptive icon** — foreground = the two fusing forms (centered in the 66dp safe zone of 108dp),
  background = a soft teal→deep-teal wash (or frosted neutral with a teal seam); **monochrome layer** = the mark
  as a single silhouette for themed icons.
- **Menu-bar (template)** — the fused-forms **silhouette as one solid monochrome shape** (macOS strips color from
  templates), legible at 16px; the live connection state stays conveyed by the existing per-state SF Symbol/tint
  (green connected / gray offline / amber connecting) so status is never carried by color alone.

**Fallbacks for the designer to weigh:** **"Bridge/Link"** — two nodes joined by an arc that reads as a subtle
"C" (simplest, most literal "connect," best at 16px) — `icon/concepts/bridge-app.svg`; and a warmer, more
abstract **"Preserve"** direction (two petal forms fusing) if we want to lean into the name — noted as higher
risk (less obviously "connectivity").

---

## Open questions for the designer
1. Teal primary — confirm the exact hue (greener `#0D9488` ties tighter to the status-green; cyaner `#14B5C9`
   reads more "signal/connectivity"). Pick one and lock the token.
2. Teal-vs-green division of labor (Part B rule) — agree or propose an alternative.
3. Should the **primary CTA** become teal, or stay slate with teal reserved for brand/accent moments only?
4. Icon: **Merge** vs **Bridge** as the lead; how far to push the warm "compote" glint before it reads food.
5. Keep Fraunces serif for display, or move to a more "system/tech" face for a utility (A8)?
