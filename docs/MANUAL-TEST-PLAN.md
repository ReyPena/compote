# Compote — Manual Test Plan & Checklist (v1.0.0-beta.1)

**Purpose.** End-to-end manual verification of the whole app on real hardware before the beta.
Work top to bottom; each case has **steps**, **expected**, and a checkbox. Mark `[x]` pass, `[!]` fail (write a
note), `[~]` blocked/skipped. The last column of each section maps the case to existing automated coverage
(Maestro `.maestro/*.yaml`, the interop rig `tools/interop/run-interop.sh`, or platform self-tests) so you can
extend the e2e where a gap is noted.

**Legend.** 📱 = do on the Android phone · 🖥️ = do on the Mac · 🔒 = privacy/security assertion · 🤖 = has
automated coverage · ⚠️ = automation gap (add e2e here).

---

## 0. Setup & builds

Environment: one real Android phone (the `full` sideload flavor — it carries SMS) + one Mac, on the **same
Wi-Fi** to start. Have a second network/hotspot available for the liveness + USB tests. See `docs/RELEASE.md`
for build/signing.

- [ ] **0.1** 🖥️ Build & launch the macOS app (Debug first): `xcodebuild -scheme Compote -project macos/Compote/Compote.xcodeproj -configuration Debug build`, run the `.app`. Menu-bar icon appears.
- [ ] **0.2** 📱 Build & install the `full` **debug** APK: `cd android && ./gradlew :app:installFullDebug`. App launches to onboarding.
- [ ] **0.3** 🖥️📱 Build the **release** artifacts once (`tools/release/build-android.sh`, `tools/release/package-macos.sh`) and confirm both **assemble** (signing may be ad-hoc/unsigned locally). Version shows **1.0.0-beta.1** in the Mac About screen and the Android app info.
- [ ] **0.4** 🔒 Confirm the app icon (both platforms) and the Mac menu-bar template icon render correctly in light AND dark.

---

## 1. Discovery & pairing

| # | Steps | Expected | Cov |
|---|-------|----------|-----|
| 1.1 | 🖥️ Open the Mac app fresh (no remembered device). 📱 Open the phone app, start pairing. | The Mac appears in the phone's device list by its **real name** (not a GUID). | 🤖 `pairing-*` |
| 1.2 | 📱 Choose **Scan QR**. 🖥️ The Mac shows a QR. Scan it. | Pairing completes; both land on the connected/success screen. No "code expired". | 🤖 `pairing-qr.yaml` |
| 1.3 | Repeat but use **SAS** (numeric). | 📱 and 🖥️ show the **same** 6-digit code; confirming on both pairs. | 🤖 `pairing-sas.yaml` |
| 1.4 | During SAS, 📱 confirm but 🖥️ **reject** (or mismatch the code). | Pairing aborts cleanly; no pin written either side; can retry. | 🤖 `pairing-reject.yaml` |
| 1.5 | 🔒 Let a QR token sit unused > its TTL, then scan. | Rejected as expired; a fresh QR works. | ⚠️ add e2e |
| 1.6 | 🔒 After pairing, force a new identity on one side (reinstall/regenerate) and reconnect. | Hard reject (identity changed) — never a silent re-pair. | 🤖 `pairing-identity-changed.yaml` |

---

## 2. Connected experience

- [ ] **2.1** 🖥️ After pairing, the Mac shows the **Connected** screen (not stuck on "You're paired"): phone **maker/model**, **battery %**, and a capabilities/"what your phone shares" panel.
- [ ] **2.2** 🖥️ The Connected screen has **Done** and **Disconnect**; Disconnect shows a **confirm** popup.
- [ ] **2.3** 🖥️ The header shows the live status pill (green connected) and the transport badge (Wi-Fi).
- [ ] **2.4** 📱 The phone shows an equivalent connected state.
- [ ] **2.5** 🖥️ Battery % updates over time / on change. Cov: 🤖 interop Phase B (battery round-trip).

---

## 3. Disconnect · remembered devices · auto-reconnect · Forget

| # | Steps | Expected | Cov |
|---|-------|----------|-----|
| 3.1 | 🖥️ Disconnect (confirm). | Session ends; the device is still **remembered** (paired, offline). Not back to onboarding. | 🤖 `connected-disconnect.yaml` |
| 3.2 | Quit & relaunch **both** apps on the same Wi-Fi. | Both **skip onboarding**, show the remembered device, and **auto-reconnect** to Connected (no re-pair). | 🤖 `relaunch-reconnect.yaml` |
| 3.3 | Relaunch when the peer is **absent** (other app closed). | Shows "<name> · offline" with a **Reconnect** action; reconnect succeeds when the peer returns. | 🤖 `relaunch-reconnect.yaml` |
| 3.4 | 🔒 **Forget** the device (confirm). | Unpairs (pin removed) → back to onboarding; reconnect is impossible without re-pairing. | ⚠️ extend |
| 3.5 | 🔒 After Forget, confirm any received file/photo **`.part`** partials are purged (nothing left in the app scratch/cache). | No leftover partials. | 🤖 self-test (part sweep) |

