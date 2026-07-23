# Tandem — Android ⇄ macOS Companion App: Design Document

**Date:** 2026-07-22
**Status:** Draft for review
**Working name:** Tandem (verify trademark/app-store availability before release; alternatives considered: Tether, DroidDock, Symbio, Crosslink)

## 1. Overview

Tandem is a pair of apps — a Kotlin/Jetpack Compose Android app and a Swift/SwiftUI macOS menu bar app — that integrate an Android phone with a Mac: messages (SMS), file transfer, photo browsing/sync, contacts, notification mirroring, and clipboard sharing. It fills the gap of a maintained "Phone Link for Mac": Windows has Phone Link and Sefirah, Linux has KDE Connect/GSConnect, macOS has only a minimally maintained KDE Connect port.

Both apps speak the **KDE Connect protocol (v7/v8)** — re-implemented, not copied — so each side also interoperates with the existing KDE Connect ecosystem (kdeconnect-android, Valent, kdeconnect-kde). All communication is local-network only, end-to-end TLS encrypted, with no cloud account.

**Market context — Quick Share ⇄ AirDrop interop (2025–2026):** Google enabled AirDrop-compatible Quick Share on the Pixel 10 (Nov 2025), expanding to Pixel 9 and, via One UI 8.5, to Galaxy S26-era Samsungs plus select Oppo/OnePlus/Xiaomi models in 2026. This natively covers *ad-hoc, manual file transfer* between newer Android phones and Macs (Finder → AirDrop → "Everyone for 10 minutes"). It has no public API, works only on a limited device list, and does nothing for messages, notifications, clipboard, contacts, photo-library browsing, or continuous sync. Implication for this design: keep the file-share feature (M3) deliberately modest — its value is the paired, zero-friction channel and coverage of devices without the interop — and treat the non-file features as the differentiating core.

## 2. Goals

- One-time pairing, then automatic, reliable reconnection with zero user effort.
- From the Mac: read/send SMS, browse/import photos, send/receive files, view contacts, see/dismiss/reply to phone notifications, push/pull clipboard.
- Native look and feel on both platforms.
- Day-one utility: the Mac app works with the existing KDE Connect Android app, and the Android app works with Valent/kdeconnect-kde on Linux.

## 3. Non-goals (v1)

- RCS/iMessage (no public API; SMS only).
- Screen mirroring (scrcpy already does this best; may launch it as an integration later).
- Internet/relay connectivity (LAN + BLE wake-up only).
- Windows/Linux desktop clients.
- Calls/telephony relay.

## 4. Hard constraints (researched, current as of July 2026)

1. **Google Play forbids SMS permissions** for non-default-SMS-handler apps. → Two Android build flavors: `play` (no SMS) and `full` (F-Droid/sideload, with SMS). Document Android 13+ "Restricted Settings" unlock for sideloaded notification-listener access.
2. **Android 10+ blocks background clipboard reads.** Phone→Mac clipboard is user-initiated (Quick Settings tile + persistent-notification action); Mac→phone is automatic.
3. **macOS 15+ Local Network privacy prompt**: `NWBrowser`/`NWListener` can look "ready" while blocked. The Mac app must detect `PolicyDenied` in `stateUpdateHandler` and guide the user to System Settings → Privacy & Security → Local Network.
4. **Android 15/16 background limits**: persistent link runs as a `connectedDevice` foreground service (exempt from the 6h `dataSync` cap). CompanionDeviceManager (CDM) association grants background exemptions and BLE presence wake-up. Bulk photo sync runs under WorkManager (unmetered + charging constraints), never a long `dataSync` FGS.
5. **Play's photo/video policy**: `READ_MEDIA_IMAGES`/`READ_MEDIA_VIDEO` require a declaration form; photo sync/backup is an accepted category — approvable, unlike SMS.
6. **macOS 26 (Tahoe)**: `openSettings`/`SettingsLink` from `MenuBarExtra` is broken → manually managed Settings window.

## 5. Architecture

