# Compote — Pairing Flow Design (Android scanner ⇄ macOS displayer)

**Date:** 2026-07-28
**Status:** Design for review — pre-implementation. Spec-faithful to `docs/superpowers/specs/2026-07-22-android-mac-companion-design.md` §5.3, §5.5, §5.7, §7.1–§7.3, §7.9.
**Companion artifact:** `pairing-wireframes.html` (self-contained wireframe deck, same directory).

> **Read me as steering material, not a final spec.** This proposes concrete screens, copy, actions, and transitions so the flow can be argued about before code exists. Where §7 was ambiguous I made a call and flagged it in §6 below. Nothing here changes the protocol — the QR path (endpoint + deviceId + cert-fingerprint + one-time token) and the SAS fallback (grouped 6-digit commit-then-reveal) are as built.

---

## 0. Roles, in one paragraph

The **Mac is the displayer / responder**: a menu-bar app that is invisible on launch, so first-run opens a real onboarding window that primes the Local-Network prompt, then advertises on `_compote._tcp` and shows a `compote://pair?...` QR (with the SAS code beneath it as the no-camera fallback). The **Android phone is the scanner / initiator**: it scans the QR (or, on the fallback path, discovers the Mac on the LAN and compares a code). Because **the dialer is always the TLS client** (§5.2), the phone dials the Mac in both paths — the phone is always the *initiator*. That single fact drives the SAS choreography in §3: **the initiator (phone) confirms first, the responder (Mac) confirms second.** It is not simultaneous, and the two screens are designed around that asymmetry rather than fighting it.

Two paths, one rule (§5.3): **QR is primary, SAS is the fallback, there is never a code-less mode.**

- **QR path** — phone scans the Mac's QR → the encoded cert-fingerprint is matched against the TLS handshake → pairs directly, **no digit comparison** (a stronger guarantee than a compared code, because it does not depend on a human actually checking digits). Discovery is bypassed entirely; the endpoint came from the QR.
- **SAS path** — no camera (or camera denied): the phone discovers the Mac on the LAN, both screens show the same grouped 6-digit code (e.g. `822 646`), and each user confirms or rejects.

---

## 1. Android screen-by-screen (Jetpack Compose / Material 3)

### A1 — Welcome / Pairing entry  *(pair before permission asks, §7.3)*
- **Layout:** App wordmark + one-line value promise. A hero illustration slot (phone ⇄ Mac). Primary button, secondary text button. No permission prompts yet — this screen deliberately precedes every ask except the ones pairing itself needs.
- **Copy:** Title "Connect your Mac." Body "Point your phone at the code on your Mac to pair. Everything stays on your local network — no account, no cloud."
- **Actions:** **Primary — "Scan QR code"** (→ A2). **Secondary — "Enter code instead"** (→ D1, the no-camera SAS path).
- **Transitions:** Scan → A2. Enter code → D1.
- **Why value-before-asks:** §7.3. The scariest Android grants (notification listener, SMS, contacts) are *not* here — they are grant-at-first-use later, from the permission hub (A8). The only permission pairing itself needs is the camera, and only if the user chooses the QR path.

### A2 — Camera permission priming *(in-context, at scan time)*
- **Layout:** Small explanatory sheet/screen immediately before the OS camera dialog. Icon, two-line rationale, single continue button; the system dialog fires on continue.
- **Copy:** "To scan the code on your Mac, Compote needs your camera. It's used only to read the pairing code — nothing is recorded or uploaded."
- **Actions:** **Primary — "Continue"** (→ OS dialog). If **granted** → A3. If **denied** → graceful fallback to **D1** (the SAS path), *not* a dead end. A one-line inline note appears: "No camera access — we'll pair with a code instead."
- **Why:** Priming a scary system prompt measurably lifts grant rates (§7.2 reasoning, applied to camera). Denial routing to SAS is the key resilience move — the no-camera fallback doubles as the camera-denied fallback.

