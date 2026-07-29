# Plan: Android Pairing UI

**Branch:** `feat/android-pairing-ui` (off `main`)
**Design:** `docs/superpowers/designs/2026-07-28-pairing-ui.md` + wireframes (artifact). Spec §7.1/§7.3/§7.9.
**Goal:** Build the Android (scanner/initiator) pairing UI as real Compose screens driven by the
already-merged pairing protocol (`:core:transport` `Pairing`/`Connection.establishOrPair`/`Sas`/`QrToken`),
verified end-to-end on `emulator-5554` via Maestro — without needing a Mac yet.

**No-Mac strategy:** the app pairs against an **in-process loopback responder** (reuse the
`TransportSelfTest` TLS-loopback pattern: a second `DeviceIdentity` + `Pairing.responder` on a
background thread over a 127.0.0.1 socket). The app is the genuine initiator; the loopback peer plays
the Mac. This makes the SAS derivation, the commit-then-reveal choreography, and two-sided pinning
REAL and Maestro-drivable on-device. A real Mac peer swaps in later behind the same ViewModel.

## Task 1 — Pairing nav + SAS happy path (the verifiable core)
Compose nav graph + `PairingViewModel`. Screens: **A1** Welcome (Scan QR primary / Enter code
secondary), **D1** discovery (against loopback peer), **S1** SAS confirm (grouped 6-digit code, equal-
weight Confirm/Reject, digit-by-digit content description per §7.9), **S2** waiting-for-Mac, **A7**
paired. The ViewModel runs `Connection.establishOrPair` as initiator against the in-process responder
(off main thread), surfaces `PendingPairing.sasCode` to S1, and `confirm()`/`reject()` drive the
result; on both-ACCEPT → pin → A7. Make pairing the launch destination; keep the existing
self-tests reachable behind a debug route and UPDATE/relocate `.maestro/self-test.yaml` so CI stays
green. New `.maestro/pairing-sas.yaml`: launch → A1 → "Enter code instead" → S1 shows a 6-digit code
→ Confirm → assert "Paired". Review gate.

## Task 2 — Failure + recovery states
**F1** code-expired, **FR** codes-didn't-match (reject path), **F3** identity-changed ("Forget & pair
again", never silent re-TOFU), timeout. **T** device-not-found troubleshooter (same-network / VPN /
AP-isolation detected, add-by-IP last rung) surfacing after ~10–15s empty discovery. Drive each via
the loopback peer returning the matching `PairingResult`/injected condition. Maestro coverage for the
reject + identity-changed paths. Review gate.

## Task 3 — QR path (scanner + camera)
**A2** in-context camera priming, **A3** scanner screen (CameraX/ML Kit or equivalent). Camera-deny →
graceful fall back to SAS (not a wall). Since the emulator has no Mac QR to scan, add a dev/test
inject hook that feeds a `compote://pair?...` payload built from the loopback peer's identity
(fingerprint+token+endpoint) → `QrToken.parse` → dial → fingerprint match → pin (no digit compare).
Maestro drives the injected-QR happy path. Keep camera libs behind the `full`/debug path; watch APK
size. Review gate.

## Task 4 — Permission status hub (A8)
Resumable grant-at-first-use hub (§7.3): notifications-on-Mac, messages/SMS, battery/ping (granted),
reliability/battery-opt (optional); reflects revocations; skippable. Target for the Mac's future
"fix on phone" deep link. Review gate.

## Task 5 — Whole-branch review + merge
Impartial review (nav correctness, no-false-pin through the UI path, a11y content descriptions on the
SAS code + equal-weight actions, Maestro flows non-vacuous, self-test CI preserved). Merge `--no-ff`.

## Tracked follow-ups (from whole-branch review — none blocked the loopback-milestone merge)
- **Before first RELEASE build (must-fix):** gate all dev scaffolding behind `BuildConfig.DEBUG` /
  a debug source set — `LoopbackPairing`, `DevScenariosScreen`, the "Developer self-tests" route, and
  the dev buttons on Welcome. NOTE the entanglement: today even the "production" `onEnterCodeInstead`
  drives the loopback, because **no real peer transport is wired into the app yet**. So this gating
  lands together with the **real-peer wiring** (mDNS/`NsdManager` discovery + dial into
  `establishOrPair` against a real Mac) — a future sub-project alongside the macOS UI. Until then the
  release build's pairing is intentionally non-functional and should be hidden.
- **QR real-dial robustness:** `QrInitiator.dial` socket has no connect/read timeout and
  `QrPairingScreen` has no cancel; a hung real endpoint blocks the single io thread and the watchdog
  can't close it (only bites a real Mac). Add timeout + cancel with the real-peer wiring.
- **a11y:** `WaitingScreen` (S2) shows the SAS code without the digit-by-digit contentDescription that
  S1 has — TalkBack reads it as one number. Add it (matters for the low-vision two-screen case).
- **Test coverage:** add a Maestro flow for QR-fingerprint-mismatch (currently unit-test only), F1
  timeout, and T no-peer. Verify CI actually runs the `.maestro/` suite.
- **APK size:** ABI split / app-bundle (or thin ML Kit variant) before release — bundled model adds
  ~25MB to the universal APK (~5–6MB per-device).
- **Persisted revoked-state:** `notificationsEverGranted` is VM-scoped (lost on process death), so the
  REVOKED-vs-NOT_YET distinction doesn't survive — persist if the Mac "fix on phone" deep link needs it.
- **F3 "Forget" lands on D1, not A1** (design) — minor; decide during real-peer wiring.

## Out of scope
Real Mac-peer pairing (arrives with the macOS UI sub-project — MenuBarExtra + Liquid Glass per
`compote-macos-ui-requirements`); real mDNS discovery over LAN (manual matrix); high-fidelity visual
polish (wireframe → Material 3 theming pass can be its own step).
