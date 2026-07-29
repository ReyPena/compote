# Plan: macOS Pairing UI (displayer/responder) + app target

**Branch:** `feat/macos-pairing-ui` (off `main`)
**Design:** `docs/superpowers/designs/2026-07-28-pairing-ui.md` (macOS screens M1–M7, S1′, MB, recovery) +
addendum (Liquid Glass + MenuBarExtra). Requirements memory: `compote-macos-ui-requirements`.
**Goal:** Build the macOS app (which does not exist yet — only the `CompoteProtocol`/`CompoteTransport`
SPM libs do) as a SwiftUI app on **Liquid Glass** with a **MenuBarExtra** (connection indicator +
Settings/About-with-version/Quit), and the pairing displayer flow, driven by the merged pairing
protocol against an in-process loopback initiator (mirrors the Android loopback milestone — no phone
needed yet). Not Maestro-drivable; verify via build + XCTest/unit + launch + screenshot.

**Toolchain:** Xcode 26.4.1 / Swift 6.3, targets macOS 15+/26. Depends on the existing SPM packages.

## Task 1 — App target + MenuBarExtra + Liquid Glass grounding
FIRST: pull the CURRENT SwiftUI Liquid Glass APIs from Apple docs (via context7 / Apple developer
docs) — `glassEffect`, `GlassEffectContainer`, `.buttonStyle(.glass)`/`.glassProminent`, `MenuBarExtra`,
scene/window materials — don't rely on memory. Then create the macOS app (`macos/Compote/` Xcode
project, or an SPM app target) — SwiftUI `App` depending on `CompoteProtocol` + `CompoteTransport` — with:
- a **`MenuBarExtra`** whose icon reflects `ConnectionState` (connected/paired-offline/connecting/degraded)
  and a menu: status line, **Settings…**, **About Compote** (version from `CFBundleShortVersionString`),
  quick-action placeholders, **Quit**. (If left-click-popover vs right-click-menu split is wanted, note
  the `NSStatusItem` bridge; indicator + Settings/About/Quit required either way.)
- a `Window`/onboarding scene shell rendered on Liquid Glass.
Verify: `xcodebuild` builds; launch the app; screenshot the MenuBarExtra menu + the window. Review gate.

## Task 2 — Onboarding: M1 welcome → M2 Local-Network priming → M3 show-the-code
Liquid Glass surfaces per design. M2 primes the Local-Network prompt BEFORE discovery (§7.2). M3
displays the QR (`QrToken.build` from the app's own identity) + the SAS code + this Mac's address as
the no-camera fallback + a token-expiry countdown ("Show a new code" refresh). `PolicyDenied` handled
(MR1 banner, deep link). Review gate.

## Task 3 — Responder pairing + choreography + success/recovery
Drive `Connection.establishOrPair` as RESPONDER against an in-process loopback initiator. **S1′
choreography:** the Mac's Confirm/Reject stay **disabled + announced** ("confirm on your phone first")
until the initiator commits, then enable with a VoiceOver announcement + focus move (the commit-then-
reveal ordering — §7.9 two-screen low-vision case). QR path: fingerprint/token verify → pin, no digit
compare. Success **M6** ("here's what lives where") + **M7** FileVault-off notice (non-blocking).
Recovery: **MR1** Local-Network-off, **MR2** identity-changed ("Forget & pair again", never silent
re-TOFU). Connection-doctor T′ (§5.7). No false pin (pin only on real two-sided PINNED / QR match).
Accessibility parity with Android. Review gate.

## Task 4 — MenuBarExtra steady state wired to real state
The indicator + status line reflect the live `ConnectionState`; menu quick actions (open window,
send file placeholder, clipboard placeholder); About panel shows the real version. Review gate.

## Task 5 — Whole-branch review + merge
Impartial review: no false-pin path in the Swift responder UI; Liquid Glass applied correctly
(contrast preserved on the SAS code per HIG); MenuBarExtra indicator + Settings/About-with-version/Quit
present; a11y (disabled-announced choreography, digit-by-digit SAS); loopback/dev scaffolding
debug-gated; builds clean. Merge `--no-ff`. Screenshots for user review.

## Out of scope (later)
Real phone↔Mac pairing over LAN (needs real mDNS discovery + dial on both sides — a dedicated
"real-peer wiring" sub-project that also gates the Android + Mac dev scaffolding behind debug and adds
the QR dial timeout). Menu-bar quick actions' real functionality (files/clipboard) = plugin sub-projects.
High-fidelity visual polish pass beyond Liquid Glass adoption.

## Tracked follow-ups (from whole-branch review — none blocked the loopback-milestone merge)
- **M3 fallback SAS is demonstrative (must-fix before a real phone):** `OnboardingModel.demonstrativeSas`
  shows a RANDOM 6-digit code on the show-the-code screen (no peer connects during display). No
  false-pin risk (pinning is protocol-side, fails closed on mismatch), but a real user comparing
  digits would see a bogus number. Replace with the real two-sided derivation (or hide the no-camera
  fallback until a peer is mid-handshake) — lands with real-peer wiring.
- **Loopback teardown runs synchronously on @MainActor** (`LoopbackPairing.teardown` `wait(timeout:.now()+3)`)
  → up-to-3s main-thread stall on abnormal mid-handshake cancel (DEBUG-only). Move off-main with the
  real session.
- **Snapshot EnvironmentKeys ungated** (`compoteForceMaterialGlass`/`compoteSnapshotMode`) — dead in
  Release (default false), only set by DEBUG snapshot; tidy behind `#if DEBUG` if desired.
- **No XCTest target for the app glue** — AppState/loopback verified via argument-gated in-process
  self-tests (`--appstate-selftest`/`--loopback-selftest`); protocol XCTests live in the SPM package.
  Add a real XCTest target if wanted.
- **Session-liveness** (`connected` vs `paired-offline`) is coarse (loopback pair ⇒ live);
  `peerWentOffline()` exists + tested but has no live caller until real-peer wiring.