### A3 — QR scanner
- **Layout:** Full-bleed camera preview, centered viewfinder reticle, a dim scrim outside it, one line of guidance under the reticle, and a persistent low-emphasis escape hatch.
- **Copy:** "Point at the QR code on your Mac." Escape hatch: text button "Can't scan? Enter code instead" (→ D1).
- **Actions:** Auto-detect on frame; on decode of a valid `compote://pair?...` payload → dial the encoded endpoint → **P (pairing in progress)**. Manual escape → D1.
- **Transitions:** Valid scan → P. Expired one-time token (see §6-F) → **F1 (code expired)**. Unreadable/foreign QR → inline toast "That doesn't look like a Compote code," stay on A3.
- **Accessibility:** Scanner screens are hostile to screen-reader users; the "Enter code instead" escape hatch is therefore a **first-class, always-focusable** control, and TalkBack users are steered to it — the SAS path is the accessible pairing path, so it must never be buried.

### D1 — Discovering your Mac *(SAS path only)*
- **Layout:** Progress indicator + "Looking for your Mac on **[Wi-Fi name]**…". As Macs answer on `_compote._tcp`, they appear as tappable rows (device name + "on this network"). v1 pairs exactly one phone, but the Mac list can hold several Macs advertising.
- **Copy:** Header "Looking for your Mac…". Empty-but-searching subtext "Make sure Compote is open on your Mac and it's showing a code."
- **Actions:** Tap a Mac row → both sides compute the SAS → **S1**. Persistent secondary: "Scan QR instead" (→ A2, if camera available).
- **Transitions:** Mac tapped → S1. **~10–15s with no results → surface the troubleshooter entry** "Can't see your Mac?" (→ T). Results can still arrive while the entry is shown.

### T — Device-not-found troubleshooter *(progressive ladder, §7.1 + connection doctor §5.7)*
A single scrollable screen that reveals rungs in order — each rung is a *detected* condition with a plain-language fix, not a generic FAQ. The phone knows its own subnet and interfaces, so it diagnoses rather than interrogates.
1. **Same-network check (auto):** "You're on **HomeNet (192.168.1.x)**. Your Mac must be on the same Wi-Fi. Is it on a different network or Ethernet on another subnet?" — with a "Both on HomeNet? →" advance.
2. **VPN detection (auto):** shown only if a VPN/utun interface is up: "A VPN (looks like **Tailscale**) is active. VPNs usually hide local devices. Turn it off on **both** devices and retry." Button: "Retry after disabling."
3. **AP / guest isolation (explain):** "Some networks — guest Wi-Fi, hotels, offices — stop devices from seeing each other (client isolation). Try a home network, or use the code from the same room." 
4. **Add by IP (last rung):** "Still stuck? Type your Mac's address." Field for `IP[:port]`, prefilled with the well-known default port; the Mac onboarding window shows its own address to copy (see M3). This is the always-available manual path (§5.2/§5.5).
- **Why this order:** cheapest, most common causes first (same network, then VPN — "the #1 support cause" per §5.5), softest-to-hardest, with add-by-IP as the deterministic escape that does not depend on discovery at all. **QR short-circuits this entire ladder** — a scanned QR carries the endpoint, so a user who can scan never sees T. That is the strongest argument for QR-primary and is called out on A1/A3.
- **Transitions:** any rung's retry → D1. Add-by-IP success → S1 (SAS still runs — manual IP is a discovery replacement, not a trust replacement).

### S1 — SAS confirm (phone = initiator, confirms **first**)
- **Layout:** The **6-digit grouped code is the dominant element** — very large type, grouped `822 646`, centered. Above it: "Does this match the code on your Mac?" Below it, **two equal-weight buttons side by side**: "Codes match — Confirm" and "Don't match — Reject". Equal size, equal emphasis, both carry text (never color alone) — see §4.
- **Copy:** Title "Check the code." Helper "This same code should be on your Mac's screen."
- **Actions:** **Confirm** → S2 (phone now waits for the Mac). **Reject** → FR (mismatch).
- **Transitions:** Confirm → S2. Reject → FR. Timeout → F1.

### S2 — Waiting for your Mac *(the hand-off half of the choreography)*
- **Layout:** The code stays visible (smaller), replaced-emphasis by a progress state: "Waiting for you to confirm on your Mac…". A subtle "go to your Mac" cue.
- **Copy:** "You confirmed on your phone. Now confirm on your **Mac** to finish."
- **Actions:** none required here (the ball is on the Mac). Low-emphasis "Cancel."
- **Transitions:** Mac confirms → **P**. Mac rejects → FR. No Mac response within timeout → F1.
- **Why this screen exists:** commit-then-reveal means the phone cannot finish alone. Without S2, a user who confirmed on the phone stares at a frozen code wondering what broke. S2 names the next physical action and the next device. This is the single most important accessibility affordance of the two-screen case (§4).

