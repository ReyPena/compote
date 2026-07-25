# Compote — Android ⇄ macOS Companion App: Design Document

**Date:** 2026-07-22 (revised 2026-07-24)
**Status:** Draft — revised after independent architecture and UI/UX reviews and a commercial-scope change
**Working name:** Compote — a compote *blends fruits together*, a fitting metaphor for merging your Android and Mac worlds. Chosen after a name-availability scan (2026-07-24) that found the fruit/pairing names in the running mostly taken or trademark-risky in the Apple ecosystem (e.g. Apple opposes fruit-shaped marks; "Pear"/"Pair" and "Pomme" are taken or too close). "Compote" had essentially zero commercial conflict. Runner-up: **Handroid**. Still pending a formal USPTO/EUIPO trademark search (software classes 9 & 42) and domain/handle check before launch — this was a web scan, not legal clearance.

> **Revision note (2026-07-24).** This revision folds in three review passes stored in `docs/superpowers/reviews/`: the architecture review, the UI/UX review, and the architect's commercial-pivot addendum. The material changes since the first draft:
> - **Commercial product.** Compote will be **sold**. Licensing is **proprietary**; no GPL/copyleft anywhere in the stack.
> - **Own protocol.** KDE Connect is **reference-only prior art**. Compote speaks its **own wire format** (protobuf). No interop with, linking to, or code from KDE Connect. Interop was previously a goal; it is now explicitly a non-goal.
> - **Distribution simplified.** v1 ships via **GitHub direct download only** (notarized DMG + sideloaded APK). Play/F-Droid/Homebrew/App Store deferred.
> - New/expanded sections: security & trust (§5.3), connection reliability (§5.5), data architecture (§5.6), licensing & entitlement (§6), a full UI/UX flow spec (§7) including accessibility, distribution & updates (§8), and legal/commercial hygiene (§9).

---

## 1. Overview

Compote is a pair of apps — a Kotlin/Jetpack Compose **Android** app and a Swift/SwiftUI **macOS** menu bar app — that integrate an Android phone with a Mac: messages (SMS), file transfer, photo browsing/sync, contacts, notification mirroring, and clipboard sharing. It fills a real gap: Windows has Phone Link and the OSS Sefirah, Linux has KDE Connect/GSConnect, and macOS has only a minimally maintained KDE Connect port. Compote is a polished, native, **commercial** product aimed at that gap.

The two apps talk over the **local network only**, end-to-end **TLS 1.3** encrypted, paired once with a verification step, **no cloud account, no telemetry by default**. "Local-only, private by design" is both an architecture principle and a market position.

**KDE Connect is studied as prior art, not used.** Its *architecture* — mutual identity announcement, TLS + trust-on-first-use (TOFU) pairing with a verification code, capability negotiation, a control channel plus side-channel bulk-transfer sockets — is a sound, generic LAN-peer design that Compote adopts. Its *wire format, code, service identifiers, and ecosystem* are **not** used. Compote defines its own protocol (§5.2) and does not interoperate with KDE Connect. See §9 for the clean-room rule that keeps this defensible for a proprietary product.

**Market context — Quick Share ⇄ AirDrop interop (2025–2026).** Google enabled AirDrop-compatible Quick Share on the Pixel 10 (Nov 2025), expanding to Pixel 9 and, via One UI 8.5, to Galaxy S26-era Samsungs plus select Oppo/OnePlus/Xiaomi models in 2026. This natively covers *ad-hoc, manual file transfer* between newer Android phones and Macs. It has no public API, works only on a limited device list, and does nothing for messages, notifications, clipboard, contacts, photo-library browsing, or continuous sync. Implication: keep the file-share feature (M3) deliberately modest — its value is the always-paired channel and coverage of devices without the interop — and treat the non-file features as the differentiating core.

## 2. Goals

- One-time pairing, then automatic, reliable reconnection with zero user effort.
- From the Mac: read/send SMS, browse/import photos, send/receive files, view contacts, see/dismiss/reply to phone notifications, push clipboard to the phone (and receive it back on request).
- Native look and feel on both platforms; a well-behaved, quiet menu bar citizen on macOS.
- Private by design: LAN-only, encrypted, no account, no default telemetry — a stated product commitment, not just an implementation detail.
- Sellable and maintainable: a self-owned protocol with day-one versioning, an entitlement/licensing subsystem, and an auto-update channel on both platforms.

## 3. Non-goals (v1)

