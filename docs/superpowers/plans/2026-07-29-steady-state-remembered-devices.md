# Plan: Steady state & remembered devices (auto-reconnect on relaunch)

**Branch:** `feat/steady-state` (off `main`)
**Why:** user asked — reopening the apps should show the remembered device and auto-reconnect on the
same Wi-Fi (no re-pair), not re-run onboarding. Also closes the connected-experience review follow-ups:
Android post-pair screen lacked Forget/Reconnect (#2); macOS accepts a stray inbound while live (#3).

## Invariants (keep)
Pinned-cert trust persists (identity + FileTrustStore/Keychain). Reconnect re-adopts ONLY an
already-pinned+matching peer (never re-pair/TOFU). Disconnect keeps the pairing; Forget unpins.

## Task 1 — Android steady state (TDD)
- **Launch routing:** on start, if a device is paired (trust store / roster non-empty) → SKIP onboarding
  → go straight to a **Known-device / Connecting** screen and auto-reconnect: start discovery (NsdManager)
  + dial the resolved pinned peer (`PeerDial.reconnect`, `.ready`-only). Reachable → Connected; not found
  within timeout → **"<name> · offline"** with **Reconnect** (retry) + the device shown as remembered.
  First-run (no paired device) → onboarding as today.
- **Known-device screen affordances (#2):** on the paired/Connected + offline screens add **Forget**
  (unpin, confirm dialog → back to onboarding/welcome) and **Reconnect** (when offline). Keep Disconnect
  (live-link only) distinct.
- **Persist roster:** remember device display name + id + last-seen so the known device shows immediately
  (before reconnect completes). Use `:core:session` DeviceRoster + a small store.
- Tests: launch routing (paired → known-device, unpaired → onboarding); reconnect success → Connected;
  not-found → offline+Reconnect; Forget → unpin + onboarding; Reconnect re-adopts only pinned (no re-pair).

## Task 2 — macOS steady state (TDD)
- **Launch routing:** if paired → skip onboarding → Connected/Reconnecting (auto-reconnect via the
  listener + pinned trust); else onboarding. Offline → "<name> · offline" with Reconnect. (Mac is the
  responder/listener, so "reconnect" = keep listening + accept the pinned peer's re-dial; provide a
  manual re-check/Reconnect + show remembered device.)
- **Bound stray-inbound-while-live (#3):** while a live session is up (or during a known-device wait),
  an inbound from a non-pinned/unknown peer must not park `pairingInFlight` forever — bound it with a
  Mac-side pairing/accept timeout so it can't block legitimate reconnects. A pinned re-dial still takes
  `.ready` immediately.
- Tests/self-tests: launch routing; reconnect adopts only pinned; stray inbound is bounded (times out,
  doesn't block a subsequent pinned reconnect).

## Task 3 — architect review + whole-branch review + merge
software-architect oversight: no trust bypass (reconnect pinned-only, Forget unpins, Disconnect keeps),
launch routing correct both platforms, no leaks across relaunch/reconnect, bounded stray inbound, builds
+ tests + interop/Maestro green. Update Maestro (a "relaunch → auto-reconnect / known-device" flow on the
emulator loopback) + interop if useful. Merge `--no-ff`.

## Out of scope
Permission toggles (next sub-project); the plugins; USB.
