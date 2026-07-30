# Compote — Security Findings (pre-release pass)

Produced by `docs/superpowers/plans/2026-07-30-security-review-pass.md`. Threat model:
`docs/superpowers/SECURITY.md`. This is an audit; no code was changed. Severity tiers:

- **MUST-FIX** — blocks release.
- **SHOULD-FIX** — fix before GA (v1 general availability); acceptable in a beta build with the
  residual risk documented.
- **ACCEPTED-RISK (v1)** — consciously accepted; documented in `SECURITY.md §4`.

## Verdict

**MUST-FIX: 0. SHOULD-FIX: 9. ACCEPTED-RISK: 9.**

The core trust surfaces — pinned mutual-TLS on every socket (both link types), TOFU with no silent
re-pair, commit-then-reveal SAS (grinding-resistant), QR fingerprint + one-time token, identity-
changed hard reject, two-sided pin-after-confirm, disconnect-keeps-pin / forget-unpins, the hardened
USB inbound listener, the 16 MiB frame bound, the SMS `play`-flavor zero-permission gate, no
plaintext at-rest content cache, no content/PII in logs, no committed secrets, no GPL/copyleft, and
clean-room provenance — are all implemented correctly and verified first-hand. **No finding rises to
release-blocking.** The app is **releasable once (or even before) the SHOULD-FIX items are
addressed**; SF-1 (purge partial transfers on Forget) is the one most worth doing before any public
build ships.

---

## MUST-FIX

None.

---

## SHOULD-FIX (pre-GA)

### SF-1 — Orphaned `.part` staging files have no TTL/GC and survive Forget (both stacks)
- **Where:** Android `android/core/transport/src/main/kotlin/app/compote/transport/FileTransfer.kt:269`
  and `:315` (interrupt retains the part), `android/app/src/main/java/app/compote/session/FileTransferBridge.kt:50`
  (staging dir created, never swept). macOS
  `macos/CompoteProtocol/Sources/CompoteTransport/FileTransfer.swift:200` +
  `macos/Compote/Compote/FileTransferService.swift:96` (container tmp, never swept);
  `AppState.peerForgotten` clears in-memory state but not the temp dir.
- **Attacker + impact:** A4 (lost/stolen device). A mid-transfer disconnect intentionally retains the
  partial received file/photo bytes for resume, but nothing ever deletes them. Partial sensitive
  content persists at rest in app-private/container storage indefinitely — including after **Forget**,
  where resume across a re-pair is impossible, so the bytes are dead weight that is never purged.
- **Fix:** sweep the staging dir on launch and on Forget/unpair — delete `.part` files older than a
  bounded TTL (e.g. 24–72 h) and delete all of them on Forget. At minimum, purge on Forget.
- **Rationale for SHOULD not MUST:** app-sandboxed, not world-readable; requires local device
  compromise. Already a consciously-deferred carry-forward. Recommend fixing before any public build.

### SF-2 — macOS SMS model does not re-gate late inbound frames on `enabled`
- **Where:** `macos/Compote/Compote/MessagesModel.swift:272` (`applyConversationList`), `:285`
  (`applyThread`), `:306` (`applySendResult`), `:326` (`applyIncoming`).
- **Attacker + impact:** A3 / race. When the phone toggles `messages` off mid-session,
  `setEnabled(false)` runs `clearAll()`, but a frame already queued on the main actor can apply
  afterward and repopulate `conversations`/`messages` with SMS bodies/addresses **after** the
  capability is off, lingering in memory until the next clear. Brief in-memory re-materialization of
  already-received content; not persisted, not logged.
- **Fix:** add `guard enabled else { return }` at the top of the four appliers, mirroring
  `ContactsModel.swift:249,263`, which already does this correctly.

### SF-3 — macOS Photos model has the same late-frame gap
- **Where:** `macos/Compote/Compote/PhotoGallery.swift:200` (`applyListing`), `:212`
  (`applyThumbnail`).
- **Attacker + impact:** A3 / race. A listing/thumbnail frame arriving after `photos` is toggled off
  repopulates the in-memory listing/thumbnail cache. Same class and severity as SF-2.
- **Fix:** add `guard enabled else { return }` to both appliers.

### SF-4 — Over-long file *extension* bypasses the macOS basename length cap
- **Where:** `macos/CompoteProtocol/Sources/CompoteTransport/FileTransfer.swift:43-57` (`capLength`).
- **Attacker + impact:** A3. For a name like `"a." + <300 chars>`, `pathExtension` treats the whole
  300-char tail as the extension, the budget collapses to 1, and the sanitized name stays ~302 bytes;
  the `<name>.<16hex>.part` filename then exceeds `NAME_MAX` (255) and `createFile` throws **after**
  `FileAccept` was already sent — the exact post-accept failure the code tries to avoid. Not a
  traversal (still a single component inside the destination); a robustness/DoS-of-one-transfer bug.
- **Fix:** cap the total (stem + extension) unconditionally, or verify the final `.part` filename is
  ≤ 255 bytes and truncate the extension too. (The Android `capLength` has the analogous shape at
  `FileTransfer.kt:88-98` and should be reviewed for the same case.)

