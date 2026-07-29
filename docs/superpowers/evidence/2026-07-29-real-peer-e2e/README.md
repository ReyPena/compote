# Task 3 evidence — real Android app ↔ real Swift listener, end-to-end pair

**Result: PASS.** The real Android **production** dial path pairs with a real Swift mutual-TLS
responder/listener over a real TCP socket, with a real two-sided SAS and a pin persisted on both sides.

## Topology

- **Mac side:** the headless Swift responder harness `RealListenerHarnessTests.testHeadlessResponderListener`
  (`macos/CompoteProtocol/Tests/CompoteTransportTests/RealListenerHarness.swift`) — a real
  `TlsEndpoint.listen` mutual-TLS `NWListener` on a fixed port driving `Connection.establishOrPair` as
  the SAS-mode **responder**, with a persistent identity. Test-target only (gated on
  `COMPOTE_LISTEN_PORT`); ships in no release app.
- **Bridge:** `adb -s emulator-5554 reverse tcp:55432 tcp:55432` (emulators don't pass mDNS multicast;
  the manual Wi-Fi mDNS path is `docs/superpowers/guides/real-pairing-manual-test.md`).
- **Phone side:** the installed Android debug app, driven through its **production** connect-by-address
  path (`PairingViewModel.onConnectByAddress` → `dialSasReal` → `PeerDial.sas` → real `SSLSocket` →
  `Connection.establishOrPair` as **initiator**). The DEBUG "no peer" scenario was used only to reach
  the troubleshooter's add-by-address rung; the dial itself is the unmodified production path against
  the persistent `FileTrustStore`.

## Proof

| Check | Value |
|---|---|
| App-side SAS (phone screen) | `975 924` |
| Listener-side SAS (Mac, derived independently) | `975 924` — **match** |
| Listener result | `pinned`, `pinnedPeer=yes` (Mac pinned the phone's cert, id `da1c6e92-…`) |
| App reached | **"Paired"** (only reachable on `PairingResult.PINNED` → phone pinned the Mac) |
| Phone-side pin persisted | `files/trust/…` entry for deviceId `mac-harness-e2e` |
| Phone-pinned Mac cert sha256 | `ff3342d7f9bfeb58781a709b6e7174ec08104f0b5111fdf623770f6fff515103` == the listener's logged cert fingerprint |

Both sides pinned each other's real certificate → a genuine end-to-end pair.

## Files

- `mac-listener.log` — the headless responder's log (fingerprint, bind, TLS-ready, SAS, pin result, `RESULT=PASS`).
- `android-sas-confirm.png` — the phone's S1 SAS screen showing `975 924`.
- `android-paired.png` — the phone's "Paired" screen.