- **Interoperability with KDE Connect / Valent / GSConnect.** Explicitly out — Compote speaks its own protocol.
- RCS / iMessage (no public API; SMS/MMS only).
- Screen mirroring (scrcpy does this best; possible later integration, not a build target).
- Internet/relay connectivity (LAN + BLE wake-up only).
- Windows/Linux desktop clients.
- Calls/telephony relay.
- Google Play / F-Droid / Mac App Store / Homebrew distribution (deferred; see §8).

## 4. Hard platform constraints (researched, current as of July 2026)

These are OS/policy realities the design must live within; they are unchanged by the commercial pivot except where noted.

1. **SMS permissions are incompatible with Google Play** for non-default-SMS-handler apps. Not a v1 problem because v1 is **sideload-only**, where the OS enforces only the runtime prompt. The **`play`/`full` flavor split is retained in the build** (dormant) so a future SMS-less Play build is cheap, but v1 ships a **single full build**.
2. **Android 13+ "Restricted Settings"** blocks sideloaded APKs from being granted Notification Listener/Accessibility until the user does App Info → ⋮ → "Allow restricted settings". Because v1 is sideload-only, **every customer hits this**; it must be an in-app guided, tested flow (§7.4), not documentation.
3. **Android 10+ blocks background clipboard reads.** Phone→Mac clipboard is user-initiated (Quick Settings tile + persistent-notification action); Mac→phone is automatic. This asymmetry must be actively framed in UI (§7.6).
4. **macOS 15+ Local Network privacy prompt:** `NWBrowser`/`NWListener` can report `.ready` while blocked. The Mac app must detect `PolicyDenied` in `stateUpdateHandler`, and the first-run flow must **prime the prompt before triggering discovery** (§7.2).
5. **Android 15/16 background limits:** the persistent link runs as a `connectedDevice` foreground service (exempt from the 6h `dataSync` cap). CompanionDeviceManager (CDM) association grants background exemptions and BLE presence wake-up. Bulk photo sync runs under WorkManager (unmetered + charging), never a long `dataSync` FGS. OEM app-killers (Samsung/Xiaomi/OnePlus/etc.) still terminate links → an optional battery-optimization/reliability step is required (§7.4).
6. **macOS 26 (Tahoe):** `openSettings`/`SettingsLink` from `MenuBarExtra` is broken → a manually managed Settings window.

## 5. Architecture

```
┌─ Android app (Kotlin + Compose) ───────┐          ┌─ macOS app (Swift + SwiftUI) ──────────┐
│ UI: onboarding, pairing, permission    │   mDNS   │ Onboarding window (first run)          │
│     status hub, settings               │ _compote │ MenuBarExtra (.window): status,        │
│ ConnectionService (connectedDevice FGS)│  ._tcp   │   battery, quick actions, drop zone    │
│ CDM association + BLE wake             │    +     │ Main window: sidebar → Messages /      │
│ In-app updater (GitHub releases)       │ dynamic  │   Photos / Files / Contacts / Notifs   │
│ Session: router, plugin registry,      │   port   │ Session (CompoteSession): router,      │
│   capability negotiation, device roster│    +     │   registry, capabilities, roster       │
│ Plugins: sms/notif/contacts/photos/    │ TLS 1.3  │ Transport: Network.framework           │
│   share/clipboard/battery              │◄────────►│   (NWListener/NWBrowser/NWConnection)  │
│ Transport: NsdManager+UDP, TLS, TOFU   │ protobuf │ Store: Keychain (certs+license),       │
│ Store: Keystore (certs), Room (meta),  │envelopes │   SQLite cache; Sparkle auto-update    │
│   disposable caches; license file      │          │                                        │
└────────────────────────────────────────┘          └────────────────────────────────────────┘
              Protocol defined once in a shared .proto + prose spec (single source of truth)
```

### 5.1 Module layout

A **session layer** sits between transport and plugins (this closes the biggest structural gap from the architecture review: previously nobody owned packet routing, capability aggregation, or per-device state, risking a transport↔plugin dependency cycle).

**Android** (Gradle modules):
- `:core:protocol` — generated protobuf types + codec, pure Kotlin, no Android deps, unit-testable on JVM. A *dumb codec* — no negotiation logic.
- `:core:transport` — discovery (NsdManager + UDP broadcast), TLS sockets, payload side-channels, the TOFU trust store. Depends on `:core:protocol`.
- `:core:session` — **device manager, plugin registry, capability aggregation/negotiation, packet router, per-device state machine, trusted-device roster.** The only module that depends on `:core:transport`.
- `:plugins:*` — one module per feature (`sms`, `notifications`, `contacts`, `photos`, `share`, `clipboard`, `battery`). Each depends on `:core:protocol` + a narrow session-facing interface (register capabilities, send/receive typed packets). **Plugins never depend on transport and never on each other.**
- `:app` — Compose UI, ConnectionService, CDM integration, in-app updater, license/entitlement, DI wiring (Hilt).

