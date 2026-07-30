# Plan: Notifications plugin (phone → Mac mirroring)

**Branch:** `feat/notifications` (off `main`)
**Gated by:** the `notifications` capability toggle (notification-access granted on the phone). Only
mirrors when the toggle is on + access granted + the capability negotiated.

## Task 1 — Protocol (additive)
`proto/compote.proto` + `PROTOCOL.md`, new Envelope oneof bodies:
- `Notification { string key; string app_name; string package_name; string title; string text;
  int64 posted_at_ms; bool dismissible; string category }` — phone → Mac (posted/updated).
- `NotificationRemoved { string key }` — phone → Mac (removed/dismissed on phone).
- `NotificationAction { string key; Action action }` with `enum Action { UNSPECIFIED, DISMISS }` —
  Mac → phone (dismiss from the Mac → phone cancels it). (Reply/actions = future.)
Icons deferred (app name only) to keep frames small. Document privacy: notification CONTENT is sensitive
(SMS/2FA/message previews) — flows only over the encrypted session, only when the capability is enabled;
Mac SHOULD NOT persist plaintext beyond what's needed to display (no plaintext cache DB). Regen Java+Swift.

## Task 2 — Android: capture + send + dismiss (TDD)
Flesh out `CompoteNotificationListenerService` (currently no-op): when notification-access granted AND
the `notifications` capability enabled, map `StatusBarNotification` (onNotificationPosted/Removed) →
`Notification`/`NotificationRemoved` and send over the session. Filter out ongoing/foreground-service/
group-summary/low-importance + our own app. Handle inbound `NotificationAction{DISMISS}` → `cancelNotification(key)`.
Respect the toggle live (stop mirroring when toggled off / access revoked). Pure mapping + filter logic
unit-tested. No leak (unregister on stop). Sensitive: don't log notification text.

## Task 3 — macOS: receive + display + dismiss (TDD/self-test)
Route inbound `Notification`/`NotificationRemoved` in `LiveSession`. Request macOS notification permission
(UserNotifications) and post a native `UNNotificationRequest` per mirrored notification (title/body/app),
remove on `NotificationRemoved`; dismissing on the Mac (or an action) sends `NotificationAction{DISMISS}`
→ phone cancels. Also surface an in-app recent-notifications list on the Connected screen. Don't persist
plaintext beyond the live display. Neutral-glass styling. Only when `notifications` capability is active.

## Task 4 — architect review + whole-branch review + merge
Oversight: mirrors ONLY when toggle+access+capability all true (no leak of notifications when off);
content stays on the encrypted session + not persisted in plaintext; dismiss round-trips; filters sane;
no PII in logs; builds/tests + interop (Notification round-trip) + a Maestro/self-test. Merge `--no-ff`.
Feed the notification at-rest/privacy handling into the tracked security-review pass.

## Out of scope
Notification actions/replies beyond dismiss; icon transfer; the other plugins (clipboard/files/etc. next).