---

## 4. Connection watcher / liveness

- [ ] **4.1** While connected over Wi-Fi, 📱 turn off Wi-Fi (or leave range). Within a short, bounded time **both** apps reset to **paired-offline** (the Mac does NOT stay stuck "connected"). 🖥️
- [ ] **4.2** 📱 Rejoin Wi-Fi → auto-reconnect to Connected. ⚠️ add e2e (liveness).

---

## 5. Permission / capability toggles

The phone's **Features/Permissions** screen has one toggle per capability: Notifications, Messages, Contacts,
Files, Photos, Clipboard. Cov: 🤖 `permissions-toggle.yaml` (extend per-capability).

- [ ] **5.1** 📱 Turn ON one capability → it requests **only** that permission; on grant it becomes active and the 🖥️ shares panel reflects it.
- [ ] **5.2** 🔒 Turn ON Notifications only, leave Messages OFF → the Mac sees notifications active, messages inactive (independent).
- [ ] **5.3** 📱 Turn a capability OFF → the Mac reflects it inactive; that feature's data stops flowing.
- [ ] **5.4** 🔒 Deny/revoke a permission in Android Settings while ON → on resume the toggle reflects denied; capability not advertised (no over-claim).
- [ ] **5.5** 🖥️ From the Mac shares panel, request a capability that's off → 📱 the phone **prompts** you to enable it (Mac-triggered ask); it never auto-enables. 🔒
- [ ] **5.6** 🔒 Battery/ping stay active regardless of toggles.

---

## 6. Feature plugins

For **every** plugin: 🔒 confirm content flows only while connected + the capability is ON; turning the toggle
OFF stops it; nothing sensitive appears in logs (`adb logcat` / Console.app spot-check). All plugin↔wire parity
is covered by interop rig Phases D–G 🤖; **on-device UX is an automation gap ⚠️ — prime candidates for new e2e.**

### 6.1 Notifications (phone → Mac)
- [ ] Post a notification on 📱 (e.g. a message) → it **mirrors** on 🖥️ (app name, title, text).
- [ ] Dismiss it on 📱 → disappears on 🖥️. Dismiss on 🖥️ → cancels on 📱.
- [ ] 🔒 Ongoing/foreground-service/low-importance/own-app notifications are filtered out; content not logged.

### 6.2 Clipboard (bidirectional, text)
- [ ] 📱 (Compote foreground) copy text → 🖥️ clipboard updates. 🖥️ copy → 📱 clipboard updates (paste to verify).
- [ ] Confirm the honest UI note about Android foreground-only clipboard.
- [ ] 🔒 No echo loop; oversize text skipped; clipboard text not logged/persisted.

### 6.3 Files (bidirectional)
- [ ] 📱 Share a file via **"Send to Mac"** (share sheet / picker) → 🖥️ receives it into **~/Downloads** with a progress bar; opens correctly (bytes intact).
- [ ] 🖥️ **Drag a file** onto the Connected screen drop zone (or "Send file…") → 📱 receives it into **Downloads**.
- [ ] Cancel mid-transfer (each direction) → clean stop, no partial file at the destination.
- [ ] 🔒 Send a file with a nasty name (`../../evil`, very long name) → saved safely as a plain name in the destination folder, no path escape.
- [ ] 🔒 A very large / no-space transfer is declined gracefully (no disk fill). Cov: 🤖 rig Phase D.

### 6.4 Photos (phone → Mac browse + download)
- [ ] 🖥️ Open the **Photos** gallery → thumbnails load (lazy grid); scroll pages more; **videos** show a badge + duration.
- [ ] 🖥️ Tap a photo/video → downloads the **original** to ~/Downloads (verified bytes).
- [ ] 🔒 With `photos` OFF the gallery is empty/inert. Videos appear only with the video permission granted. Cov: 🤖 rig Phase E.

### 6.5 Messages / SMS (`full` flavor only)
- [ ] 🖥️ Open **Messages** → conversation list (name/snippet/time/unread), newest first; open a thread (bubbles).
- [ ] 🖥️ Compose & **send** an SMS → sends from 📱 (verify on the phone); bubble goes sending→sent.
- [ ] 📱 Receive a new SMS → appears live on 🖥️ in the thread.
- [ ] 🔒 **Play-flavor check:** install the `play` flavor → the Messages capability is **unavailable** (no SMS permission requested, gate `verifyPlayHasNoSms` green). Cov: 🤖 rig Phase F + gradle gate.
- [ ] 🔒 SMS bodies/addresses not logged; not persisted in plaintext.

