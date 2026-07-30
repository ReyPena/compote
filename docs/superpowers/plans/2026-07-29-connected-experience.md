# Plan: Connected experience (post-pairing) + Disconnect

**Branch:** `feat/connected-experience` (off `main`)
**Trigger:** user manual test — QR pairing works, but the Mac stays stuck on "You're paired," and the
Mac should show a proper Connected screen with the phone's info + a Disconnect (confirm) button.

## Goal
After a successful pair, both apps keep a persistent control session open; the **Mac shows a Connected
home screen** (its main window) with the phone's device info (name, maker, model, battery, connection
status) + a permissions/capabilities summary, a **Disconnect** button (confirm dialog) and **Done**
(→ menu-bar steady state). Fix the Mac not advancing off the paired screen. Add basic **liveness**
(link drops → paired-offline). Design per the neutral-glass system; make it look good.

## Task 1 — Protocol: device metadata + battery (source of truth)
`proto/compote.proto` + `PROTOCOL.md`: extend `Identity` (additive fields) with `display_name`,
`manufacturer`, `model` (so the Mac gets static device info at the pairing handshake). Confirm/define
`Battery` fields (`percentage` 0–100, `charging` bool, maybe `low` / `time`). Add a capability id for
battery reporting if not present. Regen Java-lite + Swift; `:core:protocol:compileKotlin` green.

## Task 2 — Android: report info + battery, persistent session, disconnect
- Populate the outgoing `Identity` with `display_name` (user/device name), `manufacturer`
  (`Build.MANUFACTURER`), `model` (`Build.MODEL`), deviceType=PHONE.
- After pairing, KEEP the session open (control channel) and send `Battery` reports via `BatteryManager`
  (initial + on ACTION_BATTERY_CHANGED, throttled). Use the `:core:session` PacketRouter/Plugin layer.
- **Disconnect**: an action that cleanly tears down the live session (stays paired) → local state
  paired-offline; plus keep Forget/unpair separate. On the phone's connected/paired screen, ensure the
  "done"/continue + a disconnect affordance behave sanely.
- Liveness: detect session drop → reflect not-connected; attempt reconnect when possible.

## Task 3 — macOS: Connected screen (pretty) + session + disconnect + liveness + fix stuck
- **Fix the stuck screen**: on pair success (both-confirmed / QR auto-pin) the onboarding advances to a
  **Connected home screen** (the main window), not stuck on "You're paired."
- **Connected screen** (neutral-glass, make it pretty): phone **name** + **maker/model** (from Identity),
  **battery** %/charging (from `Battery` reports, live), **connection status** (green Connected /
  gray paired-offline), and a **"What <phone> shares"** panel = negotiated capabilities/permissions
  (battery, ping now; notifications/SMS/files as "not yet"/coming). A **Disconnect** button that opens a
  **confirmation dialog** ("Disconnect from <phone>?") → ends the live session (stays paired), and a
  **Done** that collapses to the menu bar. (Keep Forget/re-pair reachable too.)
- Keep the session open post-pair (control channel) to receive battery/identity; drive `AppState` from
  it so the MenuBarExtra indicator + this screen reflect **live** state.
- **Liveness**: `NWConnection` drop / heartbeat timeout → AppState paired-offline (indicator + screen
  update); reconnect on reappearance.

## Task 4 — review + merge + rebuild + retest
Impartial review (no false pin/connect; session teardown leak-free; disconnect confirm; liveness resets
state; a11y; neutral-glass fidelity). Merge `--no-ff`. Rebuild `dist/Compote.app` + the APKs; reinstall
on the phone; user retests. Screenshots of the Connected screen (light+dark) for review.

## Out of scope
The actual feature plugins behind the capabilities (clipboard/notifications/files/photos/SMS/contacts);
USB-tethering (next MVP item); remote/relay.