### SF-5 — SMS flavor gate has no CI assertion (regression risk)
- **Where:** `android/app/build.gradle.kts`, `.github/workflows/protocol-conformance.yml`.
- **Attacker + impact:** store-policy / release risk. The `play` merged manifest is currently
  zero-SMS (verified), but nothing in CI **enforces** it. A future edit that leaks an SMS permission
  into `src/main` would silently re-arm the Play build and risk a policy rejection.
- **Fix:** add a CI step that assembles/processes the `play` manifest and asserts it contains no
  `READ_SMS`/`RECEIVE_SMS`/`SEND_SMS` and no `SmsReceiver` (grep the processed `playRelease` merged
  manifest, fail on match). Cheap and permanent.

### SF-6 — BouncyCastle 1.78.1 is stale
- **Where:** `android/core/transport/build.gradle.kts:7-8` (`bcprov`/`bcpkix-jdk18on:1.78.1`).
- **Attacker + impact:** 1.78.1 is ~mid-2024 and well behind the current release train; it likely
  predates later BC security fixes. No specific open CVE was confirmed against 1.78.1 in this pass —
  flagged on staleness, not a proven exploit. BC is used for cert generation only (not the TLS
  handshake), which limits exposure.
- **Fix:** bump to the current BouncyCastle release and re-check advisories for anything affecting
  cert-building APIs > 1.78.1.

### SF-7 — `.gitignore` lacks keystore/key patterns (defense in depth)
- **Where:** `/Users/rey/Documents/android-mac/.gitignore`.
- **Attacker + impact:** none today (no keys are committed; `local.properties`, `dist/`, and all
  `build/` output are ignored and untracked). Purely preventive: a future signing key could be added
  and committed by accident.
- **Fix:** add `*.jks`, `*.keystore`, `*.p12`, `*.pfx`, `*.pem`, `*.key` to `.gitignore`.

### SF-8 — Promised CI dependency-license scanner is not wired up
- **Where:** `.github/workflows/protocol-conformance.yml` (only protocol conformance runs); the
  design spec commits to an automated license allowlist in CI.
- **Attacker + impact:** supply-chain / license drift. Today the tree is clean (all deps
  Apache-2.0/BSD-3/MIT-style; JUnit EPL is test-only), but nothing prevents a future copyleft
  dependency from slipping in — a commercial-license blocker.
- **Fix:** add a license-scan CI gate with an allowlist (permit EPL for test scope, or scope-exclude
  test configurations, so JUnit does not trip it).

### SF-9 — `TetherListener` worker queue is unbounded under a USB-side flood (low)
- **Where:** `android/app/src/main/java/app/compote/pairing/TetherListener.kt:67` (fixed pool of 2
  with an unbounded backing queue), `:114` (`workers.execute`).
- **Attacker + impact:** A1 with physical USB access. The accept loop enqueues every accepted socket;
  with only 2 workers, a flood of connections queues `Runnable`s each holding an open `SSLSocket`,
  growing memory. Requires the attacker to be on the physical USB-tether link **and** the phone to be
  in a paired+tethered state — very constrained. Self-limited to the phone's ability to accept the
  Mac's reconnect.
- **Fix:** bound the worker queue / cap concurrent in-flight accepts and drop (close) beyond the cap,
  mirroring the Mac listener's one-in-flight discipline.

---

## ACCEPTED-RISK (v1)

Each is documented in `SECURITY.md §4`; summarized here with locations.

- **AR-1 — No relay / remote access.** LAN + USB only, by design.
- **AR-2 — `.part` retention model** (the resume behavior itself) — paired with SF-1's GC fix.
  `FileTransfer.{kt,swift}`.
- **AR-3 — Clipboard loop-guard retention.** `lastValue`/`lastApplied`/`lastSent` held in memory
  until stop/overwrite; in-memory only, OS pasteboard already holds it.
  `macos/.../ClipboardSync.swift:76,124`, `android/.../ClipboardSync.kt:77-89`.
- **AR-4 — Android clipboard foreground limitation** (Android 10+ platform constraint; honest UI).
- **AR-5 — macOS filename display-spoofing** (bidi/format/C1 scalars not stripped;
  `FileTransfer.swift:34`) — contained to `~/Downloads`, no traversal.
- **AR-6 — macOS leading-dot dotfiles** into `~/Downloads` (`FileTransfer.swift:36`) — contained.
- **AR-7 — macOS cross-volume non-atomic copy fallback** (`FileTransfer.swift:301-303`) — copied
  bytes already hash-verified; only atomicity relaxed on a rare path.
- **AR-8 — QR→SAS fallback on the Mac show-code screen** (`allowSasFallback: true`,
  `Pairing.swift` / `ListenerService.swift:100`) — SAS is still human-verified and grinding-resistant;
  not an attacker downgrade.
- **AR-9 — Android FILES least-privilege nit** — requests `READ_MEDIA_VIDEO`/`READ_EXTERNAL_STORAGE`
  broader than the SAF/MediaStore path needs (`CapabilityToggle.kt:71-72`); no over-claim to the Mac.

## Follow-ups recommended (not findings)
- Commission an external penetration test before GA.
- Add a release-build assertion that `DEBUG`/`BuildConfig.DEBUG` is never defined in shipping
  artifacts (belt-and-suspenders over the verified `#if DEBUG` gating of self-test/loopback/snapshot
  scaffolding).
- Consider a small protobuf/frame fuzz harness as a follow-up (parser bounds look correct; nice to
  have, not blocking).
