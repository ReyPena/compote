# Compote — Security & Threat Model (v1, pre-release)

Status: normative for the v1 release. Produced by the pre-release security-review pass
(`docs/superpowers/plans/2026-07-30-security-review-pass.md`). Companion document:
`docs/superpowers/security-findings.md` (prioritized findings). Protocol source of truth:
`proto/PROTOCOL.md`.

Compote is a commercial, local-first companion that links one Android phone and one Mac over a
**pinned mutual-TLS** channel on the LAN or a USB-tethered link. There is no cloud, no account, no
relay, and no telemetry. This document states what we protect, who we protect it from, the controls
that enforce it, and the residual risks we consciously accept for v1.

---

## 1. Assets

| Asset | Where it lives | Sensitivity |
|---|---|---|
| **Message content in transit** — notification title/body, clipboard text, SMS bodies/addresses, contact names/numbers/emails, file bytes, photo listings/thumbnails | On the wire (encrypted session); in-memory models on each side | High → SMS/clipboard/notifications routinely carry 2FA/OTP codes |
| **Received files & photos at rest** | User-chosen destination (`~/Downloads` on Mac; SAF/MediaStore on Android) + a temporary `.part` staging file | High |
| **Contacts / PII** | In-memory only during a `contacts`-enabled session | High (personal + professional network) |
| **Device identity private keys** | Android: PKCS#12 blob AES-256-GCM-sealed by a non-exportable Android-Keystore key. Mac: Keychain (data-protection) with a `.completeFileProtection` container-file fallback | Critical — compromise permits peer impersonation |
| **The pairing secret** — SAS nonces (`nonce_i`/`nonce_r`), the QR one-time token, the cert fingerprint | Transient, per pairing attempt, in memory | Critical during the ~120 s pairing window |
| **The trust store (pins)** — `device_id → pinned leaf cert DER` | App-private file store on each device | High — the root of all post-pairing trust |

---

## 2. Adversaries

- **A1 — LAN attacker.** Same Wi-Fi/subnet; can scan ports, connect to the Mac's advertised
  `_compote._tcp` listener, and send/replay frames. Cannot break TLS 1.3 and holds no pinned identity.
- **A2 — On-path / MITM.** Can intercept, drop, and re-inject traffic and terminate both TLS legs
  during pairing (the classic evil-twin / ARP-spoof position). Goal: get both humans to pin a
  channel it controls.
- **A3 — Malicious paired peer.** A device that legitimately paired once and now sends hostile
  frames: path-traversal filenames, oversized offers, out-of-order chunks, malformed protobuf,
  capability over-claims, frames for capabilities that are off.
- **A4 — Lost / stolen device.** Physical possession of an unlocked or locked phone or Mac; goal is
  the at-rest assets (keys, pins, received files, any lingering plaintext).
- **A5 — Malicious app on the phone.** Another installed app trying to reach Compote's data,
  broadcasts, or exported components, or to read what Compote wrote to shared storage.

---

## 3. Controls by asset / adversary

### 3.1 Transport & identity (A1, A2)
- **TLS 1.3 only, mutual auth, both stacks.** Android `Tls.sslContext` pins `enabledProtocols =
  ["TLSv1.3"]` and installs a `PinningTrustManager`; macOS `TlsEndpoint.makeTLSOptions` sets
  min=max=`.TLSv13` and `peer_authentication_required` and enforces pinning in a
  `sec_protocol_options_set_verify_block`. Every socket on both link types is built through these
  paths — there is no unpinned/plaintext socket in the product.
- **TOFU pinning keyed by `device_id` + leaf-cert DER.** `evaluate()` returns `UNKNOWN` (unpaired),
  `TRUSTED` (pin matches presented DER byte-for-byte), or `CHANGED` (pin exists, DER differs).