### 6.6 Contacts (phone → Mac browse + search)
- [ ] 🖥️ Open **Contacts** → alphabetical sectioned list; **search** filters by name/number/email/org; tap → detail (all phones/emails/org, avatar or monogram).
- [ ] 🔒 With `contacts` OFF the list is empty/inert; contact data not logged/persisted. Cov: 🤖 rig Phase G.

---

## 7. Connectivity (Wi-Fi + USB MVP)

- [ ] **7.1** Wi-Fi: everything above already exercises Wi-Fi. Confirm large file/photo transfers complete over Wi-Fi.
- [ ] **7.2** 📱 Enable **USB tethering** (the app's "Connect over USB" card deep-links you to the setting — it honestly cannot enable it for you). Connect the USB cable.
- [ ] **7.3** 🖥️ The Mac detects the USB link and **connects over USB**; the transport badge shows **"over USB"**.
- [ ] **7.4** With both Wi-Fi and USB up, the Mac **prefers USB**; a file transfer runs over it.
- [ ] **7.5** Unplug USB → falls back to **Wi-Fi** without a full re-pair; the session survives or cleanly reconnects.
- [ ] **7.6** 🔒 USB uses the same pinned trust — no re-pair prompt appears when connecting over USB. ⚠️ add e2e (USB needs hardware; not Maestro-drivable).

---

## 8. Security & release-build verification 🔒

- [ ] **8.1** **R8 crypto path (critical):** install the `fullRelease` (R8-minified) APK on the phone and complete a **full pairing + live session** (cert generation → pinned TLS 1.3 handshake → battery/ping round-trip → one plugin action). Confirms no ProGuard keep stripped the crypto. *(Launch-only smoke does not reach this.)*
- [ ] **8.2** Confirm the Mac release `.app` runs (hardened runtime); if you have a Developer ID, run the `NOTARIZE=1` packaging path and staple.
- [ ] **8.3** **Updater:** in Settings › About → **Check for Updates**. With the real `repositorySlug` set and a newer GitHub release published as a **non-prerelease** (per `RELEASE.md`), it detects the update and opens the download; offline → a friendly "check failed", never a crash.
- [ ] **8.4** 🔒 Spot-check no plaintext at rest: after using notifications/clipboard/SMS/contacts, confirm no plaintext cache files of that content on either device (in-memory only).
- [ ] **8.5** 🔒 Confirm no secrets in the repo (`keystore.properties`, keys) — `git status` clean, `.gitignore` covers them.

---

## 9. Appearance, theme & polish

- [ ] **9.1** 🖥️📱 Settings theme toggle: **Light / Dark / System** all apply correctly; frosted-glass identity intact. Cov: 🤖 `appearance.yaml`.
- [ ] **9.2** 🖥️ MenuBarExtra: connection indicator reflects state; Settings, About (with version), Quit all work.
- [ ] **9.3** Cross-check the built UI against `docs/superpowers/designs/*.png` for regressions.

---

## 10. Regression sweep

- [ ] **10.1** Run the interop rig: `./tools/interop/run-interop.sh` → **A–G all PASS** (protocol/crypto parity).
- [ ] **10.2** Run the Maestro suite on the emulator: `.maestro/*.yaml` green.
- [ ] **10.3** macOS self-tests (`--*-selftest` flags) and `swift test` green; Android `./gradlew testFullDebugUnitTest` green.
- [ ] **10.4** Pair → use every plugin in one session → Disconnect → relaunch → auto-reconnect → Forget: no crashes, no stuck states, no leaks.

---

## Appendix — automated coverage map & gaps to fill

**Have automation:** pairing QR/SAS/reject/identity-changed, connected-disconnect, relaunch-reconnect,
permissions-toggle, appearance (Maestro); protocol/crypto + all six plugins' wire round-trips (interop rig
Phases A–G); macOS per-screen self-tests; Android unit tests; SMS play-flavor gradle gate.

**Gaps to add as e2e (⚠️ above):** QR token expiry (1.5); Forget→unpair + partial purge (3.4/3.5); Wi-Fi-drop
liveness reset (4.x); per-capability toggle + Mac-triggered ask (5.x); **on-device plugin UX** for
notifications/clipboard/files/photos/SMS/contacts (6.x — the biggest gap, since the rig only proves the wire,
not the phone/Mac UI + real providers); USB connect/prefer/fallback (7.x, needs hardware). Prioritize 6.x and
the liveness reset for new Maestro/self-test flows.
