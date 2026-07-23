# Architecture Review: Tandem — Android ⇄ macOS Companion App Design

**Reviewer:** Independent architecture review (software-architect subagent, impartial)
**Document reviewed:** `docs/superpowers/specs/2026-07-22-android-mac-companion-design.md`
**Verdict summary:** Approve with changes. The core bets (KDE Connect protocol re-implementation, plugin architecture, phased MVP) are sound and better-researched than most designs at this stage — the hard-constraints section (§4) shows real platform homework. But there are two High-impact security gaps (v7 pairing downgrade, data-at-rest for the Mac SMS/contacts cache), one High-impact structural gap (no session/routing layer between transport and plugins), and a cluster of Medium reliability/consistency issues (sleep/wake asymmetry, MediaStore deletion sync, port conflicts with co-installed KDE Connect, diagnostics) that will bite if not fixed in the spec before M1.

---

## 1. Architectural integrity

### 1.1 Missing layer: device session / packet router between transport and plugins — **High**

The module layout defines `core:protocol` (packet types, capability negotiation), `core:transport` (sockets, TOFU, discovery), and `:plugins:*` ("plugins depend on protocol+transport, never on each other"). But nobody owns:

- **Packet routing** — which component demultiplexes inbound packets by type to the right plugin?
- **Capability aggregation** — the identity packet's `incomingCapabilities`/`outgoingCapabilities` is the union of enabled plugins' declarations. That requires a registry that knows all plugins *and* the transport; if plugins depend on transport directly, and transport needs the plugin capability list to build the identity packet, you have a dependency cycle waiting to happen.
- **Per-device session state** — the state machine in §5.4 is "per device," implying multi-device support, but no module owns the device roster, per-device plugin instances, or the trusted-device list lifecycle.

Also note a stated-vs-actual contradiction: §5.1 says plugins never depend on each other, but §5.3 says contacts are "used to resolve names/avatars in Messages." That is a plugin-to-plugin data dependency. It's fine if resolved at the app/UI composition layer against the contacts cache, but the spec should say so explicitly, or the first implementer will import the contacts plugin into the SMS plugin.

**Fix:** add a `core:session` (Android) / `TandemSession` (Swift) component: device manager, plugin registry, capability negotiation, packet router, per-device state machine. Plugins depend on protocol + a narrow session-facing interface (register capabilities, send/receive packets); only session depends on transport. This also cleanly separates "capability negotiation" out of `core:protocol`, which should stay a dumb codec.

### 1.2 Dual-codebase protocol divergence — **Medium**

Two independent implementations (Kotlin, Swift) of a wire protocol will drift. §5.5's golden-packet fixtures are the right instinct, but the spec should mandate a **single shared conformance corpus** (one directory of fixture files + a spec-conformance test harness consumed by both test suites), not per-platform fixtures. Otherwise the Android and Mac apps will each pass their own tests and fail against each other on edge cases (unicode in device names, 64-bit payload sizes, empty capability arrays).

### 1.3 Mac-side layering is thinner than Android's — **Low**

`TandemPlugins` "mirroring the Android plugin set" is asserted but the Mac side is mostly a *consumer* (renders SMS, caches contacts, displays photos) while Android is a *provider*. The interesting Mac logic — conversation threading, thumbnail cache management, transfer journal — lives somewhere between `TandemPlugins` and `TandemApp`, and the boundary is unspecified. Name where cache/store logic lives (suggest a `TandemStore` package owning SQLite) so SwiftUI views don't accrete persistence logic.

### 1.4 What is genuinely sound here

- `core:protocol` as pure Kotlin / pure Swift with no platform deps is exactly right and enables the JVM/swift-testing unit strategy.
- One Gradle module per plugin with flavor-gated `sms` is the correct mechanism for the Play/full split — the policy constraint is enforced at build graph level, not by runtime flags.
- Payload side-channels separate from the control channel (§5.2) correctly protect interactivity from bulk transfer.

---

## 2. Protocol choice: KDE Connect re-implementation

### 2.1 The choice itself is sound — **(assessment, not a finding)**

