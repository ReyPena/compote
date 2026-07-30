# Plan: Messages / SMS plugin (phone → Mac mirror + send, flavor-gated)

**Branch:** `feat/sms` (off `main`). Gated by the `messages` capability toggle AND a **build flavor**.
**Play-policy constraint (normative):** `READ_SMS`/`RECEIVE_SMS`/`SEND_SMS` are restricted permissions on Google Play — an app needs to be the default SMS handler or pass a Permissions Declaration to use them. Compote is a companion, not a default SMS app, so **SMS ships in the sideload/`full` flavor ONLY**; the Play (`play`) flavor must not declare or reference the SMS permissions at all (manifest + code stripped by flavor). This is a hard release-gate.

## Task 1 — Protocol (additive) + product-flavor scaffold
`proto/compote.proto` + `PROTOCOL.md` (next free numbers after photos' 33-37):
- `SmsConversation { string thread_id; string address; string display_name; string snippet; int64 date_ms; int32 unread_count }` — a conversation summary.
- `SmsConversationList { repeated SmsConversation conversations; string next_cursor }` — phone → Mac (paged).
- `SmsMessage { string id; string thread_id; string address; string body; int64 date_ms; bool inbound; int32 status }` (status: sending/sent/failed/received).
- `SmsThread { string thread_id; repeated SmsMessage messages; string next_cursor }` — phone → Mac (paged within a thread).
- Requests (Mac → phone): `SmsConversationsRequest { int32 limit; string cursor }`, `SmsThreadRequest { string thread_id; int32 limit; string cursor }`, `SmsSendRequest { string thread_id; string address; string body; string client_ref }`, and `SmsSendResult { string client_ref; string id; bool ok; string error }` (phone → Mac).
- Live: `SmsIncoming { SmsMessage message }` — phone → Mac push on a new SMS (when the toggle + flavor allow).
Document: `messages` gating, the **flavor** gate, MMS out of scope (text SMS MVP; note media deferred), size/paging caps, and the strong PRIVACY note (SMS bodies + 2FA codes are HIGHLY sensitive → encrypted session only, no plaintext at-rest cache, no bodies in logs).
**Also in Task 1:** add Android product flavors (dimension `distribution`: `play` vs `full`) to `android/app/build.gradle.kts` if not present; put SMS permissions + the SMS code/manifest entries in `src/full/` only. Regen Java+Swift; `:core:protocol:compileKotlin` green; BOTH flavors assemble (`assemblePlayDebug` has NO SMS perm in the merged manifest; `assembleFullDebug` does).

## Task 2 — Android: read + send + live receive (TDD, `full` flavor only)
`SmsPlugin` (in `src/full/`; gated on `messages` enabled + `READ_SMS`/`RECEIVE_SMS`/`SEND_SMS` granted + connected):
- On `SmsConversationsRequest` → query `Telephony.Threads`/`Sms.Conversations` (paged, most-recent-first) → `SmsConversationList` (resolve contact display names via the contacts provider if `contacts` is granted, else address only).
- On `SmsThreadRequest` → query `content://sms` for that thread (paged) → `SmsThread`.
- On `SmsSendRequest` → `SmsManager.sendTextMessage` (multipart for long), report `SmsSendResult` (client_ref echoed), and mirror the sent row.
- Live: a `BroadcastReceiver` (`SMS_RECEIVED`) → on the toggle + flavor → push `SmsIncoming`. Respect the toggle live (unregister when off). Pure mapping/paging logic unit-tested; NEVER log message bodies/addresses; no plaintext cache.
- The Play flavor provides a **stub** `SmsPlugin` that advertises nothing (so shared code compiles) — the capability is simply unavailable there, and the toggle row is hidden/disabled with an honest explanation.

## Task 3 — macOS: conversation list + thread view + compose (TDD/self-test)
- A **Messages** screen from the Connected screen: conversation list (name/snippet/time/unread), tap → thread view (bubbles, inbound/outbound, timestamps), a compose box → `SmsSendRequest` with a `client_ref`, reflect `SmsSendResult` (sending→sent/failed) + live `SmsIncoming`. Paged (infinite scroll). Neutral-glass styling; iMessage-like but clearly SMS.
- Gated on the `messages` capability (never render if the phone hasn't confirmed it — which the Play flavor never will). In-memory only; no plaintext persistence of message content. Self-test: list→thread→send round-trip + incoming push; gated-off inert.
- Screenshot (light/dark) → `docs/superpowers/designs/sms-macos-{light,dark}.png`.

## Task 4 — architect review + whole-branch review + merge
Oversight: **flavor gate correct** (Play merged manifest has ZERO SMS permissions; no SMS class referenced from the Play flavor — grep-proven) — this is an automatic must-fix if violated (Play policy / store rejection risk); capability+permission gating (no message data when off/denied); bodies + addresses are HIGHLY sensitive → encrypted session, no plaintext at-rest, no PII/bodies in logs; send path can't be abused (Mac-driven, capability-gated, rate-sane); MMS-out-of-scope documented honestly; builds/tests (both flavors) + interop (Sms* round-trip) + self-test. Merge `--no-ff`. Feed SMS at-rest/permission/flavor handling into the security-review pass.

## Out of scope
MMS/RCS/group-media; being the default SMS handler; the Play flavor exposing SMS at all; contacts plugin (separate, though names cross-reference it); USB.