```
┌─ Android app (Kotlin + Compose) ───────┐      ┌─ macOS app (Swift + SwiftUI) ──────────┐
│ UI: pairing wizard, permissions        │      │ MenuBarExtra (.window style):          │
│     checklist, settings                │ mDNS │   status, battery, quick actions,      │
│ ConnectionService (connectedDevice FGS)│  +   │   drag-file-to-send                    │
│ CDM association + BLE wake             │ UDP  │ Main window: sidebar → Messages /      │
│ Plugin modules:                        │ 1716 │   Photos / Files / Contacts /          │
│   sms / notifications / contacts /     │  +   │   Notifications                        │
│   photos / share / clipboard / battery │ TLS  │ Core: Network.framework (NWListener,   │
│ Core: protocol engine, TOFU cert store │◄────►│   NWBrowser, NWConnection+TLS),        │
│   (Android Keystore), Room DB          │      │   Keychain cert store, SQLite cache    │
└────────────────────────────────────────┘      └────────────────────────────────────────┘
```

### 5.1 Module layout

**Android** (Gradle modules):
- `:core:protocol` — packet types, serialization, capability negotiation. Pure Kotlin, no Android deps (unit-testable on JVM).
- `:core:transport` — discovery (NsdManager + UDP broadcast), TLS sockets, pairing/TOFU trust store, payload side-channels.
- `:plugins:*` — one module per feature (`sms`, `notifications`, `contacts`, `photos`, `share`, `clipboard`, `battery`). Each declares its packet capabilities and is independently toggleable. `sms` is included only in the `full` flavor.
- `:app` — Compose UI, ConnectionService, CDM integration, DI wiring (Hilt).

**macOS** (Swift packages):
- `TandemProtocol` — packet model + codec (pure Swift, unit-testable).
- `TandemTransport` — Bonjour discovery, `NWConnection` TLS, Keychain-backed TOFU store, payload channels.
- `TandemPlugins` — per-feature handlers mirroring the Android plugin set.
- `TandemApp` — SwiftUI menu bar + main window + Settings.

Each unit answers: *what does it do* (one feature or one layer), *how do you use it* (packet-in/packet-out interfaces), *what does it depend on* (plugins depend on protocol+transport, never on each other).

### 5.2 Protocol

KDE Connect protocol v7/v8 (community reference: valent.andyholmes.ca/documentation/protocol.html):
- **Discovery:** mDNS (`_kdeconnect._udp`) + UDP broadcast identity packets on port 1716; manual add-by-IP fallback (multicast is unreliable on many home APs).
- **Transport:** TCP (1716–1764) upgraded immediately to TLS 1.3 with self-signed per-device certificates.
- **Trust:** TOFU certificate pinning keyed by `deviceId`; pairing shows the same short verification code (hash of both certs) on both screens (v8 SAS check, defeats first-pair MITM). Certs stored in Android Keystore / macOS Keychain.
- **Messages:** newline-delimited JSON packets; capability negotiation via `incomingCapabilities`/`outgoingCapabilities` in the identity packet. Custom features use namespaced packet types (`tandem.*`) so interop with stock KDE Connect degrades gracefully.
- **Bulk payloads:** side-channel TLS sockets advertised via `payloadTransferInfo` so file/photo bytes never block the control channel.

### 5.3 Feature designs