- **Per-device self-signed P-256 identity**, generated once and persisted (Android Keystore-sealed
  PKCS#12; Mac Keychain). Stable DER across launches, so a legitimate reconnect is never mistaken
  for an identity change.

### 3.2 Pairing (A1, A2)
- **Two verification paths, no code-less path.** QR (primary) and SAS (fallback). Every
  `PairingRequest` carries a 32-byte `nonce_commit`, so a downgrade-to-code-less request is
  unrepresentable on the wire (`PROTOCOL_INCOMPATIBLE` on a bad/absent commit).
- **Commit-then-reveal SAS** (`Pairing.initiator`/`responder`, both stacks) closes the offline
  nonce-grinding MITM: the initiator publishes `SHA-256(nonce_i)` before either raw nonce is
  revealed; the responder verifies the reveal against the commitment (`MessageDigest.isEqual` /
  `Sas.commit(nonceI) == commit`) **before** deriving the SAS or pinning. The 6-digit SAS is a
  channel-binding hash over both leaf certs (raw observed DER, never re-encoded) and both nonces, so
  a MITM presenting different certs to each side produces different codes on the two screens.
- **QR path** carries displayer→scanner auth (cert fingerprint, verified constant-time against the
  presented leaf before any auto-pin) and scanner→displayer auth (single-use, TTL-bounded token).
  Fingerprint mismatch or missing token → fail closed, no pin.
- **Two-sided pinning.** A side pins only when its own decision is ACCEPT *and* it received the
  peer's `PairingConfirm{ACCEPT}`. Any reject/timeout/drop/commit-failure → no pin.
- **Abuse bounds.** `PAIRING_RATE_LIMIT` (per device_id and per source IP), `PAIRING_TIMEOUT`
  (120 s), `UNPAIRED_IDLE_TIMEOUT`, single-use QR token. The Mac, which is the pairing responder,
  enforces the rate limit in `PairingRateLimiter`; it counts connections that send a
  `PairingRequest` and is kept in memory, so it resets when the app restarts.

### 3.3 Reconnect & steady state (A1, A2, A3)
- **Identity-changed = hard reject, never a silent re-TOFU.** A pinned `device_id` presenting a
  different DER → `PairingResponse{REJECT, IDENTITY_CHANGED}` (responder) or `.identityChanged` with
  no wire traffic (initiator), plus the TLS-layer `CHANGED` rejection — defense in depth at both the
  TLS and application layers.
- **Reconnect adopts only pinned.** `PeerDial.reconnect` / macOS `.ready` path hand back a session
  **only** on `TRUSTED`; an `UNKNOWN`/`CHANGED` outcome is closed and dropped — a reconnect never
  re-pairs.
- **Half-open recovery is bounded.** A `PairingRequest` from an already-pinned peer is treated as a
  re-pair **only** when the presented DER matches the pin (idempotent re-pin); a different DER is
  `IDENTITY_CHANGED`.
- **Disconnect keeps the pin; Forget unpins.** `ConnectionCoordinator` holds no trust store and
  never mutates pins; `disconnect()`/`onDrop()` only end the live session. Unpinning happens solely
  through Forget (`TrustStore.unpin` + roster `clear()`).

### 3.4 USB inbound listener (A1, A3) — `TetherListener` (Android)
The phone's only inbound socket. Hardened on four axes, all verified:
1. **Bound to the tether interface IP only** (`192.168.42.x`), never the wildcard — unreachable
   from Wi-Fi/LAN. If no tether IP is known it refuses to arm.
2. **Armed only when already paired + tethered + not user-disconnected** (`rememberedDevice != null
   && tetherIp != null && !userDisconnected`), and torn down on disconnect/forget/cleanup.
3. **Trust-only, no pairing choreography.** Each accepted socket runs `Connection.establish`
   (mTLS + Identity + `trustStore.evaluate` only) and is adopted **only** on `TRUSTED`; an
   `UNKNOWN`/`CHANGED` peer is dropped at the 15 s handshake bound. `nonce_r` is never revealed to a
   stranger; the 120 s pairing window is never entered on this path.
4. **Bounded lifecycle** — daemon accept thread, idempotent `close()` that unblocks `accept()` and
   joins the thread, so no socket/thread accumulates across USB up/down cycles.

The Mac's Wi-Fi listener (`ListenerService`) is pairing-capable but guarded: a connection that does
not finish its TLS handshake within 30 s is closed, one pairing is in flight at a time (extra inbound
dropped), an accept watchdog tears down a stalled inbound (after 30 s in reconnect/steady-state, or
150 s while a pairing code is on screen, so a stranger cannot park the slot), and the same TLS
pinning verify block runs on every accept.

### 3.5 Frame / parser hardening (A1, A2, A3)
- **`MAX_FRAME_BYTES` = 16 MiB enforced before allocation** on both stacks (`FrameStream.read`,
  `FrameCodec.decode`); over-long varints (> 64 bits) rejected; malformed protobuf rejected. The
  `proto/fixtures/invalid/*` corpus (truncated varint/frame, frame-too-large, malformed message,
  length overflow, varint-too-long) is exercised by conformance on both stacks — no allocation DoS
  through the length prefix.
- **Unpaired connections are pairing-only**: only `Identity` + the three pairing bodies are accepted
  before pinning; any feature body pre-pin drops the connection.

### 3.6 Per-plugin sensitive data (A3, A4)
- **Encrypted-session-only + capability-gated.** No feature body flows unless the capability is
  enabled AND negotiated on both peers AND the OS permission is granted. `isCapabilityEnabled =
  intentOn ∧ (!requiresPermission ∨ granted)`; the advertised set is derived from live grants and
  recomputed on resume, so a permission revoke drops the capability. `CapabilityRequest` only
  surfaces the OS prompt — it never auto-enables and never grants trust.
- **No plaintext at-rest cache.** Verified across both stacks: notifications, clipboard, SMS,
  contacts, photos all live in in-memory `@Observable`/model state and are cleared on
  `detach`/disconnect/capability-off/forget. No `UserDefaults`/`NSCache`/Core Data (Mac) and no
  Room/SQLite/DataStore/content-in-`SharedPreferences` (Android) hold plugin content. The only
  persisted state is crypto identity, cert pins, a display-only remembered-device record, and
  per-capability toggle intent booleans — none of which is message content.
- **No PII/content in logs.** Full sweep of both stacks: every log that could touch content
  (clipboard/SMS/contacts/notification text, pairing secrets, keys) is either metadata-only or
  compiled out via `BuildConfig.DEBUG` / `#if DEBUG`. The PII-handling bridges
  (`SmsBridge`/`ContactsBridge`/`PhotoBridge`/`FileTransferBridge`, `NotificationMirror`,
  `ClipboardSync`) contain no content logging.
- **File/photo transfer** — attacker-controlled `FileOffer.name` is reduced to a safe bare basename
  (strips directory components and `/`+`\`, drops control/NUL, neutralizes empty/dot-only, caps
  length); streamed writes are bounded to `offer.size` (reject + delete part on overflow /
  out-of-order); the whole-file SHA-256 + size is verified **before** an atomic rename onto the
  destination, so a torn/partial file is never observed and a hash mismatch is discarded.

### 3.7 SMS flavor / policy gate (A5, store policy)
- SMS ships in the **`full` (sideload) flavor only.** The SMS permissions
  (`READ_SMS`/`RECEIVE_SMS`/`SEND_SMS`) and the `SMS_RECEIVED` receiver live only in
  `src/full/AndroidManifest.xml`; the `SmsPlugin` lives in `src/full`; the `play` flavor ships a
  stub `smsSupport.available = false`. **Proven:** the `play` merged manifest contains **zero** SMS
  `uses-permission` entries and no `SmsReceiver`; the `SMS_RECEIVED` receiver is additionally
  `android:enabled="false"` and flipped on only while `messages` is enabled, and is
  `BROADCAST_SMS`-protected (system-only sender).

### 3.8 At-rest key protection (A4)
- Android identity key is non-exportable and hardware-backed where available (Android Keystore
  AES-256-GCM sealing the PKCS#12 blob). Mac identity uses the data-protection Keychain
  (`kSecAttrAccessibleAfterFirstUnlock`) with a `.completeFileProtection` fallback file. macOS app
  is sandboxed with least-privilege entitlements (network client/server, user-selected +
  downloads read-write only).

---

## 4. Residual risks explicitly accepted for v1

1. **No relay / remote access.** Compote is LAN + USB only by design; off-network reachability is a
   deferred feature, not a v1 gap.
2. **Partial `.part` staging files are kept for a while.** A mid-transfer disconnect intentionally
   retains the partial (for resume), so partial received file/photo bytes can persist at rest in
   app-private/container storage. They are purged on Forget, and the Mac also deletes those older
   than 24 h at launch (findings SF-1). App-sandboxed, only reachable under device compromise (A4).
3. **Clipboard loop-guard retention.** The last sent/applied clipboard value is held in memory (for
   echo suppression) until session stop/overwrite. In-memory only, never persisted/logged, and the
   live OS pasteboard already holds the same value — no added exposure.
4. **Android clipboard foreground limitation.** Android 10+ restricts clipboard read to the
   foreground app/IME, so Android→Mac sharing is best-effort (foreground / explicit send). This is a
   platform constraint, communicated honestly in the UI, not a security defect.
5. **Filename display-spoofing on Mac.** Bidi/format/C1 Unicode scalars are not stripped from
   received filenames, and leading-dot dotfiles are permitted. These are contained to the user's
   chosen download directory (no path traversal); the risk is Finder display spoofing only.
6. **Cross-volume atomic-rename fallback (Mac)** is a non-atomic copy when `~/Downloads` is on a
   different volume than the container tmp (rare). The copied bytes are already fully hash-verified;
   only atomicity, not integrity, is relaxed on that path.
7. **QR→SAS "fallback" on the Mac show-code screen** (`allowSasFallback: true`). Because the Mac
   shows a QR and a type-in address simultaneously, a token-less request is served the SAS path
   instead of being rejected. This is not an attacker downgrade: the SAS path still requires the
   human to compare 6 digits on both screens and is protected by commit-then-reveal.
8. **Least-privilege nit (Android FILES).** The `files` capability requests `READ_MEDIA_VIDEO` /
   `READ_EXTERNAL_STORAGE` broader than the SAF/MediaStore transfer path strictly needs. It does not
   over-claim to the Mac; a least-privilege tightening is deferred.
9. **DEBUG-gated scaffolding.** Loopback pairing, self-tests, and debug snapshots (which do log
   pairing secrets on synthetic identities) are excluded from release via `BuildConfig.DEBUG` /
   `#if DEBUG` and, on the Mac, an explicit `--…-selftest` argument. Release builds MUST NOT define
   DEBUG — recommend a build-time assertion (findings SF-5).
10. **No external penetration test yet.** Recommended pre-GA as a follow-up; out of scope for this
    internal pass.

---

## 5. Crypto summary

- **Transport:** TLS 1.3 (min=max), mutual auth, per-device self-signed **P-256 (secp256r1)** leaf,
  `SHA256withECDSA`. Trust is TOFU cert-DER pinning keyed by `device_id`; DER is compared
  byte-for-byte.
- **Pairing:** SAS = `SHA-256("compote-sas-v1" ‖ LP(cert_lo) ‖ LP(nonce_lo) ‖ LP(cert_hi) ‖
  LP(nonce_hi))` → first 4 bytes big-endian mod 10⁶, zero-padded to 6 digits. Commitment =
  `SHA-256(nonce)`. 32-byte nonces, 16-byte QR token. Constant-time comparisons for commit verify
  (`MessageDigest.isEqual` / `==` on `Data`), fingerprint (`QrToken.verifyPresentedCert`), and token
  (`MessageDigest.isEqual`).
- **At-rest sealing:** Android AES-256-GCM via a non-exportable Android-Keystore key; Mac
  data-protection Keychain + `.completeFileProtection`.
- **Libraries:** BouncyCastle `bcprov/bcpkix-jdk18on:1.78.1` (cert generation, Android), JDK JSSE
  (TLS); Apple `swift-crypto` 3.x, `swift-certificates` 1.x, `swift-asn1` 1.x, and
  Security/Network.framework (Mac). protobuf-javalite 4.35.1 / swift-protobuf 1.x. All permissive
  (Apache-2.0 / BSD-3 / MIT-style) — **no GPL/copyleft in shipped code**, and the tree is clean-room
  (no KDE Connect source). BouncyCastle 1.78.1 is stale (~2024); bump recommended (findings SF-6).

---

## 6. Reporting a vulnerability

If you believe you have found a security issue in Compote, please report it privately rather than
opening a public issue. Email **security@compote.app** with a description, reproduction steps, and
the affected version. We aim to acknowledge within 3 business days and to coordinate disclosure
after a fix ships. Please do not test against devices or networks you do not own or have explicit
permission to test. There is no bug-bounty program at this time; we credit reporters in release
notes unless anonymity is requested.

*(Replace the contact address above with the project's real security contact before publishing.)*
