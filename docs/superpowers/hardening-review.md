# Compote pre-beta hardening review

Scope: whole-app correctness / reliability / security review across `android/` (core/protocol,
core/transport, core/session, app), `macos/` (CompoteProtocol / CompoteTransport, Compote app),
`proto/`, and `tools/interop`, with special focus on the connection / pairing / session lifecycle
that real-device testing found failing. Reviewer read the full pairing path on both stacks plus the
plugin/session surface (two focused sub-reviews for the Android and macOS app layers).

Method note: findings are ranked P0 (blocks a reliable beta) / P1 / P2. The pairing-handshake
root-cause section lists ranked *hypotheses* (clearly labelled), because the real-device failure was
never captured in a repo artifact — the one e2e evidence on disk
(`docs/superpowers/evidence/2026-07-29-real-peer-e2e/`) is a **PASS**, and, crucially, it does **not**
exercise the code paths that differ on a real phone↔Mac pair (see below).

---

## 0. Why the failure escaped the tests (the single most important observation)

The two things that "prove" pairing works today both avoid the exact production configuration:

1. **The JVM↔Swift interop rig (`tools/interop/run-interop.sh`) runs the stacks in the OPPOSITE
   roles from production.** Its header states: *"the JVM plays the mutual-TLS SERVER (pairing
   responder / QR displayer); the real Swift stack plays the CLIENT (pairing initiator / QR
   scanner)."* Production is the reverse: the **Swift Mac is the SERVER/responder** (via
   `TlsEndpoint.listen` + `SecIdentityFactory` + `NWListener`) and the **Android phone is the
   CLIENT/initiator**. So the interop gate never exercises the Swift server-side listener/identity
   path at all.

2. **The one real Android↔Swift e2e** (`docs/superpowers/evidence/2026-07-29-real-peer-e2e/README.md`)
   used: the **test-target** `RealListenerHarness` (not the shipping `ListenerService`), a **fixed
   port**, an **`adb reverse` loopback** (not real Wi-Fi), an **emulator**, and the **SAS
   add-by-address** path (not QR). It asserts only that the phone *reached the "Paired" screen* — it
   never verifies the session stays connected afterward.

Net: the production configuration — the **sandboxed, ad-hoc-signed shipping Mac app** acting as the
mutual-TLS **server** over **real Wi-Fi**, plus the **Android post-pair live session** — is
essentially untested. Every root-cause hypothesis below lives in that gap.

---

## 1. Pairing-handshake failure — ranked root-cause hypotheses

### H1 (LEADING). The phone drops the session on the FIRST post-pair frame because `SessionChannel.send` writes to the socket on the main thread → `NetworkOnMainThreadException`

- **Path:** `android/app/src/main/java/app/compote/session/SessionChannel.kt:62-69` — `send()` does the
  blocking `FrameStream.write(output, envelope)` on the **caller's** thread, wrapped in
  `catch (_: Throwable) { drop() }`. First call site after a real pair:
  `PairingViewModel.kt:1038` `sendCapabilityUpdate(channel)` runs **inside the `onMain { … }` block**
  of `buildSession` (`PairingViewModel.kt:1014-1039`) — i.e. on the main thread, unconditionally, the
  instant the session is adopted. Battery (`BatteryReporter` sticky broadcast on main,
  `PairingViewModel.kt:1044-1049`) and outbound clipboard fire the same way.
- **Why it fails on a real device but not in the rig:** Android installs a default main-thread
  `StrictMode` policy with `penaltyDeathOnNetwork` — any socket I/O on main throws
  `NetworkOnMainThreadException`. JVM unit tests use fake in-memory sinks (no socket, no exception),
  and the one e2e only checked that the phone reached "Paired" (which happens on the io thread,
  *before* `startSession`). So: pairing completes off-main and shows **Paired**, then the first
  capability-update write on main throws → caught → `drop()` → `onSessionDropped`
  (`PairingViewModel.kt:1085`) → `attemptReconnect` in 3s → re-adopt → re-send on main → drop again.
  The link **oscillates CONNECTED→PAIRED_OFFLINE every ~3s and nothing works** — readily perceived as
  "pairing didn't finish."
