# Plan: Real-Peer Wiring — actual phone↔Mac pairing over the network

**Branch:** `feat/real-peer-wiring` (off `main`)
**Goal:** Replace the in-process loopback peer with the REAL network path on both apps so an actual
Android phone and Mac discover and pair over the LAN — `_compote._tcp` mDNS discovery + real TLS dial/
listen wired into `establishOrPair`. Also: gate all dev scaffolding behind release-off, replace the
demonstrative M3 SAS with the real derived code, add the QR dial timeout, and add session-liveness.

**Reality on verification:** full mDNS-over-Wi-Fi needs real hardware (emulator NAT doesn't pass
multicast cleanly). Automated proof this sub-project CAN reach: Mac runs the real listener; Android
emulator dials it via manual-IP / QR endpoint over the host bridge (`adb reverse` / `10.0.2.2`) →
a real cross-machine, cross-language pair over a real socket. Real Wi-Fi mDNS = user's manual test.

**Existing pieces:** Swift `CompoteTransport` has `NetworkConnection`/`TlsEndpoint`/`FramedConnection`/
`BonjourDiscovery`; JVM `:core:transport` has `Discovery`/`UdpBeacon`/`Connection`/`Tls`/`FrameStream`.
The interop rig (`tools/interop/run-interop.sh`) already proves the full pairing sequence JVM↔Swift over
localhost. This sub-project wires that network path INTO the apps + real discovery.

## Task 1 — macOS: real listener + Bonjour advertise + app wiring
Stand up an `NWListener` advertising `_compote._tcp` with the app's TLS `SecIdentity`, accepting
inbound connections → `FramedConnection` → `establishOrPair` as RESPONDER (real, replacing the DEBUG
loopback in the production path). Advertise the real bound `host:port` (feeds M3's endpoint + QR).
Wire the real Local-Network permission (§7.2). Make the loopback/dev-scenarios `#if DEBUG` only.
Verify: listener binds + shows in `dns-sd -B _compote._tcp`; a local Swift client (or the interop rig)
completes a real pair against the app's listener; M3 SAS is now the REAL derived code.

## Task 2 — Android: real discovery (NsdManager) + dial + app wiring
`NsdManager` discover/resolve `_compote._tcp` (populate D1 with real found devices); dial a resolved
peer — and the QR/manual-IP endpoint — into `establishOrPair` as INITIATOR over a real TLS socket
(replacing the DEBUG loopback in the production path). Add the **QR dial connect/read timeout + cancel**
(tracked follow-up). Multicast lock if needed for mDNS. Gate loopback/dev-scenarios behind
`BuildConfig.DEBUG`. Keep the DEBUG loopback + Maestro flows working for CI (debug build).

## Task 3 — End-to-end real pair (the payoff)
Mac app (or a headless Swift listener) runs the real listener; Android emulator dials it via
manual-IP/QR over `adb reverse tcp:PORT` / `10.0.2.2` → complete a REAL pair: real mutual TLS, real
two-sided SAS (assert the phone's SAS == the Mac's SAS from real certs), real pin persisted on both.
Screenshot/log the matching live SAS across the two real apps. Extend the interop rig if useful. Write
a short **manual test guide** for the user's real phone+Mac over Wi-Fi (mDNS path).

## Task 4 — Release-gating audit + review + merge
Confirm NO dev scaffolding (loopback, dev scenarios, self-tests, snapshot) ships in a RELEASE build on
either platform; the production pairing path uses ONLY the real network path. Whole-branch review
(no false pin over the real socket; timeouts; discovery lifecycle/leak; permission handling; release
gating). Merge `--no-ff`.

## Out of scope
The actual feature plugins (clipboard/etc.); reconnect/backoff polish beyond basic session-liveness;
app icon; distribution/signing/notarization.

## Status + follow-ups (after Tasks 1-3)
DONE: macOS real NWListener + Bonjour + persistent identity (27ddf28, 4d60e79); Android real NsdManager discovery + TLS dial + persistent Keystore identity + QR/SAS dial timeout + loopback DEBUG-gated (4c5bee3); **real e2e pair PROVEN** — Android app ↔ real Swift listener, SAS 975 924 both ends, both pinned, "Paired" (e5e4085). Manual Wi-Fi guide: `docs/superpowers/guides/real-pairing-manual-test.md`. Evidence: `docs/superpowers/evidence/2026-07-29-real-peer-e2e/`.

Tracked follow-ups:
- **QR-token responder mode (PRIMARY-path gap):** the Mac listener runs SAS-only (`tokenPolicy: nil`), so a token-bearing QR dial is rejected — yet onboarding LEADS with "Scan this with your phone." Wire the Mac responder to accept the displayed QR's one-time token (register token → `establishOrPair(tokenPolicy:)`) so the primary QR flow completes e2e; prove Android QR dial → real Mac auto-pin. Until then only SAS/add-by-address is wired e2e.
- Real mDNS-over-Wi-Fi discovery: verified only on real hardware (emulator NAT blocks multicast) — user manual test.
- Persistent identity uses a file-protected fallback under ad-hoc signing (macOS) — real Developer-ID signing enables Keychain.
- Dial in-flight UI indicator (phone stays on prior screen until SAS resolves); friendly device name (mDNS TXT) instead of "your Mac"; NsdManager.resolveService API-34 deprecation.
- Release-gating: move loopback/dev/self-test source to debug source sets (currently BuildConfig.DEBUG/#if DEBUG guarded).
- **MR2 "Forget & pair again" is a no-op on the REAL path (should-fix before release):** macOS release branch just navigates to showCode without unpinning; Android's `lastPeerDeviceId` is only set on DEBUG loopback paths, never on a real dial — so a real identity-changed peer can't be recovered without wiping the trust store. Fail-safe (no false pin) but the advertised recovery does nothing. Wire the real peerDeviceId through the dial + call the real unpin/re-pair.
- **Interim UX honesty:** relabel macOS + Android onboarding so QR isn't presented as the working primary path until QR-token responder mode is wired (currently SAS/add-by-address is the wired e2e path).