### P — Pairing in progress
- **Layout:** Centered indeterminate progress + "Pairing with **[Mac name]**…". Calm, brief.
- **Transitions:** Success → A7. **Pinned-cert mismatch → F3 (identity changed)** — never a silent retry, never a raw TLS error (§5.3). Handshake failure → F1 with a "Try again."

### A7 — Paired! 
- **Layout:** Success checkmark, device name, one reassuring line, single continue.
- **Copy:** "Paired with **[Mac name]**. From now on they'll reconnect automatically — you won't have to do this again."
- **Actions:** **Primary — "Continue"** → A8 (permission hub).

### A8 — Permission status hub *(resumable, §7.3/§7.4 — landing target after pairing)*
- **Layout:** A list of feature rows, each with state chip — **Granted / Not yet / Revoked** — and an action. Pairing minimum (notifications post + CDM) already handled; the rest are **grant-at-first-use**, so most rows read "Set up when you first use it." This is a **hub, not a gate**: everything is skippable, re-enterable from Settings, and reflects live revocations.
- **Copy:** Header "You're connected. Turn on features when you want them." Row example — "Mirror notifications · Not yet · Turn on" with the priming promise inline ("shown only on your paired Mac, over your local network").
- **Actions:** Each row deep-links to its in-context priming → OS grant (or the Restricted-Settings guided flow for the listener). "Done for now" dismisses to the main app.
- **Why here and not before pairing:** users grant the scary permissions far more willingly *after* they have seen pairing work. This screen is also the phone-side landing target for the Mac's future "Fix on phone" deep link (§7.8).

### Failure states (Android)
- **F1 — Timeout / code expired:** "That code expired." Body explains codes/QRs are short-lived on purpose. **Primary — "Scan again"** (QR) or "Show a new code on your Mac then retry" (SAS). Visible countdown lived on the *displayer* (Mac), so the phone's job here is just a clean retry.
- **FR — Mismatch / rejected:** "The codes didn't match." Plain-language: "This can mean you're pairing with the wrong device — or, rarely, that someone else is on your network. If you're not sure, stop and try again in a place you trust." **Primary — "Try again"** (→ D1/A2). Same screen serves an explicit reject on either side.
- **F3 — This device's identity has changed:** Names the prior pairing ("You paired with **[Mac name]** before"). Explains: "This usually happens after the Mac app is reinstalled or the Mac was reset. Rarely, it can mean something is impersonating it." **Primary — "Forget and pair again"** (clears pinned trust, → A1). **Secondary — "Not now"** (stays unpaired/offline). Never auto-re-trusts (§5.3).

---

## 2. macOS screen-by-screen (SwiftUI / AppKit — onboarding window + menu bar)

### M1 — Onboarding welcome *(real window; the menu-bar app is invisible on launch, §7.3)*
- **Layout:** Standard onboarding window (not the popover). Wordmark, one-line promise, a "here's the plan" micro-list (pair → grant on phone → done), single continue. Establishes that a window exists at all — the fix for "nothing happened but a tiny icon."
- **Copy:** "Welcome to Compote. Let's connect your Android phone. This takes about a minute and everything stays on your local network."
- **Actions:** **Primary — "Get started"** → M2.

### M2 — Local-Network priming *(BEFORE discovery, §7.2 — the make-or-break moment)*
- **Layout:** Explanatory panel describing the *upcoming system prompt*, with a mock of the macOS dialog so the user recognizes it, then a continue button that triggers the first browse/advertise (which is what fires the real prompt).
- **Copy:** "In a moment macOS will ask if Compote can find devices on your local network. **Please choose Allow** — it's how your phone and Mac see each other. Compote never sends anything to the internet." 
- **Actions:** **Primary — "Continue"** → fires `NWListener`/`NWBrowser` → OS Local-Network prompt. On **Allow** → M3. On **Deny** (or later `PolicyDenied` detected in `stateUpdateHandler`, which can report `.ready` while blocked) → **MR1 (recovery banner)**.
- **Why priming, not just error-handling:** if the user reflexively denies, discovery is *silently* empty and the whole product looks broken. Priming spends the "no cloud" trust asset *before* the prompt to earn the Allow (§7.2).