- **Fix:** Give `SessionChannel` a dedicated single-thread writer executor that owns *all* outbound
  writes; `send()` enqueues to a bounded queue and returns immediately. This removes both the
  main-thread crash and the blocking-write ANR (P1 below) at once. (Confirmed by direct read of
  `SessionChannel.kt` + the call sites.)
- **Confirm:** `adb logcat | grep -i NetworkOnMainThread` during a pair; or add a main-looper
  StrictMode `detectNetwork().penaltyDeath()` to an instrumentation test that drives
  `sendCapabilityUpdate` over a real `SSLSocket` pair.

### H2. The shipping Mac app is sandboxed + ad-hoc-signed; `SecIdentityFactory`'s legacy file-keychain path is the one server-side path no test runs under the sandbox

- **Path:** `macos/CompoteProtocol/Sources/CompoteTransport/SecIdentityFactory.swift:138-194` builds
  the server `SecIdentity` via the **deprecated file-based keychain** (`SecKeychainCreate` →
  `SecItemImport(key)` → `SecItemImport(cert)` → `SecIdentityCreateWithCertificate`).
  `macos/Compote/Compote.entitlements` enables `com.apple.security.app-sandbox` with **no
  `keychain-access-groups`** and no keychain temporary-exception. Every test that exercises this code
  (`run-interop.sh`, `RealListenerHarness`) runs in an **unsandboxed `swift test` process**, where the
  legacy keychain works; the shipping app does not.
- **Why plausibly real-device-only:** legacy `SecKeychain*` file keychains are restricted under App
  Sandbox. If `SecItemImport` of the P-256 key or `SecIdentityCreateWithCertificate` fails, either
  (a) `TlsEndpoint.listen` throws → `ListenerService.start()` catches → `status = .failed` and the
  phone's dial is **connection-refused**, or (b) the identity materialises but can't *sign* during the
  handshake → the TLS handshake stalls → the phone's 15s `HANDSHAKE_TIMEOUT_MS` fires
  (`PeerDial.kt:210`) → catch → `PairingScreen.FAILED` ("pairing didn't finish").
- **Caveat / honesty:** this would present as a **TLS/connect** failure, not a post-TLS
  `protocolError`. It is listed second because it is the biggest *untested* server-side variable, but
  it needs log confirmation before being treated as the cause.
- **Fix:** Stop using the legacy file keychain. Build the `SecIdentity` from an in-memory PKCS#12
  (`SecPKCS12Import` with `kSecImportExportPassphrase`, no keychain) — swift-certificates can't write
  p12, but a tiny hand-rolled PKCS#12 (or BoringSSL/`swift-crypto` PKCS#12) avoids `SecKeychainCreate`
  entirely and works under the sandbox. Add an **in-app** (sandboxed) smoke test that stands up
  `ListenerService` + a loopback client and asserts a real pair (`RealListenerSelfTest` already exists
  but is DEBUG/arg-gated — wire it into a shipped diagnostic).
- **Confirm:** `log stream --predicate 'subsystem == "com.compote.diag"'` while pairing; look for
  `listener: start FAILED` / `status = .failed`, and whether `inbound-tls-ready` is ever reached. If
  the listener never advertises or the phone never sees a server cert, this is the cause.

### H3. The Mac's listener port is EPHEMERAL — fresh QR pairs work, but every RECONNECT after a Mac relaunch breaks on mDNS-blocked Wi-Fi

- **Path:** `ListenerService.start()` binds `on: 0` (`ListenerService.swift:243`) → a new port each
  launch, advertised only over Bonjour. The QR is rebuilt against the live port
  (`OnboardingModel.regenerate()`), so a *fresh* QR scan is fine. But reconnect
  (`PairingViewModel.startKnownDeviceReconnect` / `attemptReconnect`) finds the Mac **only via
  `resolveViaNsd`** (mDNS). On 6GHz/WPA3/enterprise Wi-Fi that blocks mDNS, and after a Mac restart
  (port changed), the phone can neither rediscover nor direct-dial → permanent "· offline."
- **Fix:** Bind a **stable** listener port (persist a chosen high port; fall back to ephemeral only on
  bind conflict) and persist it in `RememberedDevice`/QR so the phone can direct-dial. (Partially
  addressed on `fix/reconnect-direct-ip`, which persists host+port; that fix is defeated the moment
  the ephemeral port rotates on the next Mac launch — a stable port is the real fix.)

