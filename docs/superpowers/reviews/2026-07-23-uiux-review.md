# UI/UX Review: Tandem — Android ⇄ macOS Companion App Design Doc

**Reviewer stance:** Independent, impartial (uiux-designer subagent). Did not author this design.
**Document reviewed:** `docs/superpowers/specs/2026-07-22-android-mac-companion-design.md`

**Summary of overall impression:** This is a technically well-researched document with genuinely strong constraint analysis (constraints #2, #3, #4, #6 show real homework). But it is architecture-heavy and UX-starved: Section 6 is roughly 15 lines for a product whose own doc names pairing "the make-or-break moment." The error-handling section (5.4) defines *system* states well but almost never maps them to *user-facing* states. Accessibility is absent entirely. The doc as written cannot be handed to a designer or front-end implementer without a substantial UX addendum — and pairing UX is needed for M1, the first milestone.

---

## 1. Pairing flow

**What's sound:** The v8 SAS short-code verification on both screens is the right trust model and is genuinely more usable than fingerprint comparison. TOFU + automatic reconnection ("one-time, then invisible") is the correct promise. The doc correctly anticipates that multicast discovery is unreliable (5.2).

**Findings:**

**1.1 — HIGH — Only the happy path is designed.** "Open both apps → device appears → tap → same code → confirm" has five implicit failure points and none has a designed state:
- *Device not found.* The doc's own protocol section admits mDNS is flaky on home APs and adds "manual add-by-IP fallback" — but add-by-IP appears nowhere in the UX section. The pairing screen needs a progressive "Can't see your phone?" path after ~10–15s of empty results: same-network check, VPN detection, AP/client-isolation and guest-network explanation, then add-by-IP as the final rung.
- *Different Wi-Fi/VLAN.* Both apps know their own subnet. The troubleshooter should *detect* "you're on 192.168.1.x, nothing found — are both devices on the same network?" rather than making the user diagnose it.
- *Code mismatch.* Spec must define: a "codes don't match" action on both screens, plain-language explanation, and a clean retry. Also acknowledge the known SAS weakness: users blindly tap "match." The code must be the dominant element, with confirm/reject given equal visual weight.
- *Timeout / phone locked.* On Android the incoming pair request surfaces as a notification; if the phone is locked or the notification missed, the request times out. Define the timeout, countdown affordance, and retry path.
- *Simultaneous initiation.* Both screens show a device list — who taps first? Designate a canonical flow (either side may initiate; the receiving side shows a full-screen/sheet incoming-pair request when foregrounded).

**1.2 — HIGH — Re-pairing after certificate change is undesigned.** Phone factory reset, app reinstall, or Mac Keychain reset breaks TOFU pinning. Undesigned, it manifests as "it just stopped working forever." Spec must define a "This device's identity has changed" state on both platforms: name the previous pairing, explain why (reinstall/reset common; interception rare), and offer "Forget and pair again" — never silent retry loops, never a raw TLS error.

**1.3 — HIGH — The macOS Local Network prompt must be sequenced *into* pairing, not just handled as an error.** The prompt fires the first time the app browses — during first-run pairing. If the user reflexively denies it, discovery is silently empty. First-run should: explain the upcoming system prompt *before* triggering the browse, then verify the grant, then show the device list. Priming before scary system prompts measurably improves grant rates.

**1.4 — MEDIUM — "QR" appears as one word with no design.** Done right (Mac displays a QR encoding IP+port+cert fingerprint; phone scans → direct connect, discovery bypassed), this is the *best* answer to discovery failure. Done vaguely, it's scope creep. Specify or cut.

**1.5 — MEDIUM — Interop pairing degrades the flow and the doc doesn't say how.** v7 peers don't support the SAS code — pairing against stock kdeconnect-android may show a code on one side and nothing on the other. The UX must detect protocol version and adapt the instructions.

---

## 2. Android permissions checklist wizard

**What's sound:** A checklist that explains each grant and deep-links to it is the right skeleton. Per-plugin toggles imply per-permission granularity. Flavor-splitting SMS is handled at the right layer.

**Findings:**

**2.1 — HIGH — No sequencing strategy; an upfront wall of scary grants maximizes drop-off.** Recommend **grant-at-first-use** — pairing requires only the minimum (POST_NOTIFICATIONS + CDM); every other grant is requested when its feature is first touched, ideally *from the Mac side* ("Notifications need permission on your phone — we've opened the right screen there"). The checklist then serves as a *status hub* (granted / not yet / revoked), not a gate. Users grant notification access more willingly after they've seen pairing work.

**2.2 — HIGH — Restricted Settings (Android 13+ sideload) needs an in-app guided flow, not documentation.** The wizard must: detect the blocked state, show illustrated step-by-step guidance with exact menu names for the user's OS version, deep-link to App info, and re-check on return. This path is exactly where the F-Droid flavor's most valuable users live.

**2.3 — HIGH — Notification access needs pre-permission priming.** The system dialog is the scariest consent in Android. An in-app screen immediately before it must state what is actually done — mirrored only to your paired Mac, LAN-only, TLS-encrypted, no cloud, per-app filtering available. The no-cloud architecture is a trust asset; the wizard is where to spend it.

**2.4 — HIGH — Battery-optimization exemption / OEM app-killers are unaddressed.** Samsung/Xiaomi/OnePlus/Huawei killers will terminate the link; the user experiences "Tandem randomly disconnects." The checklist needs an optional "reliability" step: ignore-battery-optimizations request, OEM-specific guidance (dontkillmyapp-style), and detection of Android's "pause app activity if unused" auto-revocation.

**2.5 — MEDIUM — The wizard must be resumable and regression-aware.** Persistent per-item state, skip on every step, re-entry from settings, and surfacing *revocations* — which also becomes the phone-side landing target for the Mac's "needs attention on phone."

---

## 3. macOS surface split (menu bar vs main window)

**What's sound:** The split is right and HIG-consistent: ambient/glanceable state and one-tap actions in the `MenuBarExtra`; content browsing in a real window with sidebar navigation. Manually managing Settings around the macOS 26 `SettingsLink` bug shows attention to detail.

**Findings:**

**3.1 — HIGH — No path from popover to main window is specified, and the app's activation policy is undefined.** Menu-bar-only (`LSUIElement`) or Dock icon? If menu-bar-only, the main window's only entrances are through the popover, and the doc never lists one. Define: an explicit "Open Tandem" affordance plus direct-to-section entries, standard `Cmd+,` for Settings, and window restoration behavior.

**3.2 — MEDIUM — Drag-to-send onto the menu bar icon is a hidden accelerator being treated as the primary file UX.** Keep it, but add discoverable paths: a visible drop zone in the popover and main window, a "Send file…" menu item/shortcut (also serves keyboard users), ideally a Finder Share-menu extension, and a one-time first-connection hint.

**3.3 — MEDIUM — "Clipboard push" needs user-facing language and placement thinking.** Label it "Send clipboard to phone," ideally with a preview snippet of what will be sent (also a privacy guardrail).

**3.4 — LOW — Notifications as a sidebar section duplicates native mirroring; define its role** (history/triage view — defensible, but say what it's *for*).

**3.5 — MEDIUM — Where does pairing live on the Mac?** Menu bar apps have a first-launch problem: nothing visibly happens except a new tiny icon. Spec a real onboarding window on first launch, hosting Local Network priming and device discovery.

---

## 4. Clipboard asymmetry

**What's sound:** The constraint is real and the QS-tile + notification-action design is the correct (only) Android-compliant answer. Not pretending to bidirectional sync is honest engineering.

**Findings:**

**4.1 — HIGH — The asymmetry will read as broken unless both UIs actively frame it.** Required mitigations:
- Mac popover clipboard row shows direction explicitly: "Mac → phone: automatic" and "Phone → Mac: tap 'Send clipboard' on your phone," with a "(Android privacy rule)" note. The Mac UI must offer **no pull/request affordance** — a dead button teaches "broken."
- Onboarding moment on Android that prompts adding the QS tile via `StatusBarManager.requestAddTileService()` (API 33+) — without the prompt most users never install the tile.
- Feedback loop on receipt: a quiet macOS confirmation ("Clipboard received from Pixel — ⌘V to paste").

**4.2 — MEDIUM — Tile/notification action naming.** "Send clipboard to Mac" — verb-first, destination-explicit. Ambiguous labels on a QS tile will be misread as a toggle.

**4.3 — HIGH — Automatic Mac→phone clipboard is a privacy trap.** Everything copied on the Mac — including passwords — is transmitted and lands in the phone's clipboard history. Commit to: excluding concealed/transient pasteboard types (`org.nspasteboard.ConcealedType` and friends), a user-visible toggle for auto-send, and onboarding disclosure.

---

## 5. Degraded / disconnected states

**What's sound:** The per-device state machine is the right backbone; "per-feature 'needs attention on phone' rather than failing silently" is exactly the right principle; the `PolicyDenied` inline banner is right.

**Findings:**

**5.1 — HIGH — System states are defined; their UI mappings are not.** The spec needs a state-to-surface table: for each state (offline, degraded, permission-revoked, transfer-failed, identity-changed), what the menu bar icon shows, what the popover shows, what the main window shows, and whether a macOS notification fires. The menu bar icon is template/monochrome — state must be encoded by symbol variant, never color alone.

**5.2 — MEDIUM — "Needs attention on phone" should be actionable.** The Mac banner should carry a "Fix on phone" action that sends a packet opening the phone's permissions checklist at the offending item. When the phone is offline, degrade to instructions only.

**5.3 — HIGH — No noise budget is defined.** Commit to rules: reconnects and routine disconnects are *always* silent (passive icon state only); a disconnect surfaces actively only when it interrupts a user-initiated action; transfers notify once per batch on completion/failure, never per file; progress lives in the popover, not in notifications.

**5.4 — MEDIUM — Offline behavior of cached content is unspecified.** When offline, Messages/Photos/Contacts render cached content read-only with a passive "Offline — showing cached data as of [time]" indicator, and composition disabled with explanation (or queued-send — say which).

**5.5 — LOW — The Android persistent notification's degraded-state behavior is unspecified.** Minimum-importance, silent, reflects state in-place, never re-alerting on state flaps.

---

## 6. Accessibility

**6.1 — HIGH — The spec contains zero accessibility content.** Minimum commitments:

- **Pairing code:** large type, grouped digits, VoiceOver/TalkBack reads grouped digits, never color-dependent, confirm/reject clearly labeled for screen readers on both devices.
- **Mac keyboard access:** full keyboard operability of popover and main window; `MenuBarExtra` `.window` style has known keyboard-focus quirks — own the testing burden. Every drag interaction requires a keyboard-reachable equivalent. Standard shortcuts.
- **VoiceOver/TalkBack:** labels for all icon-only quick actions, meaningful state announcements, transfer progress exposed via accessibility APIs.
- **Contrast and type:** WCAG 2.1 AA on both platforms — Material 3 dynamic color does **not** guarantee AA pairs; validate generated schemes. Font scaling supported; layouts tested at 200%.
- **Touch/click targets:** 48dp minimum on Android including QS tile and notification actions.
- **Reduced motion** honored; dark mode verified on both platforms.
- Add accessibility passes to the test plan (currently covers OS-version paths only).

---

## 7. Gaps not covered by the above

**7.1 — HIGH — No first-run/onboarding design at all.** Mac first-launch window (menu-bar apps are invisible on launch) sequencing Local Network priming → discovery → pairing → "here's what lives where"; Android first-launch sequencing pairing before the permissions checklist (value before asks).

**7.2 — MEDIUM — Multi-device is architecturally supported and UX-unaddressed.** Even if v1 supports one phone, the spec must *say so* and define pairing-a-second-device behavior. If multiple: device switcher in popover; Mac→phones clipboard fan-out needs a deliberate decision. Also one phone paired to two Macs affects clipboard/notification routing.

**7.3 — HIGH — Notification mirroring will be a firehose without per-app filtering.** Spec must include: per-app include/exclude configurable *from the Mac*; "mute this app" action reachable from a mirrored notification; sensible defaults; explicit Focus/DND stance. This is the single most likely reason users disable the flagship M2 feature.

**7.4 — MEDIUM — Empty and initial-sync states.** Skeleton/progress states with expectation-setting ("Syncing 3,200 messages…"), plus true empty states distinct from loading and from offline.

**7.5 — MEDIUM — Unpair/forget flow and data lifecycle.** Where unpair lives on each platform, confirmation copy, and cached personal data purged (or explicitly offered the choice) on unpair. Pairs with the identity-changed flow (1.2).

**7.6 — LOW — Play-flavor users will see a phantom Messages feature.** Per capability-hiding it will be hidden — spec a discoverable explainer ("Messages requires the F-Droid version of the phone app") or the flagship feature is invisible to Play users with no path to it.

**7.7 — LOW — Find-my-phone ring lacks its second half.** How the ring stops and that it must override silent mode need one spec sentence each.

---

## Verdict

**Needs-rework** — scoped to the UI/UX specification. The architecture, protocol choices, and platform-constraint research are strong and can proceed. But Section 6 is a sketch, not a spec: the flow the doc itself calls make-or-break has no failure states, accessibility is entirely absent, onboarding is absent, and the best error-handling principles in 5.4 stop short of UI definition. Pairing UX is on the critical path for **M1**, so this rework blocks the first milestone's UI work, not just later polish.

## Prioritized spec changes

1. **Rewrite the pairing section as a full flow spec** (blocks M1): both-sides screen sequence; failure states for device-not-found (progressive troubleshooter → add-by-IP), code mismatch, timeout/locked phone, simultaneous initiation; macOS Local Network priming sequenced *before* first browse; the **identity-changed / re-pair flow**; v7-interop degraded pairing. Define or cut the QR mechanism.
2. **Restructure the permissions wizard around grant-at-first-use** with the checklist as a resumable status hub; pre-permission priming for notification access; in-app guided Restricted Settings flow with state detection; battery-optimization/OEM-killer reliability step.
3. **Add an accessibility requirements section** covering pairing-code accessibility, Mac keyboard operability (keyboard alternative to every drag interaction), VoiceOver/TalkBack labeling, AA contrast including dynamic-color validation, type scaling, accessibility rows in the test matrix.
4. **Add a state-to-surface table and noise budget**: per state, what icon/popover/window/notification shows; silent reconnects; per-batch transfer notifications; offline read-only cached views; "Fix on phone" deep-link action.
5. **Add notification-mirroring filtering** — per-app controls configurable from the Mac, mute-from-notification, defaults strategy, Focus/DND stance.
6. **Specify the clipboard UX contract**: direction-explicit popover UI with no dead pull affordance, QS-tile install prompt via `requestAddTileService`, receipt confirmation on Mac, concealed-pasteboard exclusion + auto-send toggle.
7. **Define Mac app shell mechanics**: activation policy, popover→window navigation, `Cmd+,`, discoverable file-send paths beyond icon-drag.
8. **State the multi-device position**, and add unpair/forget with cache-purge, empty/initial-sync states, Play-flavor Messages explainer, and find-my-phone stop behavior.