### M3 — Show the code *(QR primary, SAS code beneath as the no-camera fallback)*
- **Layout:** The **QR is the hero** — large, high-contrast, quiet-zone respected, encoding `compote://pair?endpoint=…&deviceId=…&fp=…&token=…`. Beneath it, a clearly-secondary block: "**No camera? Use this code instead:**" then the grouped 6-digit SAS (`822 646`) in large type, plus this Mac's **name and address** (for the phone's add-by-IP rung). A live status line: "Waiting for your phone…" with a **countdown** to code/token expiry and a **"Show a new code"** refresh. A low-emphasis "Phone not connecting?" opens the Mac-side troubleshooter (T′).
- **Copy:** Title "Scan this with your phone." Sub "Open Compote on your Android phone and tap **Scan QR code**." 
- **Actions:** Passive-wait for the phone. Refresh regenerates QR + token + SAS. "Phone not connecting?" → T′.
- **Transitions:** Phone scans QR → **M5 (pairing in progress)** directly (no Mac confirm — see §6-B). Phone chooses SAS path and picks this Mac → **S1′ (responder confirm)**. Token/code TTL hits zero → auto-refresh with a gentle "Code refreshed" note. `PolicyDenied` surfaces late → MR1.
- **Note — QR display is the Mac user's consent.** The user chose to open onboarding and show this code; the one-time token + fingerprint in the QR authorize the pairing. So the QR path needs **no** second confirmation tap on the Mac (§6-B). This is deliberate and is the whole usability win of QR.