### Alternates (lower likelihood, still worth ruling out)

- **A1 — identity churn under ad-hoc rebuilds.** `IdentityStore` (`IdentityStore.swift`) stores the
  Mac identity in the data-protection keychain, falling back to a container file only when the
  keychain *write* fails. An ad-hoc signature's designated requirement changes every build, so a
  keychain item written by build N is unreadable by build N+1 → a **fresh identity every rebuild** →
  a phone that already pinned sees `IDENTITY_CHANGED` on the next connect. Bites **development**
  (rebuild-between-attempts), not first-time pairs; a notarized Developer-ID build is stable. Mitigate
  by writing the identity to the **container file first** (stable across rebuilds) and treating the
  keychain as a cache.
- **A2 — resumed-into-`.connected` mis-routes a fresh pair.** `OnboardingModel.wireListener`
  (`OnboardingModel.swift:308-318`) accepts an inbound while `step == .connected && !userDisconnected`
  as a *reconnect*, then runs `pairing.start(session)`. If the phone is doing a **fresh** pair (new
  device-id) while the Mac auto-resumed to the Connected screen, the responder derives an SAS and
  enters `.awaitingLocalConfirm`, but the **Connected screen is showing, not the pairing screen**, so
  the Mac user never sees/*confirms* the SAS → the phone stalls to timeout. Edge case; gate the
  reconnect branch on `trust == .trusted` (a fresh pair is `.unknown`).

---

## 2. Prioritized whole-app findings

### P0 — blocks a reliable beta

- **P0-1 (Android). Main-thread socket writes → reconnect storm.** See **H1**.
  `SessionChannel.kt:62-69`; first trigger `PairingViewModel.kt:1038`. Fix: dedicated writer thread.
- **P0-2 (Android). No foreground service — the link dies the moment the app backgrounds.**
  `AndroidManifest.xml` declares only the `NotificationListenerService`; no `startForeground` service
  and no `FOREGROUND_SERVICE*` permission. The live `SessionChannel` + `BatteryReporter` + clipboard
  listener are owned by `PairingViewModel`, and `onCleared()` (`PairingViewModel.kt:1478-1499`) tears
  the session down. Press Back / OS reclaim → Mac sees the phone go offline. For a persistent-companion
  product this is a headline reliability gap. Fix: host the session in a `connectedDevice`/`dataSync`
  foreground service that outlives the Activity/VM.
- **P0-3 (macOS). `LiveSession.end()` doesn't suppress the follow-on `onDrop` → an *intentional*
  teardown fires "session dropped," which self-destructs the USB switch and reopens the
  disconnect/reconnect race.** `LiveSession.swift:330-351`: `end()` sets `ended = true` and cancels the
  socket but does **not** set `droppedOnce`; the read thread unblocks from the cancelled `readFrame()`
  and its `catch { drop() }` (`:254`) fires `onDrop()` because `drop()` checks only `droppedOnce`.
  Concretely, the "prefer USB for throughput" switch (`OnboardingModel.enterConnected` → line 359
  `usbConnectivity.reconsider()` → USB adopt → `startLiveSession`) ends the live Wi-Fi session, then the
  stale `onDrop` Task runs `sessionDropped()` → `liveSession = nil`, detaches every plugin, and flips to
  "offline" — tearing down the brand-new USB session (which then leaks its read loop). The same stale
  `onDrop` nukes a freshly-reconnected session after Disconnect→Reconnect. Fix: in `end()`, under the
  lock, also set `droppedOnce = true` (or have `drop()` early-return when `ended`).

### P1

- **P1-1 (Android). Blocking socket write with no timeout can ANR / wedge all senders.**
  `SessionChannel.send` holds `outputLock` for a blocking `FrameStream.write`+`flush`
  (`SessionChannel.kt:65`). A stalled peer with a full send buffer blocks every sender (notification
  thread, file worker, main). No write deadline. Fixed by the same P0-1 writer-thread + bounded queue.
- **P1-2 (transport, both stacks). Slow drop-detection on a half-open Wi-Fi drop.**
  `LiveSession.readFrame` is bounded by `BlockingNWFrameTransport.frameTimeout = 130s`
  (`BlockingNWFrameTransport.swift:35`); the Mac heartbeat is 25s (`LiveSession.swift:81`). On the
  phone, `detachSocket()` sets `soTimeout = 0` (infinite reads, `PeerDial.kt:146`), so the phone
  relies solely on its own heartbeat write failing — and a half-open TCP connection (Wi-Fi drop, no
  RST) can take minutes to error. Result: "Connected" is shown long after the peer is gone. Fix: add a
  read idle-deadline (~2× heartbeat) on both sides; keep a finite `soTimeout` on the phone session and
  treat a read timeout as a liveness probe, not a drop.
- **P1-3 (Android). Reconnect after app restart is mDNS-only.** `startKnownDeviceReconnect`
  (`PairingViewModel.kt:1152+`) resolves the peer *only* via `resolveViaNsd`. Companion to **H3** —
  on mDNS-blocked networks a remembered device can never reconnect. Persist + direct-dial host:port
  (needs the stable-port fix H3 to be durable).
- _Android P1s (foreground handled above); macOS P1s: see §2a._

### P2

- **P2-1 (Android). Unbounded worker pools for files/photos.** `FileTransferController.kt:39` and
  `PhotoController.kt:34` use `Executors.newCachedThreadPool`; each inbound `FileOffer`/photo request
  spawns a task. `ContactsController` deliberately bounds to 3 (`ContactsController.kt:14,40`). A
  paired-but-hostile/buggy Mac flooding requests exhausts threads + temp files. Fix: bounded fixed
  pools with bounded queues.
- **P2-2 (Android). Outbound send stages the whole original to cache with no free-space precheck.**
  `stageOutbound` (`FileTransferController.kt:198-203`) copies the entire `FileSource` (e.g. a 4 GiB
  video via photos "download original", `PhotoController.kt:117`) into cache before sending, checking
  only `size <= maxBytes`. Fix: precheck `store.freeSpace()`, or stream from a re-openable source.
- **P2-3 (Android). Completed received file can be left as plaintext in cache.** `finishReceive`
  (`FileTransferController.kt:124-138`) publishes to Downloads then deletes the cache copy; a crash
  between publish and delete orphans a fully-decrypted file that `PartSweeper` (`.part`-only,
  `PartSweeper.kt:20`) never cleans. Fix: keep receiver output as `.part` until published, or
  delete-in-`finally`.
- **P2-4 (Android). `ShareReceiverActivity` leaks the opened stream + does content I/O on main.**
  `eagerSource` (`ShareReceiverActivity.kt:82-110`) opens the `InputStream` in `onCreate` (main
  thread) and never closes it if `sendSource` returns null (unknown size / controller not ready). Fix:
  close on null, move the query/open off-main.
- **P2-5 (Android). Main-thread disk/IPC in `PairingViewModel` init.** Constructor (main) does
  SharedPreferences reads, `CapabilityGrants.grantedSet` (IPC), `rememberedStore.load()`,
  `productionStore.pinned()` (disk) — `:401-436`. StrictMode/cold-start jank. Fix: move to `io`.
- **P2-6 (Android). `channel.close()` joins the reader thread on main.**
  `ConnectionCoordinator.connected/disconnect` → `SessionChannel.closeInternal` `reader.join(1_000)`
  (`SessionChannel.kt:94`) on the main thread. Fix: close off-main.
- **P2-7 / P2-8 (Android). Contacts search/paging re-scan the whole provider per request.**
  `ContactsBridge.searchPage` full-scans contacts + the entire Data table every keystroke
  (`ContactsBridge.kt:101-123`), and `pagePlain` is O(N²) across pages (`:126-160`). Battery/latency
  on large address books. Fix: `CONTENT_FILTER_URI` + SQL cursor predicates; cache per session.
- **P2-9 (Android). Receive free-space check ignores the publish copy (≈2× peak).**
  `fileOfferAcceptable` checks `size + margin` (`FileTransferModel.kt:79-82`) but cache+Downloads
  coexist during publish. Fix: require `2×size + margin`, or move instead of copy.
- **P2-10 (Android). Tether-in vs Wi-Fi-reconnect double-adopt race.** `adoptTetherSocket`
  (`PairingViewModel.kt:1234-1243`) rejects only when state is `CONNECTED`; a mid-flight `CONNECTING`
  reconnect + a USB dial both `buildSession` under the same generation → `coordinator.connected` twice.
  Fix: guard on "no live-or-pending session," not just `CONNECTED`.
- **P2-11 (transport, both stacks). Trust-store pin write is not atomic.**
  `FileTrustStore.pin` writes the `.der` non-atomically (`FileTrustStore.swift:43`,
  `FileTrustStore.kt:50`); a crash mid-write corrupts the pin (skipped on reload → forced re-pair).
  Fix: write to a temp file + atomic rename (Swift: `.write(to:options:.atomic)`).

**Verified-safe (do not re-audit):** inbound file-name path traversal is handled
(`FileName.sanitize`, `FileTransfer.kt:78-98`); per-chunk (`FrameStream.MAX_FRAME_BYTES` 16 MiB) and
per-transfer size bounds exist; all `ContentResolver` cursors/streams use `?.use{}`; PII-logging
discipline holds (content-free markers only, DEBUG-gated). QR `fp` verification is byte-exact
(the leaf DER travels unchanged through TLS), and SAS derivation is byte-identical across stacks
(`Sas.swift` / `Sas.kt`; KAT `proto/fixtures/pairing-kat.json`), consistent with the evidence's
matching `975 924`.

### 2a. macOS app-layer findings

(The macOS P0 is listed as **P0-3** above. Additional macOS P1/P2 below; the transport-shared
liveness gap is P1-2 and the pin-atomicity nit is P2-11.)

**P1 (macOS)**

- **M-P1-1. Clipboard sync is restarted + re-baselined on *every* `CapabilityUpdate`, silently
  dropping an unsent outbound copy and resetting the loop guard.** `OnboardingModel.swift:440-444`
  (`applyCapabilities`) unconditionally calls `clipboardSync.start(sender:)` while clipboard is
  enabled; `ClipboardSync.swift:93-97` `start()` calls `stop()` (clears `lastValue`) then re-adopts the
  current `changeCount` as baseline. Any capability re-advertise baselines-away a copy made since the
  last 700 ms poll → never sent; also wipes the inbound loop guard. Fix: make `start` idempotent
  (no-op when already active with the same sender), or only start on an off→on / new-session edge.
- **M-P1-2. Peer-controlled thumbnail/avatar JPEG is decoded on the main actor with only a
  *compressed-size* cap → decompression bomb hangs/OOMs the UI.** `PhotoGallery.swift:280-282`
  (`NSImage(data: thumb.jpeg)`) and `ContactsModel.swift:66`; the only bound is 64 KB on the compressed
  payload. A trusted-but-compromised phone can send a ~40 KB JPEG declaring 30000×30000 px → gigapixel
  alloc on `@MainActor` → whole-UI beachball/OOM. Fix: read dimensions via `CGImageSourceCopyProperties`
  and reject > ~4096 px/side; decode downscaled via `CGImageSourceCreateThumbnailAtIndex`, off-main.
- **M-P1-3. `FileTransferService.send()` TOCTOU on `channel` vs a concurrent inbound `FileOffer` →
  leaked engine thread + open `.part` handle.** `FileTransferService.swift:225-236` checks
  `channel == nil` under the lock, *releases it*, builds a channel, then re-acquires to assign. A
  concurrent `handleInboundFrame`/`startReceive` (`:194`) can win the gap; the orphaned channel's
  engine thread blocks forever in `readFrame` holding an open file. Fix: check-and-set atomically under
  one lock acquisition (mirror in `startReceive`).

**P2 (macOS)**

- **M-P2-1. `MessagesModel.applySendResult` adopts the phone's real message id without registering it in
  `messageIDs` → duplicate bubble.** `MessagesModel.swift:358-366`; on `ok` the bubble becomes
  `SmsBubble(id: result.id)` but `result.id` is never inserted into `messageIDs`, so a later thread
  page / `SmsIncoming` with that id passes the de-dupe and appends a duplicate. Fix:
  `messageIDs.insert(result.id)` on success.
- **M-P2-2. Mirrored-notification banners from a prior run are never purged on the next launch's privacy
  sweep.** `NotificationMirror.swift:89-97` (`removeAllMirrored` iterates in-memory `postedKeys` only) +
  lazy `_notifier`; after relaunch a forget/privacy sweep finds `_notifier` nil / `postedKeys` empty, so
  SMS/2FA previews left in Notification Center survive — contradicting the "disable/forget purges
  mirrored content" invariant. Fix: enumerate delivered notifications and remove any with the mirror
  `categoryIdentifier`, or persist posted ids.
- **M-P2-3. IdentityStore file fallback writes the raw P-256 private key as plaintext JSON in the
  container.** `IdentityStore.swift:71-87,123-128`; when the keychain is unavailable (common under
  ad-hoc, `-34018`) the long-lived mTLS pinning key is written base64 with only `.completeFileProtection`
  (largely inert on macOS without FileVault). Fix: treat `lastBackend != "keychain"` as a release blocker
  under the real signing identity, or wrap the fallback blob with a keychain/Secure-Enclave key. (Also
  relevant to alternate A1 — identity stability.)
- **M-P2-4. Per-tick `Task { @MainActor }` progress hops can reorder.** `FileTransferService.swift`
  (`:251-255,285-289,341-343`) publishes each progress/terminal update via a separate unstructured Task;
  ordering to `MainActor` isn't guaranteed, so the bar can jump backward or a `.transferring` tick can
  land after `.completed`. Fix: serialize via one `AsyncStream`/main-actor loop, or "latest wins" by
  sequence number.
- **M-P2-5. `presentSendPanel` doesn't `NSApp.activate` before `runModal()`.**
  `OnboardingModel.swift:518-527`; for an accessory/menu-bar app the panel can appear behind other apps.
  Fix: `NSApplication.shared.activate(ignoringOtherApps: true)` first.

**Verified-safe (macOS):** no reachable force-unwrap crash from peer input in the app layer; the
transport engine (`FileTransfer`, `FrameCodec`, TLS/pairing) correctly sanitizes filenames and bounds
chunk sizes.

---

## 3. Test-gap note (feeds the parallel 80%-coverage effort)

Highest-value untested flows, happy + error:

1. **Real-socket send on the main thread** (the H1/P0-1 gap): an instrumentation test with a main-looper
   `StrictMode.detectNetwork().penaltyDeath()` driving `sendCapabilityUpdate`/battery/clipboard over a
   real `SSLSocket` pair. This one test would have caught the leading bug.
2. **Sandboxed Mac listener smoke test**: run the existing `RealListenerSelfTest` inside the *sandboxed*
   app bundle (not `swift test`) and assert a real loopback pair — closes the H2 gap.
3. **Production-role interop**: an interop scenario with **Swift as server/responder** and **JVM as
   client/initiator**, mirroring production (today's rig only runs the reverse).
4. **Steady-state liveness**: "stays connected for N seconds" with battery negotiated (not just
   "reached Paired once"); half-open drop detection latency (P1-2).
5. **Reconnect after a genuine socket drop** (peer closes mid-session): exactly-once `onDropped`, a
   single reconnect, no storm; and **reconnect on an mDNS-blocked network** (H3/P1-3).
6. **Lifecycle**: VM `onCleared` / process death during an active session and during an in-flight file
   transfer — no leaked threads/sockets, correct state on recreate, and the (missing) foreground-service
   behavior (P0-2).
7. **Disconnect/Forget racing an in-flight reconnect** (`sessionIsStale`) and tether-in vs Wi-Fi
   double-adopt (P2-10), over a *real* channel.
8. **File-transfer error paths on device**: publish failure (read-only/full Downloads), free-space
   decline, cancel mid-stream `.part` cleanup, process-death orphans (P2-3/P2-9), large-original staging
   (P2-2), and a flooding authenticated peer (P2-1).
9. **QR path against the real `ListenerService`** (the evidence used SAS/by-address only): token
   single-use + TTL auto-refresh overlap, `.local` endpoint resolution, and the resumed-into-`.connected`
   mis-route (alternate A2).
10. **Permission revoke mid-session** for contacts/photos/notifications (provider `SecurityException`):
    clean gate-off, no crash.
