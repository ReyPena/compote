# Plan: UX fixes + brand refresh (teal accent, Merge icon, intuitiveness)

**Branch(es):** `feat/ux-p0`, then `feat/brand-p1`, then `feat/ux-p2` (off `main`). Follows the same SDD loop as
every other sub-project: plan → per-task TDD/self-test → architect + designer review → screenshot audit → merge
`--no-ff`. Source of truth for the design decisions: `docs/superpowers/designs/2026-07-30-ux-branding-proposal.md`
as **resolved by the designer review** (decisions locked below). Do NOT repaint surfaces or drop the neutral
frosted glass / Fraunces — accent only.

## Locked design decisions (from the designer review)
**Brand color — "Signal Teal", accent on neutral glass:**
| Token | Light | Dark | Use / contrast |
|---|---|---|---|
| Brand primary | `#0E9AAE` | `#3ECEDF` | brand fills/rings (non-text), selection |
| CTA fill | `#0E7C8C` | `#127E90` | the ONE primary button per screen, white text — **4.9:1 ✓** |
| Teal text / small glyphs | `#0B6E7C` | `#7FE0EC` | "Active" labels, links, icon glyphs — **5.4:1 ✓** |
| Dark-surface accent | — | `#3ECEDF` | ~8:1 ✓ |

**Teal-vs-green rule:** green (`#1E9E4F`/`#34C759`) = **connection state only** (Connected pill, battery
charging, success checks). **Move capability "Active" labels off green → teal.** SMS message bubbles **stay
green** (SMS convention, isolated context). Amber = connecting/degraded; red = error/destructive (unchanged).
**Primary CTA = teal** `#0E7C8C`; **Disconnect = secondary** (outline/slate), not an equal-weight filled button.
**Keep Fraunces** for display/H1 only; body stays system. Warm amber pip = notification-attention accent only.

**Icon — "Merge" leads** (evolves the existing two-overlapping-squares mark): two **distinct** teal tones
(phone `#0E7C8C`, Mac `#17A7BA`), the Mac form landscape with a screen inset + slim base so it reads as a
display beside the portrait phone (small camera cue), the overlap a **light knockout** (not a stripe), amber
reduced to a single large-size-only gloss, forms enlarged in the safe area. Concept SVGs (designer-revised):
`docs/superpowers/designs/icon/concepts/{merge-app,merge-menubar}.svg`. **Menu-bar:** monochrome silhouette
with a negative-space seam knockout; **if it still blobs at on-device 16px, fall back to the Bridge "C + two
dots" glyph** (`bridge-app.svg`). State always via tint + SF-Symbol swap, never color alone.

---

## P0 — pre-beta (cheap, high-impact intuitiveness + the teal token) — `feat/ux-p0`
1. **Kill the 🚫-as-status (A1, top fix).** macOS show-code (`ShowCodeView`): replace the 🚫 emoji + yellow
   bar-with-🚫 with a neutral **indeterminate progress / pulsing dot in amber** + plain "Waiting for your
   phone…"; keep the "new code in m:ss" countdown. Audit for any other emoji-as-icon and replace (SF Symbols /
   vector). TDD/self-test + updated screenshot.
2. **Gate all developer/DEBUG UI out of release (A2).** Verify Android "Developer self-tests" / "Developer:
   pairing scenarios" (`Onboarding\PairingScreens`) and the macOS "DEBUG — simulate a phone" strip are strictly
   `BuildConfig.DEBUG` / `#if DEBUG`. Add a **release-build screenshot audit** (a `fullRelease` + macOS Release
   capture) proving none appear. Any leak = fix.
3. **Friendly device identity (A3).** Pairing screen shows the **friendly name only** ("Rey's MacBook Pro");
   hide `host:port` / the `:0` artifact (keep the raw address behind the "Enter address instead" manual path).
4. **Teal token set + primary CTA + Disconnect secondary (Part B, A4).** Add the teal tokens to both design
   systems (Compose theme + SwiftUI tokens). Repaint the **one primary button per screen** teal `#0E7C8C`
   (Get started / Done / Send); make **Disconnect** a secondary outline; keep "Forget this device" as the
   low-emphasis red text link. Move capability **"Active" labels → teal**. Verify AA on every pair.
5. **Hub⇄plugin discoverability, pass 1 (A5 — raised to High).** On the Connected hub, make **active** capability
   rows clearly tappable entry points (chevron + hover/pressed) that open Messages/Photos/Contacts/Files;
   disabled rows show a muted "Turn on in Settings" hint. Add the active plugins to the **menu-bar menu**
   directly (not just "Open Compote"). 
6. **Minimal empty/loading state per plugin (missed item).** Blank Messages/Photos/Contacts windows must show a
   loading shimmer then a friendly empty state ("No messages yet") — never a blank window that reads as broken.

Review: designer + architect sign-off on the P0 screenshots (light+dark, both platforms) before merge.

## P1 — brand rollout — `feat/brand-p1`
7. **Finalize the Merge icon.** Produce the full sets from the revised concept: macOS `AppIcon.appiconset`
   (1024→16), Android adaptive (fg/bg + **monochrome**), and the menu-bar **template** — then **validate the
   menu-bar glyph at real 16px on-device**; if ambiguous, ship the Bridge C+dots template. Replace the current
   frosted-squares icon. Designer sign-off on the rendered sizes.
8. **Apply the teal accent system-wide.** Focus rings, selection, progress bars, links, the Photos selection
   highlight, toggles/switches "on" state → teal. Cool-bias the neutral grays a hair toward teal so they read
   chosen. Keep green strictly per the rule above.
9. **Permission-denied + reconnecting/disconnected states (missed items).** Per plugin: a clear
   "SMS is off on your phone — turn it on in Settings" recovery state (not an empty list); the hub clearly
   distinguishes **live vs reconnecting vs offline** (stale-data affordance) so mirrored data is never silently
   stale.

## P2 — polish — `feat/ux-p2`
10. Tighten empty phone columns (Welcome/Appearance) (A7). Warm amber pip for notification attention only.
    Don't preview OTP bodies in the Messages conversation list (privacy polish). Photos: a save-to-Mac + date
    affordance.

## Explicitly NOT doing (designer)
Repaint surfaces teal / drop neutral glass (user-mandated); drop Fraunces; ship `#0D9488` or `#14B5C9`-as-fill;
recolor SMS bubbles; push the amber glint hard.

## Verification (every task)
Compose + SwiftUI build green; unit/self-tests updated; **light + dark screenshots** on both platforms refreshed
under `docs/superpowers/designs/`; contrast re-checked (≥4.5:1 text); the interop rig is unaffected (pure UI).
Each branch: architect + designer review, then merge `--no-ff`. P0 is the pre-beta gate; P1/P2 can follow the
first beta.