**macOS** (Swift packages):
- `CompoteProtocol` — generated protobuf model + codec (pure Swift, unit-testable).
- `CompoteTransport` — Bonjour discovery, `NWConnection` TLS, payload channels, Keychain-backed TOFU store.
- `CompoteSession` — router, registry, capability negotiation, device roster, state machine (mirror of `:core:session`).
- `CompoteStore` — **owns all persistence** (SQLite caches, device metadata) so SwiftUI views never accrete persistence logic. Certs and license live in Keychain, not here.
- `CompotePlugins` — per-feature handlers. On the Mac these are mostly *consumers* (render SMS, cache contacts, display photos) vs. Android's *providers*.
- `CompoteApp` — SwiftUI onboarding, menu bar, main window, Settings, Sparkle integration.

**Cross-plugin data** (e.g. Messages showing contact names/avatars) is resolved at the **app/composition layer** against the contacts cache — *not* by one plugin importing another. Stated here so no implementer wires `contacts` into `sms`.

### 5.2 Protocol (Compote's own)

Compote defines its own protocol. It **keeps KDE Connect's architecture** and **discards its wire format**. The protocol is a **first-class artifact**: a `.proto` schema set **plus** a prose spec (state machines, error semantics, version rules) living in one directory as the **single source of truth**. Both apps generate their codecs from it; the spec — not either codebase — *is* the protocol. Any behavior discovered during implementation that isn't derivable from the spec must be written into the spec before the code merges.

- **Framing:** length-prefixed (varint) **protobuf**. One `Envelope` message (`type`, `id`, `body` via `oneof`). This replaces KDE Connect's schema-less newline-JSON and mechanically prevents the two codebases from drifting, since both generate from one `.proto`.
- **Discovery:** own service type **`_compote._tcp`** (to be IANA/dns-sd registered), advertised via mDNS with a TXT record (device id, protocol version, cert fingerprint hint). Three-tier ladder: mDNS → UDP broadcast fallback → **manual add-by-IP**. A **dynamic listener port** advertised in the TXT record, with one stable well-known default for the manual-IP path. Because the identifiers are Compote's own, co-installed KDE Connect is a non-issue by construction (this closes the port-coexistence finding).
- **Transport:** TCP upgraded immediately to **TLS 1.3** with per-device self-signed certificates. Role convention is boringly explicit: **the dialer is always the TLS client.** The **simultaneous-connect** race is resolved by a stated rule — lexicographic device-id comparison decides who dials — so both sides never establish duplicate sessions.
- **Versioning from day one (commercially load-bearing).** The identity exchange carries a protocol version. A **minimum supported version window** (current and current−1 major) is enforced; peers outside it get an explicit "update the other device" UX (§7.7). **All feature evolution goes through capability flags, never version sniffing.** This matters because paying customers will run mixed versions (e.g. auto-updated Mac vs. stale sideloaded phone — see §8).
- **Capabilities:** the identity exchange negotiates the union of enabled plugins' declared incoming/outgoing capabilities. Features absent from the peer are hidden in UI, never errored.
- **Bulk payloads:** side-channel TLS sockets (advertised in a payload-transfer packet) so file/photo bytes never block the interactive control channel.

### 5.3 Security & trust