- **SMS** (`full` flavor only): `Telephony.Sms`/`Mms` providers + `SMS_RECEIVED` receiver; KDE Connect packet types (`kdeconnect.sms.request_conversation`, `kdeconnect.sms.messages`). Mac renders a conversation list + thread view; send via `SmsManager`.
- **Notifications:** `NotificationListenerService`; mirror post/remove, dismissal sync both ways, inline reply via `RemoteInput`. Mac shows native `UserNotifications` with reply where available.
- **Contacts:** `ContactsContract` → vCards (`kdeconnect.contacts.response_vcards`); Mac caches and displays; used to resolve names/avatars in Messages. Read-only in v1.
- **Photos:** manifest-first browsing — Mac requests a paged manifest from `MediaStore` (id, date, size, mime, dimensions); thumbnails via `ContentResolver.loadThumbnail()` (OS cache); full-res lazily. Incremental change detection via `MediaStore.getGeneration()`. Mac caches thumbnails keyed by (id, generation) in SQLite. Optional one-way camera-roll auto-import under WorkManager.
- **Files:** push in both directions (`kdeconnect.share.request` + payload channel); chunked, offset-resumable, hash-verified, temp-file + atomic rename. Drag-and-drop onto the menu bar icon or into the window; Android share-sheet target. Scope stays modest per the Quick Share ⇄ AirDrop market-context note: no attempt to out-feature ad-hoc transfer tools; the win is the always-paired channel and universal device coverage.
- **Clipboard:** Mac→phone automatic; phone→Mac via QS tile / notification action (constraint #2). Optional documented adb `READ_LOGS` workaround for power users.
- **Battery/status:** battery level + charging state in the menu bar popover; find-my-phone ring.

### 5.4 Error handling

- **Connection lifecycle:** state machine per device (discovered → pairing → connected → degraded → offline) with exponential-backoff reconnect; BLE presence (CDM on Android, CoreBluetooth advertise on Mac) triggers reconnect attempts.
- **Local Network denial (macOS):** detect `PolicyDenied` and show an inline banner with a deep link to System Settings; never spin silently.
- **Permission regressions (Android):** each plugin reports its permission state; the Mac UI shows per-feature "needs attention on phone" rather than failing silently.
- **Transfers:** per-file journal (file id, offset, hash) so interrupted batches resume at file+offset; corrupt resume states restart the file.
- **Protocol version/capability mismatch:** features absent from the peer's capabilities are hidden, not errored (graceful degradation against stock KDE Connect peers).

### 5.5 Testing

- Protocol/codec layers are platform-free → plain unit tests (JUnit / swift-testing), including golden-packet fixtures captured from real KDE Connect traffic.
- Transport: loopback integration tests (two in-process endpoints pairing over localhost TLS); fuzz malformed packets.
- Interop suite: CI job pairing each app against stock kdeconnect (kdeconnect-android emulator image; kdeconnect-kde in a Linux container) exercising pair, share, clipboard, notification packets.
- Plugin logic behind interfaces with fake content providers / fake listeners; Compose UI tests and XCUITest for pairing and the main flows.
- Manual test matrix: Android 13/15/16 (Restricted Settings path), macOS 15/26 (Local Network prompt path).

## 6. UI/UX

**Pairing (the make-or-break moment):** open both apps on the same Wi-Fi → device appears in both → tap → both screens show the same short code → confirm. One-time; afterwards reconnection is automatic and invisible.

**Mac:**
- Menu bar first: `MenuBarExtra` (`.window` style) popover with phone name, battery, connection state, clipboard push, ring-my-phone, recent transfers; drop a file on the icon to send.
- Main window: sidebar (Messages, Photos, Files, Contacts, Notifications) with native SwiftUI idioms, SF Symbols, system materials — a Mac app, not a port.
- Manually managed Settings window (constraint #6).

**Android:**
- Deliberately minimal plumbing: Material 3 + dynamic color. Screens: pairing (device list/QR + code confirmation), permissions checklist wizard (explains each grant and deep-links to it, including the Restricted Settings flow on sideloads), settings/toggles per plugin.
- Persistent notification with quick actions (send clipboard, disconnect) + Quick Settings tile.

## 7. Distribution

- **Android:** `full` flavor on F-Droid/GitHub releases (all features); `play` flavor on Google Play (no SMS; photos via declaration form). Same package base, feature flags by flavor.
- **macOS:** Developer-ID signed + notarized direct download and Homebrew cask (sandboxed Mac App Store build deferred; needs `network.server`/`client` entitlements and review risk).
- License: GPL-3.0 (ecosystem-compatible; note we re-implement the protocol, so this is a choice, not an obligation).

## 8. MVP phasing

1. **M1 — Core link:** discovery, pairing, TLS/TOFU, reconnect, battery/ping. Success: pairs with stock KDE Connect Android app.
2. **M2 — Small payloads:** clipboard + notification mirroring (with reply/dismiss).
3. **M3 — Files:** bidirectional share with resume, drag-and-drop UX.
4. **M4 — Photos:** manifest browsing, thumbnail grid, import, optional auto-sync.
5. **M5 — SMS (`full` flavor) + contacts.**

Each milestone ships something usable; M1–M4 are Play-safe.

## 9. Open questions

- Final name/trademark check (working name: Tandem).
- Whether to contribute to/coordinate with KonnectMac rather than compete (same protocol, same platform gap — worth a look before M1 is deep).
- Play flavor: ship at all in v1, or F-Droid-only first?