### T′ — Mac-side troubleshooter / connection doctor (§5.7)
Same ladder as Android's T, from the Mac's vantage, driven by the connection doctor checks: can bind the port? mDNS registered? UDP broadcast heard? VPN interface up? same subnet as the peer? Rungs: same-network (shows this Mac's subnet), VPN detected, AP isolation, and "your phone can add this Mac by address: **192.168.1.42:PORT**." Export-diagnostics action lives here too. Transitions back to M3.

### S1′ — SAS responder confirm (Mac confirms **second**)
This is the crux of the two-screen choreography. The Mac is the responder and **must not** be able to confirm before the phone.
- **State S1′-a (waiting for phone):** the same grouped code is shown, but **both Confirm and Reject are disabled/pending**, and the status reads "**Confirm on your phone first.** Waiting for **[Phone name]**…". This actively tells the user to go to the other device — it does not present a decision the protocol can't yet accept.
- **State S1′-b (phone confirmed → Mac's turn):** the moment the phone commits, the buttons **enable**, the status flips to "Your phone confirmed. Do these codes match?", and focus moves to the now-live buttons. **Two equal-weight buttons:** "Codes match — Confirm" / "Don't match — Reject."
- **Actions:** Confirm → M5. Reject → MR-mismatch. 
- **Transitions:** phone rejects while Mac waits → MR-mismatch. Timeout → M3 refresh.
- **Why gate the Mac's buttons:** if both screens showed live buttons, a user pairing their own two devices could confirm on the Mac first and then the protocol stalls waiting on the phone — indistinguishable from a hang. Gating makes the required order legible *in the UI itself* rather than in a manual.

### M5 — Pairing in progress
- **Layout:** Indeterminate progress, "Pairing with **[Phone name]**…". 
- **Transitions:** success → M6. Pinned-cert mismatch → MR2 (identity changed). Failure → M3 with retry.

### M6 — Success + "here's what lives where"
- **Layout:** Success state, then a compact two-panel explainer: **menu bar** (an icon mock: "Quick stuff lives here — connection, battery, send a file, clipboard") vs **main window** (a window mock: "Messages, Photos, Files, Contacts live here"). A one-time "drop files on this icon" hint is seeded but not blocking.
- **Copy:** "You're paired with **[Phone name]**. Compote lives in your menu bar — click the icon any time. Open the full window for messages, photos and files."
- **Actions:** **Primary — "Finish"** → menu bar becomes the home base; window can close. If FileVault is off → **M7** appears as a follow-on notice (non-blocking).

### M7 — FileVault-off notice (§5.3)
- **Layout:** Informational card, not a blocker. Explains that Compote caches messages/contacts/thumbnails on the Mac and relies on FileVault as the at-rest encryption layer.
- **Copy:** "Compote stores a copy of your messages, contacts and photo thumbnails on this Mac. For these to be encrypted at rest, turn on **FileVault** in System Settings. You can do this any time."
- **Actions:** **Primary — "Open FileVault settings"** (deep link). **Secondary — "Later."** Never blocks pairing.

### Recovery / failure states (Mac)
- **MR1 — Local-Network denied (`PolicyDenied`):** a persistent recovery banner in the onboarding window (and later in the popover). "Compote can't find devices — Local Network access is off. Open **System Settings ▸ Privacy & Security ▸ Local Network** and turn Compote on." **Primary — "Open Settings"** deep link; re-checks the state on window focus and clears itself when granted → M3.
- **MR2 — This device's identity has changed:** mirror of Android F3. Names the prior phone, explains reinstall/reset vs. the rare interception case, offers **"Forget and pair again"** (→ M3) and **"Not now."** Surfaces as a window state during onboarding and as a menu-bar banner afterward. Never a silent re-TOFU.
- **MR-mismatch:** "The codes didn't match." Same plain-language framing as Android FR; **"Try again"** → M3 (show a fresh code).

---

## 3. Flow diagrams

### Android (scanner / initiator)
```mermaid
flowchart TD
  A1["A1 Welcome / Pair entry"] -->|Scan QR code| A2["A2 Camera priming"]
  A1 -->|Enter code instead| D1["D1 Discovering your Mac"]
  A2 -->|Granted| A3["A3 QR scanner"]
  A2 -->|Denied| D1
  A3 -->|Valid QR, fingerprint match| P["P Pairing in progress"]
  A3 -->|Escape hatch| D1
  A3 -->|Token expired| F1["F1 Code expired"]
  D1 -->|Mac tapped| S1["S1 SAS confirm (phone confirms FIRST)"]
  D1 -->|~10-15s empty| T["T Troubleshooter: same-net → VPN → AP → add-by-IP"]
  T -->|retry / add-by-IP| D1
  S1 -->|Confirm| S2["S2 Waiting for your Mac"]
  S1 -->|Reject| FR["FR Mismatch / rejected"]
  S2 -->|Mac confirms| P
  S2 -->|Mac rejects / timeout| FR
  P -->|success| A7["A7 Paired!"]
  P -->|pinned-cert mismatch| F3["F3 Identity changed"]
  A7 --> A8["A8 Permission status hub (resumable)"]
  F3 -->|Forget and pair again| A1
  F1 -->|Try again| A1
  FR -->|Try again| A1
```

### macOS (displayer / responder)
```mermaid
flowchart TD
  M1["M1 Onboarding welcome"] --> M2["M2 Local-Network priming"]
  M2 -->|Allow| M3["M3 Show QR + SAS + address (advertising)"]
  M2 -->|Deny / PolicyDenied| MR1["MR1 Local-Network denied banner + deep link"]
  MR1 -->|Enabled in Settings| M3
  M3 -->|Phone scans QR| M5["M5 Pairing in progress"]
  M3 -->|Phone picks SAS path| S1p["S1' Responder confirm (Mac confirms SECOND)"]
  M3 -->|TTL expires| M3
  M3 -->|Phone not connecting?| Tp["T' Troubleshooter / connection doctor"]
  Tp --> M3
  S1p -->|"S1'-a: buttons disabled, 'confirm on phone first'"| S1p
  S1p -->|Phone confirmed → S1'-b buttons enable → Confirm| M5
  S1p -->|Reject / phone rejects| MRm["MR-mismatch"]
  M5 -->|success| M6["M6 Success + here's what lives where"]
  M5 -->|pinned-cert mismatch| MR2["MR2 Identity changed"]
  M6 -->|FileVault off| M7["M7 FileVault-off notice"]
  MR2 -->|Forget and pair again| M3
  MRm -->|Try again| M3
```

---

## 4. Accessibility — the SAS confirm on BOTH sides (§7.9)

The **two-screen low-vision case** (one person, low vision, pairing their own phone and Mac, using TalkBack on one and VoiceOver on the other) is the hardest path in the whole product, and the commit-then-reveal ordering makes it harder because the user must physically move between devices *in a specific order*. Treatments:

**The code itself (identical on both platforms):**
- Rendered in very large type, grouped `822 646`, high contrast, **never color-dependent** (mismatch is never signalled by red alone).
- Read **digit-by-digit as a group** by the screen reader — accessibilityLabel / contentDescription = `"8, 2, 2,  6, 4, 6"` (pauses between digits, a longer pause between groups), so it is spoken "eight, two, two … six, four, six," **not** "eight hundred twenty-two thousand six hundred forty-six." This is the specific §7.9 requirement.

**Confirm / Reject — equal weight, both platforms:**
- Identical visual size and emphasis; both buttons carry a **text label** ("Codes match — Confirm" / "Don't match — Reject"), so the decision never rests on color or position alone.
- Screen-reader labels state the meaning, not just the verb: *"Confirm, the codes match"* / *"Reject, the codes don't match."*
- Minimum 48dp targets on Android (§7.9).

**The choreography, made legible to a screen reader (the part that is easy to get wrong):**
- **Phone (initiator), after Confirm (S2):** a live-region announcement fires — *"You confirmed on your phone. Now go to your Mac and confirm there to finish."* The user is told which device to move to. Without this they may sit waiting at the phone.
- **Mac (responder), while waiting (S1′-a):** the Confirm/Reject buttons are **disabled and announced as such**, and the focused live status says *"Confirm on your phone first. Waiting for your phone."* — so a VoiceOver user is never hunting for a button that cannot yet work.
- **Mac, when the phone confirms (S1′-b):** a live announcement — *"Your phone confirmed. Do the codes match? Confirm or reject."* — and **VoiceOver focus is moved onto the now-enabled Confirm button**. This is the moment that rescues the two-screen user: the machine tells them, out loud, that it is now their turn and on which device.
- **Reduced motion** honored on all pairing progress/connection animations; both platforms verified in dark mode.

Net: the ordering constraint stops being an invisible trap and becomes spoken turn-taking — "your turn on the phone," then "your turn on the Mac."

---

## 5. Non-SAS accessibility notes (brief)
- **QR path:** the scanner is inaccessible to a blind user by nature, so the **"Enter code instead" escape hatch is always focusable and is actively offered to screen-reader users** — SAS is the accessible pairing path and must never be buried behind the camera.
- **Mac keyboard operability (§7.9):** the onboarding window, the QR screen's refresh/troubleshooter, and the S1′ Confirm/Reject are fully keyboard-reachable with a sensible tab order; `Return` activates the primary. This matters because the whole flow runs before the user ever touches the popover (which has known `MenuBarExtra .window` focus quirks).
- **Troubleshooter (T / T′):** each rung is a labeled, individually-focusable region with its detected condition in text; add-by-IP is a standard labeled text field.

---

## 6. Spec ambiguities resolved + issues flagged (impartial)

**A — Does the QR path ever show a SAS code? (resolved: no.)** §5.3 is explicit that the QR path matches the cert fingerprint and gives a stronger guarantee *"no reliance on the user actually verifying digits."* So after a valid scan the phone goes straight to P → success; there is **no digit-compare screen** in the QR path. The SAS code on the Mac (M3) is only the *fallback* affordance for the phone that can't scan. **Recommendation:** keep it this way; don't add a redundant confirm to the QR path — it would throw away QR's usability advantage.

**B — Does the Mac confirm anything in the QR path? (resolved: no second tap.)** The spec doesn't say. I treat **displaying the QR as the Mac user's consent** (they opened onboarding and chose to show it; the one-time token authorizes exactly one pairing). So the QR path has **no Mac-side confirmation** — phone scan → both land on success. **Recommendation:** adopt this; add a Mac-side confirm only if a threat model later demands it, and if so make it a single "Pair with [Phone]?" sheet, not a digit compare.

**C — §7.1's "timeout / phone locked" language assumes the Mac initiates to the phone (KDE-Connect-style). The QR-primary flow inverts roles — the phone is the active party.** In QR-primary, the phone is the initiator/scanner; "phone locked" is largely moot because the user is holding the phone to scan. **Flagged as an inconsistency.** The timeout that actually matters is the **displayer-side expiry**: the QR's one-time token TTL and the SAS code TTL. **Recommendation:** put the visible **countdown on the Mac (the displayer)** with a "Show a new code" refresh (done in M3); on the phone, timeout is just a clean "code expired → try again" (F1). Keep a lightweight incoming-pair sheet only for the **SAS/discovery** path where either side could initiate — it does not apply to QR.

**D — §7.1 "simultaneous initiation / incoming-pair sheet" vs. the built roles.** With QR-primary the phone always dials (dialer = TLS client, §5.2), so true simultaneous initiation is a SAS-path-only edge. **Recommendation:** scope the incoming-pair sheet to the SAS path and rely on the §5.2 lexicographic device-id rule to kill duplicate sessions; don't build a sheet for the QR path.

**E — Which permissions are "pairing minimum" on Android?** §7.3/§7.4 say pairing needs only POST_NOTIFICATIONS + CDM, but the QR path also needs the **camera**. I treat **camera as an in-context pairing permission** requested at scan time (A2), with **denial routed to the SAS path** rather than blocking. **Recommendation:** state camera explicitly as pairing-scoped-but-optional (only the QR path needs it; the SAS path needs none), so it isn't mistaken for a feature grant belonging in the hub.

**F — Add-by-IP needs the Mac's address to be *discoverable by a human*.** The troubleshooter's last rung asks the user to type the Mac's IP, but nothing in §7 says the Mac ever shows its own address. **Recommendation (adopted):** show this Mac's **name + `IP:port`** on M3 and in T′, so the add-by-IP rung is actually completable. Uses the one stable well-known default port (§5.2) prefilled on the phone.

**G — Minor: §7.1 groups "code mismatch" and "rejected" as one; they read differently to users.** A *mismatch* (codes visibly differ) implies "wrong/untrusted device — be careful"; an explicit *reject* is a user choice. I collapsed them into one screen (FR / MR-mismatch) with framing that covers both, because the recovery is identical ("try again in a place you trust"). **Recommendation:** fine to keep merged; revisit only if analytics show users conflating "I rejected on purpose" with "something's wrong."

None of the above requires a protocol change — they are UI-layer decisions plus two small spec clarifications (put the countdown on the displayer; show the Mac's address for add-by-IP).

---

## 7. What I'd want the user to steer on
1. **QR path has zero Mac-side confirmation (§6-B)** — is "showing the QR = consent" acceptable, or do you want a one-tap "Pair with [Phone]?" sheet on the Mac?
2. **Countdown lives on the Mac, not the phone (§6-C)** — agree the displayer owns the visible expiry?
3. **Camera denial silently routes to SAS (A2/§6-E)** — good graceful fallback, or should it be a more explicit "switch to code pairing?" choice?
4. **Troubleshooter rung order (T)** — same-network → VPN → AP isolation → add-by-IP. Right order for your expected support load?

---

## Addendum (2026-07-28, user steer): macOS platform requirements

Two explicit user requirements for the macOS app, to be honored in the macOS UI sub-project:

### 1. Liquid Glass design language
The macOS app adopts Apple's **Liquid Glass** material (macOS 26 "Tahoe"). Use SwiftUI's system
glass materials — glass-effect containers, `.glass`/glass-prominent control styling, and the system
material that toolbars, windows, sidebars, and menus pick up automatically — rather than flat opaque
fills. The onboarding window (M1–M2), the show-the-code surface (M3), the SAS confirm (S1′), and the
menu-bar popover all render on Liquid Glass. Respect the HIG guidance on legibility over glass
(sufficient contrast for the SAS code and controls; don't sacrifice the digit-by-digit accessibility
for translucency). Confirm exact current SwiftUI glass APIs against Apple developer docs at
implementation time (Xcode 26.4.1 / Swift 6.3; targets macOS 15+/26). Where a control must remain
legible on a busy desktop backdrop (the SAS code especially), back it with a glass container that
guarantees contrast rather than raw translucency.

### 2. MenuBarExtra with connection indicator (the Mac's steady-state home)
The menu-bar app is the Mac's resting state after onboarding (§7.3). It is a `MenuBarExtra` whose
**icon reflects live connection state** — connected / paired-offline / connecting / degraded, driven
by the `ConnectionState` machine (§5.5). The menu MUST expose at least:
- **connection status** line (e.g. "Connected to Pixel 8" / "Pixel 8 — offline" / "Connecting…"),
- **Settings…** (opens the Settings scene; `SettingsLink` / standard `,` shortcut),
- **About Compote** — standard about panel showing the **app version** (from
  `CFBundleShortVersionString` + build),
- quick actions surfaced elsewhere in the flow (send a file, clipboard, open main window),
- **Quit Compote**.

Implementation note: `MenuBarExtra(..., .menu)` shows a menu on click. If the product wants
left-click → popover (status glance) and right-click → context menu (Settings/About/Quit), that split
isn't native to `MenuBarExtra` and should be backed by an `NSStatusItem` + AppKit bridge; decide the
interaction model in the macOS UI sub-project. The indicator + Settings/About-with-version/Quit are
required either way.
