<div align="center">

<img src="docs/superpowers/designs/icon/compote-merge-512.png" width="128" alt="Compote icon" />

# Compote

**A local-first companion that connects your Android phone to your Mac** — mirror notifications and SMS, browse contacts and photos, share files and clipboard, all over the local network or USB. No account, no cloud, end-to-end encrypted.

</div>

---

Compote pairs one Android phone with one Mac and keeps them in sync over a **pinned mutual-TLS** channel on your LAN (or a USB-tethered link). Everything stays between the two devices — nothing is ever sent to a server.

> **Note:** This is a portfolio/showcase project. It was built almost entirely through **subagent-driven development** with [Claude Code](https://claude.com/claude-code) — planned, implemented (TDD), architecturally reviewed, and merged by AI agents, then hardened via a full bug-review + coverage pass. The 255-commit `--no-ff` history reads as the whole build.

## Screenshots

<div align="center">

| Onboarding | Pairing (QR + SAS) | Connected hub |
|:---:|:---:|:---:|
| <img src="docs/superpowers/designs/reskin-macos-m1-onboarding-light.png" width="240"/> | <img src="docs/superpowers/designs/reskin-macos-m3-showcode-light.png" width="240"/> | <img src="docs/superpowers/designs/connected-macos-light.png" width="240"/> |

| Messages (SMS) | Photos | Contacts |
|:---:|:---:|:---:|
| <img src="docs/superpowers/designs/sms-macos-light.png" width="240"/> | <img src="docs/superpowers/designs/photos-macos-light.png" width="240"/> | <img src="docs/superpowers/designs/contacts-macos-light.png" width="240"/> |

**On the phone** — welcome / pairing · features & permissions · known devices · menu bar

<img src="docs/superpowers/designs/reskin-android-a1-light.png" width="180"/> &nbsp; <img src="docs/superpowers/designs/reskin-android-features-light.png" width="180"/> &nbsp; <img src="docs/superpowers/designs/known-devices-android-light.png" width="180"/> &nbsp; <img src="docs/superpowers/designs/reskin-macos-menu-light.png" width="240"/>

</div>

## Features

- 🔔 **Notifications** — mirror phone notifications to the Mac; dismiss from either side
- 💬 **Messages (SMS)** — read threads and send texts from your Mac *(sideload flavor only — Play policy)*
- 🖼️ **Photos** — browse the phone's gallery and download originals (verified, resumable)
- 👤 **Contacts** — search and view contacts (read-only)
- 📁 **Files** — send both directions via drag-and-drop / share sheet (SHA-256-verified, resumable)
- 📋 **Clipboard** — share text both ways
- 🔋 **Battery & liveness** — live battery state + a heartbeat that detects a dropped link in ≤60s
- 🔌 **Connectivity** — Wi-Fi *and* USB tethering; auto-reconnect to a remembered device
- 🎛️ **Per-capability toggles** — each feature is an independent switch that requests only its own permission

## How it works

Compote is two independently-built apps that speak one shared protocol:

- **Protocol** — a Protobuf `Envelope` (additive-only field numbering) is the single source of truth (`proto/compote.proto`), with generated Kotlin (lite) and Swift code.
- **Transport** — **mutual TLS 1.3** with per-device self-signed P-256 certificates and **TOFU certificate pinning** (`PinningTrustManager`). A changed identity is a hard reject. Discovery is Bonjour/`NsdManager` (`_compote._tcp`); the Mac listens on a **stable persisted port** so reconnect survives restarts even on networks that block mDNS.
- **Pairing** — **SAS** (ZRTP-style commit-then-reveal, MITM-resistant) *and* **QR** (fingerprint-verified, one-time token). No code-less pairing path, ever.
- **Session** — a persistent post-pair channel with off-main writes, a bidirectional 25s keepalive, and a foreground service on Android so the link survives backgrounding.
- **Identity at rest** — Android Keystore-sealed PKCS12; macOS Keychain (file-protected fallback under ad-hoc signing).

Sensitive content (notification/SMS bodies, clipboard, files) is **in-memory only** — no plaintext caches, no PII in logs.

### Cross-language interop rig

Because the two stacks are written independently (Kotlin + Swift), a **JVM ↔ Swift interop harness** (`tools/interop/run-interop.sh`) proves they genuinely interoperate over `127.0.0.1`, from the raw mTLS handshake up through every feature:

```
Phase A  raw mutual TLS 1.3 + certificate DER parity
Phase B  discover → SAS pair → reconnect → session (byte-identical SAS both stacks)
Phase C  QR-token pairing
Phase D  file transfer (round-trip both directions + interrupt/resume)
Phase E  photos (listing + thumbnails + download)
Phase F  SMS (conversations + thread + send + incoming)
Phase G  contacts (list + search + detail)
```

## Tech stack

| | Android | macOS |
|---|---|---|
| Language | Kotlin 2.3 | Swift 6.3 |
| UI | Jetpack Compose (Material 3) | SwiftUI (Liquid Glass) |
| Crypto/TLS | BouncyCastle + JSSE | Network.framework + swift-crypto/-certificates |
| Build | Gradle 9.3 / AGP 9, JDK 25 | Xcode 26 / SPM |
| Tests | JUnit + Robolectric, JaCoCo | XCTest + coverage, `swift test` |
| e2e | Maestro (`.maestro/`) | self-tests + snapshots |

## Repository layout

```
proto/                     Protobuf protocol + PROTOCOL.md (source of truth)
android/
  core/protocol            generated protocol types
  core/transport           mTLS, framing, pairing (SAS/QR), file-transfer engine, trust store
  core/session             packet router, plugin registry, connection state machine
  app/                     Compose UI, session, the six feature plugins, pairing
macos/
  CompoteProtocol/         Swift package: protocol + CompoteTransport (mirror of core/transport)
  Compote/                 SwiftUI app + CompoteTests (XCTest)
tools/interop/             JVM↔Swift cross-language acceptance rig (Phases A–G)
tools/coverage/            JaCoCo + Swift coverage report
.maestro/                  Android e2e flows
docs/                      RELEASE.md, MANUAL-TEST-PLAN.md; superpowers/ has SECURITY.md, design docs, screenshots
```

## Building

See **[`docs/RELEASE.md`](docs/RELEASE.md)** for the full flow (signing, notarization, updater). Quick start:

```bash
# Android
cd android && ./gradlew :app:assembleFullDebug          # full flavor (includes SMS)

# macOS
xcodebuild -scheme Compote -project macos/Compote/Compote.xcodeproj -configuration Debug build

# Cross-language interop rig (proves the two stacks interoperate)
./tools/interop/run-interop.sh                           # expects Phases A–G PASS

# Coverage
./tools/coverage/report.sh
```

> `full` is the sideloadable flavor (includes SMS); `play` strips SMS entirely to satisfy Google Play's restricted-permission policy — a Gradle gate (`verifyPlayHasNoSms`) enforces it.

## Testing & quality

- Cross-language interop rig (Phases A–G) as the acceptance gate
- Unit coverage ≥80% on logic across both codebases (core layers 90–98%)
- Maestro e2e for Android UI flows; XCTest + self-tests on macOS
- A full architect hardening review (`docs/superpowers/hardening-review.md`) with every P0/P1/P2 fixed
- Threat model in [`docs/superpowers/SECURITY.md`](docs/superpowers/SECURITY.md)

## Documentation

- [`docs/superpowers/specs/`](docs/superpowers/specs) — the original design spec
- [`proto/PROTOCOL.md`](proto/PROTOCOL.md) — the wire protocol
- [`docs/superpowers/SECURITY.md`](docs/superpowers/SECURITY.md) — threat model + controls
- [`docs/MANUAL-TEST-PLAN.md`](docs/MANUAL-TEST-PLAN.md) — end-to-end manual checklist

## License

[MIT](LICENSE) — do whatever you like. Third-party dependencies are all permissively licensed (Apache-2.0 / BSD / MIT-style); there is no copyleft anywhere in the tree.

---

<div align="center"><sub>Built with <a href="https://claude.com/claude-code">Claude Code</a> — planned, implemented, reviewed, and hardened by AI agents.</sub></div>