- **Pairing — QR is the primary flow.** The Mac displays a QR encoding `{endpoint, device id, cert fingerprint, one-time pairing token}`; the phone scans it and connects directly, bypassing discovery entirely and giving a *stronger* guarantee than a compared code (no reliance on the user actually verifying digits). **SAS short-code verification** (matching code shown on both screens) is the **fallback** for the no-camera path. There is **no code-less pairing mode, ever** — this removes the downgrade-attack class by construction.
- **Trust:** TOFU certificate pinning keyed by device id. Private keys in **Android Keystore / macOS Keychain**. A **pinned-cert change is a hard fail** that surfaces the "device identity changed" re-pair flow (§7.1) — **never** a silent re-TOFU.
- **Cert lifecycle:** a defined cert lifetime plus an **in-band rotation handshake** (a new cert authenticated under the old pinned identity) specified in protocol v1, while it's cheap to add.
- **Data at rest.** The Mac caches SMS threads, contacts, notification content, and photo thumbnails; the phone stores device metadata (Room). Commitments: cache files are `0600` in `~/Library/Application Support`; **FileVault is the at-rest encryption layer**, with a first-run notice if it's off; **all synced personal data is purged on unpair** (offered explicitly). Invariant: **caches are always safely deletable without unpairing**; the **trust store lives only in Keystore/Keychain**, never in a cache DB. The Room DB stores device roster + per-plugin sync bookkeeping only (defined here because it was previously unspecified).
- **Unpaired exposure on hostile LANs:** identity broadcasts advertise only an **opaque device id** (human name exchanged post-TLS); unpaired inbound connections are limited to the pairing state machine; pairing requests are rate-limited and unpaired connections capped in lifetime. A **"pause on this network"/trusted-networks** toggle is offered (a cheap privacy win KDE Connect lacks).
- **Clipboard secrecy:** automatic Mac→phone clipboard **must honor concealed/transient pasteboard types** (`org.nspasteboard.ConcealedType`/`TransientType`, which password managers set) — those are never transmitted. Plus a user-visible auto-send toggle and onboarding disclosure. (Both reviewers independently flagged this; without it Compote would ship copied passwords into the phone's clipboard history.)
- **Unpair/revocation lifecycle:** user-initiated unpair removes local trust and best-effort notifies the peer; device-theft story is "unpair from the other device" (remote-wipe-lite: purges the paired device's cached data on next contact, and locally removes trust immediately).

### 5.4 Feature designs

Packet types below are **Compote's own** (illustrative names), not KDE Connect's.

- **SMS/MMS** (largest per-feature scope; M5): `Telephony.Sms`/`Mms` providers + `SMS_RECEIVED` receiver on Android; Mac renders conversation list + thread view; send via `SmsManager`. Cache is a **best-effort mirror keyed by (threadId, messageId, date)** with full-thread refetch on open. **MMS attachments and group-MMS threading are scoped as an explicit sub-milestone** (M5b) rather than hidden in "SMS".
- **Notifications** (M2): `NotificationListenerService`; mirror post/remove, two-way dismissal sync, inline reply via `RemoteInput`; Mac shows native `UserNotifications`. **Per-app filtering is a first-class feature** (§7.7), configurable from the Mac.
- **Contacts** (M5): `ContactsContract` → vCards; Mac caches read-only; used at the composition layer to resolve names/avatars in Messages.
- **Photos** (M4): manifest-first browsing — Mac requests a paged manifest from `MediaStore` (id, date, size, mime, dimensions); thumbnails via `ContentResolver.loadThumbnail()`; full-res lazily; thumbnails cached on the Mac keyed by (id, generation). Incremental sync via `MediaStore.getGeneration()`. **Deletion reconciliation:** because generation queries never surface deleted rows, a periodic **paged ID sweep** evicts ghosts; a `MediaStore.getVersion()` change triggers a **full resync**. Optional one-way camera-roll auto-import under WorkManager (unmetered + charging).
- **Files** (M3): bidirectional push over a payload side-channel; chunked, **offset-resumable**, hash-verified, temp-file + atomic rename. Resume is valid only if source (size, mtime) is unchanged — both recorded in the transfer journal. Whole-file hash checked at completion (TLS covers in-transit integrity). Discoverable send paths (§7.5), not just drag-to-icon. Scope stays modest per the Quick Share market note.
- **Clipboard** (M2): Mac→phone automatic (honoring §5.3 secrecy rules); phone→Mac via QS tile / notification action. QS tile installed via `StatusBarManager.requestAddTileService()` during onboarding.
- **Battery/status** (M1): battery level + charging state in the popover; find-my-phone ring (with a defined stop: dismiss on phone, second Mac press cancels, or timeout; overrides silent mode).

### 5.5 Connection model & reliability

- **State machine (per device):** `discovered → pairing → paired-offline → connecting → connected → degraded → offline`. **`paired-offline`** (trusted device not present) is the common steady state. **`degraded`** is defined: control channel up but the payload channel is failing or RTT is over threshold.
- **Sleep/wake (specified end-to-end, previously hand-waved):**
  - *Phone wakes/reconnects to Mac:* CDM association + BLE presence. The Mac advertises a BLE pattern matching the CDM association filter (service UUID specified in the protocol doc). **A sleeping Mac does not advertise from a user-space app**, so the phone cannot wake a sleeping Mac; reconnection instead happens on Mac wake via `NSWorkspace` wake notifications → immediate rediscovery (no backoff wait).
  - *Recovery:* after phone reboot or FGS death, CDM's background-start exemption + a boot receiver restore the link.
- **Mac app lifecycle:** launches at login via `SMAppService` (works under Developer ID); explicit quit/relaunch behavior defined.
- **Discovery failure reality:** VPNs (Tailscale/Mullvad LAN-blocking), AP client isolation, and multiple interfaces are the #1 support cause. Mitigations: manual add-by-IP (always available) **and** a **connection-doctor** diagnostics surface (§5.7) that checks: can bind the port? mDNS registered? UDP broadcast heard? VPN interface active? same subnet as the peer?

### 5.6 Data architecture

- **Stores:** Keystore/Keychain (private keys, pinned certs, license) — never in a cache DB. Small metadata store (Room / a dedicated SQLite table) for the device roster and sync bookkeeping. **Disposable caches** (SMS, contacts, thumbnails) that can be rebuilt.
- **Migration rule:** the metadata/trust store uses real migrations — `fallbackToDestructiveMigration` is **forbidden** there; caches may be destructively rebuilt. Stated invariant: *a cache wipe must never require re-pairing.*
- **Photo sync consistency:** generation-based incremental + periodic ID-sweep reconciliation + version-change full resync (§5.4).
- **Transfer journal:** (file id, offset, source size+mtime, whole-file hash); interrupted batches resume at file+offset; mismatched source or corrupt state restarts that file.

### 5.7 Diagnostics & observability

Diagnostics are the support strategy for a LAN peer-to-peer product, and ship in **M1**:
- Structured connection logging (bounded ring buffer).
- An in-app event/packet log with **payloads redacted**.
- The **connection doctor** (§5.5).
- An **export-diagnostics bundle** action.
- **Telemetry/crash-reporting posture: local-only, opt-in, off by default** — written down now as a product commitment (it's a selling point and it constrains the update/licensing plumbing).

### 5.8 Testing & conformance

Because v1 no longer has stock KDE Connect as an external reference peer, that free validation is **replaced by an owned conformance strategy** (budget ~1–2 engineer-weeks in M1):

1. **Single source of truth:** the `.proto` + prose spec (§5.2).
2. **Shared golden-fixture conformance corpus** consumed by *both* test suites: binary packet fixtures + expected decoded forms + **invalid** fixtures with required error behavior. Fixtures are authored **against the spec, not exported from one implementation** (else one language's bug becomes the other's expectation).
3. **Cross-platform integration rig (the new M1 success criterion):** CI runs the real Kotlin transport/session stack (JVM — `core:*` is platform-free) against the real Swift stack (macOS runner) over localhost: discover → pair (QR-token and SAS paths) → reconnect after kill → capability exchange → ping/battery → one resumable payload transfer with a mid-transfer kill. Plus **pre-auth packet fuzzing** of the unpaired surface.
4. Plugin logic behind interfaces with fake content providers / listeners; Compose UI tests + XCUITest for pairing and main flows; **accessibility passes** in the matrix (§7.9).
5. Manual matrix: Android 13/14/16 (Restricted Settings path differs 13 vs 14+), macOS 15/26 (Local Network prompt), one real-device pairing on real Wi-Fi.

## 6. Licensing & entitlement (new subsystem)

A sold product needs entitlement, and retrofitting it into a shipped free binary creates a grandfathering mess — so the plumbing is **built early (stub in M1–M2)** even though it stays dormant during beta.

- **Beta is free.** The initial release is **free for everyone while in beta** — no gate, full features. The entitlement subsystem ships behind a **"beta = free" flag** that treats every install as fully licensed. This lets the plumbing bake in real usage (activation, state handling, tamper resistance) without charging anyone, and avoids a painful retrofit at GA. Flipping the flag at general availability turns on enforcement; beta users get a defined grace/upgrade path (grandfathering decided before GA, not after).
- **Model (post-beta):** a **signed offline license file** validated locally (Ed25519-signed), fitting the "no cloud account / private by design" positioning. **No aggressive phone-home.** Optional occasional online validation may be offered but is never required for normal operation; a generous offline grace period applies.
- **Activation UX:** paste/drop a license file (or enter a key that fetches one once); clear licensed / beta-free / trial / expired states.
- **Trial (post-beta):** time-limited full-feature trial (length set by the business closer to GA) with honest countdown, no dark patterns.
- **Where it lives:** license validation in the app layer; the license file in Keychain (Mac) / Keystore-protected storage (Android). A tampered/absent license degrades to the current default state (beta-free during beta; trial/locked after GA), never a crash.
- **Paid-upgrade × protocol versioning:** decided now because it's free today and expensive post-ship — if paid major upgrades ever exist, a customer who upgrades one side but not the other gets the **version-window** experience (§5.2, §7.7): reduced capabilities or a clear "update both sides" wall, never a broken link.

## 7. UI/UX

The first draft's UX was a sketch; this section is the spec. Pairing UX is on the **M1** critical path.

### 7.1 Pairing — full flow with failure states

**Happy path:** first-run opens a real window on each side → (Mac) Local-Network priming (§7.2) → discovery → **QR primary** (Mac shows QR, phone scans) or **SAS fallback** (both show a grouped, dominant code; confirm/reject given equal visual weight) → paired → thereafter automatic and invisible.

**Every failure state is designed:**
- **Device not found** (after ~10–15s of empty results): a progressive "Can't see your phone?" troubleshooter — same-network check (each app knows its subnet and *detects* "you're on 192.168.1.x, nothing found"), VPN detection, AP/guest-isolation explanation, then **add-by-IP** as the final rung. QR pairing short-circuits most of this.
- **Code mismatch** (SAS path): a clear "codes don't match" action on both screens, plain-language explanation (wrong device, or a network you shouldn't trust), clean retry.
- **Timeout / phone locked:** defined timeout with a visible countdown and retry; the incoming request also surfaces as a full-screen/sheet request when the receiving app is foregrounded, not only a notification.
- **Simultaneous initiation:** canonical flow — either side may initiate; the receiver shows an incoming-pair sheet; the §5.2 device-id rule prevents duplicate sessions.
- **Identity changed / re-pair** (phone reset, app reinstall, Keychain reset broke the pinned cert): a designed **"This device's identity has changed"** state on both platforms — names the prior pairing, explains the common causes (reinstall/reset) vs. the rare one (interception), offers **"Forget and pair again."** Never a silent retry loop, never a raw TLS error.

### 7.2 macOS Local-Network priming

The system Local-Network prompt fires on first browse — i.e. mid-pairing, the make-or-break moment. First-run **explains the upcoming prompt before triggering discovery**, then verifies the grant, then shows the device list. `PolicyDenied` is still handled as a recovery banner with a deep link, but priming avoids eating the denial first.

### 7.3 Onboarding / first-run

- **Mac:** a menu-bar app is invisible on launch, so first launch opens a real **onboarding window**: Local-Network priming → discovery → pairing → a brief "here's what lives where" (menu bar vs. window, the file drop zone), plus the FileVault-off notice (§5.3) and clipboard-auto-send disclosure.
- **Android:** first launch sequences **pairing before the permission asks** (value before asks), then hands off to the permission status hub.

### 7.4 Android permissions — grant-at-first-use

Not an upfront wall. Pairing requires only the minimum (POST_NOTIFICATIONS + CDM). Every other grant is requested **when its feature is first used**, ideally triggered **from the Mac** ("Notifications need permission on your phone — we've opened the right screen there"). The checklist becomes a **resumable status hub** (granted / not yet / revoked), not a gate.
- **Notification access** gets **pre-permission priming** (the scariest Android consent) stating exactly what's done: mirrored only to your paired Mac, LAN-only, TLS-encrypted, no cloud, per-app filtering available.
- **Restricted Settings (13+)**: detect the blocked state (the listener toggle won't stick), show illustrated step-by-step guidance with **exact menu names per OS version**, deep-link to App Info, re-check on return.
- **Reliability step (optional):** ignore-battery-optimizations + OEM-killer guidance (dontkillmyapp-style) + detection of "pause app if unused" auto-revocation. Without this, OEM killers make Compote "randomly disconnect."
- The hub also surfaces **revocations** and is the landing target for the Mac's "Fix on phone" deep link (§7.8).

### 7.5 macOS shell mechanics

- **Activation policy:** menu-bar-first (`LSUIElement`-style accessory), so define the **popover→window** entrances explicitly: an "Open Compote" affordance plus direct-to-section rows (clicking Messages in the popover opens the Messages tab), standard `Cmd+,` Settings, window restoration.
- **File send is discoverable, not just drag-to-icon:** a visible drop zone in popover and window, a "Send file…" menu item + shortcut (also serves keyboard users), ideally a Finder Share extension, and a one-time "drop files on this icon" hint.
- **Menu bar icon is template/monochrome:** connection state encoded by **symbol variant** (slash/badge), never color alone.

### 7.6 Clipboard UX contract

The Mac→phone-automatic / phone→Mac-manual asymmetry must be *actively framed* or it reads as broken:
- Popover clipboard row states direction explicitly: "Mac → phone: automatic" and "Phone → Mac: tap 'Send clipboard' on your phone," with a one-line "(Android privacy rule)" note. **The Mac offers no pull/request affordance** — a dead button would teach "broken."
- Android QS tile installed via `requestAddTileService()` during onboarding; tile/action labeled verb-first, destination-explicit ("Send clipboard to Mac").
- On receipt, a quiet Mac confirmation ("Clipboard received from Pixel — ⌘V to paste") closes the action-at-a-distance gap.
- Auto-send toggle + concealed-type exclusion per §5.3.

### 7.7 Notification mirroring controls

Mirroring everything is a firehose that double-notifies apps the user already has on the Mac (Slack, Gmail) and is the likeliest reason to disable the flagship M2 feature. So:
- **Per-app include/exclude, configurable from the Mac** (enforced phone-side).
- A **"mute this app"** action reachable directly from a mirrored notification.
- Sensible defaults (consider excluding apps with obvious Mac counterparts) and an early triage moment.
- Explicit **Focus/DND** stance: mirrored notifications respect macOS Focus.

### 7.8 Degraded states — state-to-surface table & noise budget

A committed mapping (no per-implementer improvisation): for each state — `offline`, `paired-offline`, `degraded`, `permission-revoked`, `transfer-failed`, `identity-changed` — the spec defines what the **menu bar icon**, **popover**, **main window**, and **whether a macOS notification** shows.
- **"Needs attention on phone" is actionable:** the Mac banner carries a **"Fix on phone"** action that sends a packet opening the phone's permission hub at the offending item (when the phone is offline, degrade to instructions only).
- **Noise budget:** reconnects and routine disconnects are **always silent** (passive icon only); a disconnect surfaces actively **only** when it interrupts a user-initiated action; transfers notify **once per batch** on completion/failure, never per file; progress lives in the popover, not in notifications. The Android persistent notification is minimum-importance, silent, reflects state in place, never re-alerts on flaps.
- **Offline cached content:** Messages/Photos/Contacts render cached data read-only with a passive "Offline — showing cached data as of [time]" indicator; composition disabled with explanation (queued-send is out of scope for v1 — stated, not implied).

### 7.9 Accessibility (committed, not afterthought)

Both a Compose and a SwiftUI implementation must meet:
- **Pairing code:** large type, grouped digits, read as grouped digits by VoiceOver/TalkBack, never color-dependent; confirm/reject clearly labeled for screen readers on both devices (the two-screen low-vision case is the hardest pairing path).
- **Mac keyboard operability:** full keyboard access to popover and main window (own the known `MenuBarExtra .window` focus quirks); **every drag interaction has a keyboard-reachable equivalent** ("Send file…" open panel); standard shortcuts (`Cmd+,`, `Cmd+W`, sidebar nav).
- **VoiceOver/TalkBack:** labels for all icon-only quick actions (ring, clipboard, battery); meaningful state announcements ("Pixel 8, connected, battery 74 percent"); transfer progress via accessibility value/live regions.
- **Contrast & type:** WCAG 2.1 AA on both platforms — with explicit **validation of Material 3 dynamic-color schemes** (dynamic color does not guarantee AA pairs); full font scaling; layouts tested at 200%.
- **Targets:** 48dp minimum on Android incl. the QS tile and notification actions.
- **Reduced motion** honored for connection/transfer animations; dark mode verified on both platforms.
- Accessibility passes are in the test matrix (§5.8).

### 7.10 Other UX gaps closed

- **Multi-device position (stated):** **v1 supports exactly one paired phone.** Pairing a second device replaces the first with a clear confirmation. The state machine and protocol remain multi-device-capable for later; the popover's device area is built to become a switcher. (One phone paired to two Macs is allowed; clipboard/notification routing is per-Mac.)
- **Unpair/forget:** where it lives on each platform, confirmation copy, and **cache-purge on unpair** (§5.3), paired with the identity-changed flow.
- **Empty & initial-sync states:** skeleton/progress with expectation-setting ("Syncing 3,200 messages…"), and true empty states distinct from loading and from offline.
- **Find-my-phone stop** behavior specified (§5.4).

## 8. Distribution & updates

- **v1 channel: GitHub direct download only.** macOS: **Developer-ID signed + notarized DMG**. Android: **sideloaded APK** from GitHub releases, **stable signing key with publicly documented fingerprint** (sideload has no store-mediated identity).
- **Auto-update is a v1 hard requirement on both platforms** (no store to do it for us, and version skew is a paying-customer problem):
  - **macOS: Sparkle** (MIT — passes the no-copyleft rule) with a signed appcast, EdDSA-signed updates, staged rollout. Also the delivery vehicle for protocol migrations.
  - **Android: an in-app updater** — checks GitHub releases, downloads, hands off to the package installer via a user-initiated update flow. Without this, an auto-updating Mac paired to a stale phone hits the **worst** version-skew case, manufactured by our own distribution asymmetry.
- **First-run sideload friction is core UX** (§7.4): unknown-sources enable + Restricted Settings unlock, guided and tested.
- **Deferred (kept in the design, dormant):** the `play`/`full` flavor split stays in the build so a future SMS-less Play build is cheap; F-Droid is incompatible with proprietary licensing and is dropped; Homebrew cask and Mac App Store are later options.
- **Candid limit:** sideload-only caps the paying audience (no Play discovery, install friction, some managed/enterprise devices block sideload) — acceptable for a v1 willingness-to-pay validation; revisit Play by ~M4.

## 9. Legal & commercial hygiene

- **Licensing:** proprietary. **No GPL/copyleft anywhere.** Enforced by an **automated dependency-license scanner in CI** with an allowlist (MIT/BSD/Apache-2.0); **LGPL flagged for explicit decision** (static-linking compliance is awkward on Apple platforms). Sparkle (MIT) passes.
- **Clean-room rule (in CONTRIBUTING; diligence material for any future audit/acquisition):** *No contributor writing Compote protocol/transport/plugin code may read KDE Connect, Valent, or GSConnect source. Permitted references: published protocol documentation (verify its license and comply), blog posts/talks, and packet captures of KDE Connect traffic on one's own devices. A contributor who has substantially read that GPL source in this domain writes design/spec notes only; someone else implements from the spec.* Studying architecture as prior art is fine — copyright protects expression, not ideas — and Compote's independent wire format is itself evidence of independent creation.
- **Trademark:** a real **commercial trademark search** for the product name before launch; never use "KDE Connect" in naming/marketing beyond factual nominative reference; no compatibility claims.
- **Privacy commitment** (marketable): local-only, no default telemetry, opt-in diagnostics — written into product copy and honored by the update/licensing plumbing.

## 10. MVP phasing (revised)

Each milestone ships something usable. **Do not start M1 coding until §5.2, §5.8, and §6's entitlement stub are specced** (the three items the architect gated on).

1. **M1 — Core link + foundations:** own protocol (`.proto` + prose spec), discovery, **QR + SAS pairing**, TLS/TOFU, session/router layer, reconnect, battery/ping. **Conformance rig + shared fixtures + fuzzing (the M1 success criterion).** Diagnostics (connection doctor, redacted log, export). Entitlement stub. Sparkle (Mac) + in-app updater (Android) scaffolding. Onboarding + Local-Network priming + full pairing UX.
2. **M2 — Small payloads:** clipboard (with secrecy rules + QS tile) + notification mirroring (reply/dismiss + **per-app filtering**). State-to-surface table + noise budget wired up.
3. **M3 — Files:** bidirectional resumable share; discoverable send paths.
4. **M4 — Photos:** manifest browsing, thumbnail grid, deletion reconciliation, import, optional auto-sync. (Revisit Play distribution here.)
5. **M5 — SMS + contacts:** SMS conversation mirror + send; contacts resolution. **M5b:** MMS attachments + group-MMS threading.

Accessibility (§7.9) and the licensing/entitlement flow (§6) are cross-cutting and land incrementally across M1–M2, not at the end.

## 11. Open questions

- **Name = Compote** (chosen 2026-07-24); remaining step is a formal **commercial trademark search** (classes 9 & 42) + domain/handle check before launch.
- **Pricing model + GA trial length** (post-beta). The beta ships free (§6); the paid model and trial length are set closer to general availability, along with the beta-user grandfathering decision.
- Exact protocol cert lifetime + rotation cadence (§5.3).
- **When to ship a Play `play` (SMS-less) build (~M4).** Google Play bans SMS permissions for non-default-SMS apps, so a texting-capable build can't live on Play — only the sideloaded `full` build can. The dormant `play` flavor is an SMS-stripped variant that *would* pass Play review; the question is when to publish it to reach the mass-market Play audience (with auto-updates and discovery) as a second front door, accepting that it can't include SMS. Likely worthwhile by ~M4, once files/photos/notifications/clipboard/contacts make a no-SMS build compelling on its own. Orthogonal to the free-vs-paid decision above.

---

*Superseded decisions (for the record): the original draft proposed re-implementing the KDE Connect protocol for ecosystem interop under GPL-3.0, with multi-channel distribution and an M1 success criterion of pairing against stock kdeconnect-android. All of that is void per the 2026-07-24 revision. The KonnectMac coordination question is closed — a proprietary product does not coordinate with a GPL project in the same niche.*