Re-implementing KDE Connect v7/v8 buys: day-one interop (Mac app useful with stock kdeconnect-android before Tandem's Android app exists — this de-risks M1 enormously and the M1 success criterion reflects it), a battle-tested pairing/discovery design, and an escape hatch if one side of Tandem stalls. A custom protocol would trade all of that for marginal wire-format elegance. Correct call.

### 2.2 No version policy: v7 vs v8 behavior is unspecified — **High** (security-coupled, see §3.1)

"v7/v8" is stated once and never operationalized. The spec must define: minimum accepted version, behavior when a peer announces v7 only, behavior for future v9+, and where version gating lives (session layer). This is not hypothetical — the installed base of kdeconnect-android spans versions, and v8 changed pairing semantics (the SAS verification key the spec's own security model depends on).

### 2.3 The protocol is not a spec you control — **Medium**

The reference cited is community documentation (Valent's), not a normative spec; the protocol is de facto defined by kdeconnect-kde's implementation, and KDE can and does change behavior between releases. Long-term implications the design should acknowledge:

- Budget for **permanent interop-tracking work**: a recurring CI job against kdeconnect *master*, not just a pinned release, so upstream changes are detected before users hit them.
- The `tandem.*` namespaced extensions are the right pattern, but add a rule: **any Tandem-to-Tandem behavior change must remain capability-gated**, never inferred from device name or version — otherwise a future kdeconnect release that coincidentally overlaps breaks you.
- Note which advertised features are extensions: transfer **resume** (§5.4's offset journal) is not stock KDE Connect share semantics. Against stock peers, resume silently degrades to restart — say so, and gate it on a `tandem.share.resume` capability.

### 2.4 Coexistence with KDE Connect on the same host — **Medium**

Users evaluating Tandem will frequently have KDE Connect installed on the Mac and/or kdeconnect-android on the phone. Both implementations want UDP 1716, the TCP range 1716–1764, and the `_kdeconnect._udp` mDNS type. Two daemons on one host will fight over the port and confuse discovery (the phone sees two "devices" with the same host). The spec needs a stated behavior: detect the conflict, bind to an alternate port in the range, and surface it in UI. This will otherwise be a top-3 support issue.

### 2.5 Clean-room discipline and GPL — **Low**

§7 asserts "we re-implement the protocol, so [GPL-3.0] is a choice, not an obligation." That claim only holds if contributors don't port code from kdeconnect-kde/-android while reading it. Since GPL-3.0 is chosen anyway the legal exposure is low, but if the "choice" framing matters (e.g., future relicensing), write down the clean-room rule (implement from the Valent protocol docs and captured traffic, not from KDE source).

---

## 3. Security architecture

### 3.1 v7 pairing downgrade defeats SAS — **High**

The design's first-pair MITM defense is the v8 SAS code. A MITM on a hostile LAN can announce protocol v7 to both sides; if the implementation falls back to v7 pairing (yes/no prompt, no code), the SAS defense evaporates precisely in the scenario it exists for. The spec must state: **pairing requires v8 SAS**; v7-only peers either cannot pair or pair only behind an explicit "legacy pairing, unverified" warning flow. Post-pairing v7 *operation* with an already-pinned cert is fine.

### 3.2 Data at rest on the Mac is unaddressed — **High**

The Mac will cache SMS threads, contacts (vCards), notification content, and photo thumbnails in SQLite. The spec says nothing about protection. A stolen Mac without FileVault, or another local user account, gets the user's full SMS history. Minimum spec additions: per-user file permissions (0600) in `~/Library/Application Support`, an explicit statement that FileVault is the at-rest encryption layer (and a first-run notice if it's off), and a "remove all synced data on unpair" guarantee. Same question on Android for the Room DB — which brings up: **the Room DB's purpose is never specified** (it appears only in the diagram). Say what it stores.

### 3.3 Unpair / revocation lifecycle is missing — **Medium**

TOFU pinning is specified for pair-time; nothing covers: user-initiated unpair (both local trust removal and best-effort notify to peer), what happens when a pinned cert changes (must be a hard fail + re-pair, never a silent re-TOFU — say it explicitly), cert lifetime/rotation (KDE Connect shipped decade-long self-signed certs and then hit expiry bugs; pick a lifetime and a rotation story now), and device-theft response ("unpair from the other device" as the remote-wipe-lite story).

### 3.4 Unpaired exposure on hostile LANs — **Medium**

The app broadcasts identity (device name, capabilities) and accepts TLS connections from unpaired peers on any network it joins — coffee-shop Wi-Fi included. Gaps: (a) privacy leak of device name/model; (b) pre-auth attack surface (JSON parser on unpaired connections — fuzzing is planned, good, but add rate-limiting of pairing requests and a cap on unpaired connection lifetime); (c) no "trusted networks" concept. A per-SSID or manual "pause on this network" toggle is cheap and materially reduces exposure. KDE Connect's lack of this is a known complaint — an easy differentiator.

### 3.5 Clipboard auto-sync will exfiltrate passwords — **Medium**

Mac→phone clipboard is automatic. Password managers mark secrets with `org.nspasteboard.ConcealedType`/`TransientType`. The spec must require honoring those markers (skip or require confirmation), or Tandem will ship every copied password to the phone (and into the phone's clipboard history/keyboard suggestions).

### 3.6 What is genuinely sound

TLS 1.3 with per-device self-signed certs, TOFU keyed by deviceId, SAS verification, Keystore/Keychain for private keys, and manual-IP fallback that still goes through the same pairing path — this matches the current best practice for LAN peer pairing. The threat-model *core* is right; the gaps above are edges, not the center. One implementation note worth adding to the spec because it is interop-critical and surprising: KDE Connect determines TLS client/server roles by deviceId comparison, not by who dialed — document it so both codebases agree.

---

## 4. Connection model reliability

### 4.1 Sleep/wake asymmetry is unexamined — **Medium**

BLE wake is specified in one direction with hand-waving in the other. Phone-side: CDM presence detection requires the Mac to be *advertising* a pattern matching the CDM association filter — specify the advertised service UUID and note that **a sleeping Mac does not advertise BLE from a user-space app**, so the phone cannot wake a sleeping Mac; reconnection happens when the Mac wakes (handle `NSWorkspace` wake notifications → immediate rediscovery, don't wait out a backoff timer). Mac-side: how does the Mac reach a dozing phone? CDM + `connectedDevice` FGS keeps the phone's link alive, but after phone reboot or FGS death, the spec should state that CDM's background-start exemption is the recovery path, plus a boot receiver. Right now "automatic, reliable reconnection with zero user effort" (goal #1) rests on the least-specified part of the design.

### 4.2 The Mac app's own lifecycle — **Medium**

Nothing says the Mac app launches at login (`SMAppService`) or what happens when the user quits it. For a "menu bar first" always-on companion this is table stakes; add it, including the App Store-deferred implications (none — SMAppService works for Developer ID).

### 4.3 VPN and multi-interface reality — **Medium**

The single most common KDE Connect support complaint is "devices don't see each other" caused by VPNs (Mullvad/Tailscale LAN-blocking), AP client isolation, or multiple interfaces. The spec has manual add-by-IP (good) but no **diagnostics surface**: a connection-doctor screen (can bind 1716? mDNS registered? UDP broadcast heard? VPN interface active?) will cut support load dramatically.

### 4.4 State machine underspecified — **Low**

"discovered → pairing → connected → degraded → offline" — "degraded" is never defined (control channel up but payload channel failing? high RTT?). Also missing: the trusted-but-offline state (paired device not present — the common steady state), and the **simultaneous-connect race** (both sides dial on rediscovery; KDE Connect resolves via deviceId ordering — specify the dedup rule or you'll get duplicate sessions).

### 4.5 What is genuinely sound

Constraint #3 (macOS `PolicyDenied` detection with guided remediation) and constraint #4 (`connectedDevice` FGS + CDM + WorkManager for bulk sync, avoiding the 6h `dataSync` cap) are precisely the right, current mitigations — most designs miss both. mDNS + UDP broadcast + manual IP is the correct three-tier discovery ladder.

---

## 5. Data architecture

### 5.1 Photo sync: deletions are invisible to generation-based diffing — **Medium**

`MediaStore.getGeneration()` catches additions/modifications (query `GENERATION_MODIFIED > lastGen`), but **deleted rows simply vanish** — no tombstones. The Mac's thumbnail cache and manifest will accumulate ghosts. The spec needs a reconciliation strategy: periodic full-ID-list sweep (IDs are cheap; a paged ID+generation manifest diff), and cache eviction on missing IDs. Also note generation resets (factory reset, storage volume changes, `MediaStore` version bumps) → detect via `MediaStore.getVersion()` and fall back to full resync.

### 5.2 SMS cache consistency model unspecified — **Medium**

The Mac "caches" conversations, but the KDE Connect SMS packet set is request/response oriented with weak incremental semantics. Unaddressed: message deletion on the phone, thread merging, MMS attachments (size, payload channel usage), and — the classic sinkhole — **group MMS threading**. M5's one-line SMS description hides the largest per-feature scope in the project. At minimum, specify: cache is a best-effort mirror keyed by (threadId, messageId, date), full-thread refetch on open, and MMS attachment handling deferred to a stated sub-milestone.

### 5.3 Transfer journal: resume validity conditions — **Low**

"file id, offset, hash" with restart-on-corruption is right. Add: resume is only valid if source (size, mtime) is unchanged — record both in the journal; and note the whole-file hash is only checkable at completion, so per-chunk verification is out of scope (fine, TLS gives integrity in transit; the hash is for resume-across-restart correctness).

### 5.4 No schema migration story — **Low**

Room and the Mac SQLite cache will change schema across releases. One sentence each ("Room auto-migrations + fallbackToDestructiveMigration is forbidden for the trust store; caches may be destructively rebuilt") prevents someone wiping the TOFU store in a migration. **Related and important: keep the trust store out of the cache database entirely** — trusted certs in Keystore/Keychain (as specified), device metadata in its own small store, caches disposable. Make it a stated invariant: *caches must always be safely deletable without unpairing*.

---

## 6. MVP feasibility, sequencing, and what's missing

### 6.1 Sequencing is good — **(assessment)**

M1 with an external-interop success criterion ("pairs with stock KDE Connect Android app") is the strongest thing in this spec: it validates protocol, TLS, TOFU, and discovery against a reference implementation before any Tandem-to-Tandem code exists. Clipboard/notifications (M2) before files (M3) before photos (M4) correctly orders by protocol complexity, and deferring SMS to M5 isolates the highest policy/scope risk. Play-safe M1–M4 is a well-considered release ramp.

### 6.2 Missing: update strategy for the Mac app — **Medium**

Developer-ID direct download + Homebrew cask, no App Store — so there is **no update channel unless you build one**. Sparkle (or equivalent) must be in scope by M2/M3; a protocol-speaking app with no update path cannot chase upstream KDE Connect changes (finding 2.3). This is a real omission, not a nice-to-have.

### 6.3 Missing: observability/diagnostics as a feature — **Medium**

For a LAN peer-to-peer product, diagnostics are the support strategy. Add to M1: structured connection logging (ring buffer), an in-app packet/event log (redacting payloads), the "connection doctor" from 4.3, and an export-diagnostics bundle. Also decide the crash-reporting/telemetry posture now (presumably opt-in/off, given the privacy positioning) — retrofitting a privacy stance is harder than declaring one.

### 6.4 Missing: pairing QR flow is not a protocol feature — **Low**

§6 mentions "device list/QR" on Android. QR pairing is not stock KDE Connect; it's either a `tandem.*` extension (specify it: QR encodes IP + deviceId + cert fingerprint, which is actually a *stronger* pairing than SAS) or it should be cut from v1. Currently it's a UI mention with no protocol backing.

### 6.5 Open question resolution — **Low**

The KonnectMac question (§9) should be resolved *before* M1 starts, as the doc itself hints — it changes whether the Mac codebase exists at all. The Play-flavor question can safely be deferred to M4; recommend F-Droid/direct-only for v1 (see 7.1).

---

## 7. Over- and under-engineering

### 7.1 Over-engineered for v1 — **Medium**

- **Distribution matrix:** two Android flavors × (F-Droid + Play + GitHub) + (notarized DMG + Homebrew) at launch is five channels with three review regimes. Recommendation: v1 = F-Droid/GitHub (`full`) + direct-download Mac; add Play `play` flavor when M4's photo-declaration form becomes relevant.
- **Interop CI against three implementations** (kdeconnect-android emulator, kdeconnect-kde container, Valent): kdeconnect-android-in-emulator CI is expensive and flaky. Pick kdeconnect-kde in a container as the automated reference (headless-friendly, canonical implementation) and make Android-app/Valent interop a per-release manual matrix item.

### 7.2 Under-specified (rollup of items above)

Session/router layer (1.1), version policy (2.2), port coexistence (2.4), unpair/rotation (3.3), sleep/wake (4.1), "degraded" state and connect race (4.4), deletion sync (5.1), SMS/MMS cache semantics (5.2), Room DB purpose (3.2/5.4), update channel (6.2), diagnostics (6.3), QR flow (6.4).

---

## Verdict

**Approve with changes.** The foundation — protocol choice, module decomposition instinct, platform-constraint research, milestone sequencing — is strong and unusually well-grounded. None of the findings invalidate the architecture; but the two High security items and the session-layer gap must be in the spec before M1 implementation starts, because they shape M1 code (pairing flow, packet routing) and are expensive to retrofit.

### Prioritized spec changes

1. **(High)** Add a pairing version policy: SAS (v8) required for all new pairings; v7-only peers cannot pair, or pair only via an explicit "unverified legacy pairing" flow. Define min/max protocol version and where gating lives.
2. **(High)** Add a `core:session`/`TandemSession` layer owning packet routing, plugin registry, capability aggregation, per-device state, and the trusted-device roster; restate the dependency rule (plugins → protocol + session interface; only session → transport). Resolve the SMS↔contacts dependency explicitly at the composition layer.
3. **(High)** Add a data-at-rest section: Mac cache file permissions + FileVault posture + purge-on-unpair guarantee; define what the Android Room DB stores; state the invariant that caches are deletable without unpairing and the trust store lives only in Keystore/Keychain.
4. **(Medium)** Specify unpair/revocation: local trust removal, best-effort peer notification, hard-fail on pinned-cert change (never silent re-TOFU), cert lifetime and rotation.
5. **(Medium)** Specify KDE Connect coexistence: port-conflict detection, alternate-port binding, UI surfacing.
6. **(Medium)** Specify sleep/wake behavior end-to-end: Mac BLE advertising format matching the CDM association filter; sleeping-Mac limitation acknowledged; wake-notification-triggered rediscovery; Android boot/FGS-death recovery via CDM background-start exemption.
7. **(Medium)** Add photo deletion reconciliation (periodic paged ID sweep) and generation-reset handling (`MediaStore.getVersion()` → full resync).
8. **(Medium)** Add clipboard secrecy handling: honor `org.nspasteboard.ConcealedType`/`TransientType` on Mac→phone sync.
9. **(Medium)** Add Sparkle (or equivalent) auto-update to the Mac app by M2–M3; add diagnostics (connection doctor, redacted event log, export bundle) to M1; declare the telemetry/crash-reporting posture.
10. **(Medium)** Expand the SMS/MMS section: cache consistency model, deletion behavior, MMS attachments and group-MMS threading scoped explicitly (or explicitly deferred within M5).
11. **(Medium)** Trim v1 distribution to F-Droid/GitHub + direct-download Mac; trim automated interop CI to kdeconnect-kde, with the rest as a manual release matrix.
12. **(Low)** Define "degraded" state and the simultaneous-connect dedup rule; document the deviceId-based TLS role convention; mandate a shared cross-platform golden-fixture corpus; specify or cut the QR pairing flow; add trusted-network/pause-discovery toggle; note that transfer resume is a `tandem.*` capability that degrades to restart against stock peers; add the clean-room implementation rule; resolve the KonnectMac question before M1.
