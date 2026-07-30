# Plan: Permission / capability toggles + Mac-triggered asks

**Branch:** `feat/permission-toggles` (off `main`)
**Why (user):** a control center on the phone where each capability — Notifications, Messages, Contacts,
Files, Photos, Clipboard — is an independent toggle: turning it on requests ONLY that permission and
gates whether that capability is advertised/active to the Mac (so Notifications-on / Messages-off works).
Plus: the Mac can request a capability → the phone prompts you to grant it (spec §7.3, "triggered from
the Mac"). This is the framework every plugin plugs into.

## Task 1 — Protocol (additive)
`proto/compote.proto` + `PROTOCOL.md`: add
- `CapabilityUpdate { repeated string capabilities }` — phone → Mac, sent on connect + whenever toggles
  change, so the Mac reflects live enabled capabilities (beyond the static handshake `Identity` caps).
- `CapabilityRequest { string capability }` — Mac → phone, "please enable capability X" → phone surfaces
  the permission prompt.
Define the canonical capability ids: `notifications`, `messages`, `contacts`, `files`, `photos`,
`clipboard`, plus existing `battery`/`ping`. Regen Java+Swift; `:core:protocol:compileKotlin` green.

## Task 2 — Android: toggle control center (TDD)
A **Features / Permissions** screen (reachable from Settings + the connected screen): one row per
capability with a toggle. Turning ON requests that Android permission:
- Notifications → notification-access (`NotificationListenerService` enable via Settings deep link).
- Messages → `READ_SMS`/`RECEIVE_SMS` (runtime; full/sideload only — gate behind a flavor/build check).
- Contacts → `READ_CONTACTS`. Files → `READ_MEDIA_*`/storage. Photos → `READ_MEDIA_IMAGES/VIDEO`.
- Clipboard → no special perm (app-level enable).
Only when granted → add the capability to what's advertised (Identity outgoing on next connect AND a
live `CapabilityUpdate`), and the feature becomes active. Toggle OFF → stop advertising + send
`CapabilityUpdate`. Reflect granted/denied/revoked live (re-check on resume). Handle inbound
`CapabilityRequest` (from the Mac) → foreground + prompt for that capability. Persist toggle intent.
Battery/ping stay on. TDD the pure capability-state logic + the permission→advertise gating.

## Task 3 — macOS: interactive "what your phone shares" (TDD/self-test)
The Connected screen's shares panel becomes interactive: each capability shows Active / Off / "ask to
enable"; a control sends a `CapabilityRequest` to the phone; the panel reflects the phone's live
`CapabilityUpdate`. Keep it read-only-accurate (never claim a capability the phone hasn't confirmed).

## Task 4 — architect review + whole-branch review + merge
Oversight: a capability is only advertised/active when its permission is actually granted (no
over-claim); Messages/SMS gating (Play-policy) is correct; no capability grants trust or bypasses
pairing; toggle state persists + re-checks on resume; both build + tests + interop/Maestro green. Update
interop (CapabilityUpdate/Request round-trip) + a Maestro toggle flow (emulator). Merge `--no-ff`.

## Out of scope
The actual plugin behaviors behind each capability (Notifications first, then the rest) — separate
sub-projects that plug into these toggles. USB. Release-prep.
