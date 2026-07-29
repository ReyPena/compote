# Plan: Pairing Protocol + Cross-Platform Integration Rig (M1 gate)

**Branch:** `feat/pairing-protocol` (off `main` @ 8aa49c7)
**Goal:** Deliver the spec's M1 success criterion (spec §10, line 159): the real Kotlin (JVM) stack
and the real Swift stack complete, over localhost, the full sequence **discover → pair (QR-token +
SAS) → reconnect → capability exchange → ping/battery**, with byte-identical SAS derivation proven
across both languages.

**Why now:** All de-risking is done (protocol, session, transport, TLS proven on real Android).
The one thing standing between us and "M1 core link works" is that *pairing does not exist yet*:
`Handshake.exchange` does identity + capability exchange, and `Connection.establish` does TOFU
pinning against an *already-pinned* cert. First-contact pairing — the user-approved trust decision
that turns an unknown cert into a pinned one — is unbuilt. Per spec line 97 the protocol is the
single source of truth, so it is designed into `proto/` first, then implemented on both sides, then
proven by the rig.

**Spec anchors:** §5.2 (protocol), §5.3 (QR primary / SAS fallback / no code-less mode / trust
store in Keychain-Keystore only), §5.5 (state machine: `discovered → pairing → paired-offline →
connecting → connected → degraded → offline`), §7.1 (pairing UX + failure states incl. identity-
changed), §10 line 159 (the integration rig).

---

## Task 1 — Design the pairing protocol (source of truth)
**Agent:** software-architect. **Deliverable:** `proto/compote.proto` + `proto/PROTOCOL.md` edits +
regenerated Java/Swift gencode (via `tools/gen-*.sh`), committed. **No app/transport logic yet.**

Design and write into the protocol (proto messages + prose spec — the spec must be complete enough
that both codebases derive behavior from it, not from each other):
- **Pairing messages** in the `Envelope` oneof: `PairingRequest`, `PairingResponse`
  (accept/reject + reason enum), and any completion/ack needed. Include protocol-version + a
  nonce/one-time-token field for the QR path.
- **SAS short-code derivation** — deterministic, language-agnostic, channel-bound: derive from a
  hash over BOTH peers' cert DER (canonically ordered, e.g. lexicographic on DER bytes) plus a
  transcript/nonce, truncated to a grouped decimal code (define digit count + grouping). MUST be
  computable identically in Kotlin (BouncyCastle/JDK) and Swift (swift-crypto). Specify the exact
  hash (SHA-256), the exact byte layout hashed, endianness, and the digit-extraction rule. This is
  the interop-critical definition — write it so a third implementer would match byte-for-byte.
- **QR-token flow** — QR encodes `{endpoint, deviceId, certFingerprint(SHA-256 of DER), one-time
  token}`. Define fingerprint computation and the verify rule (presented TLS cert's DER SHA-256 MUST
  equal the QR fingerprint → pin without digit comparison). No code-less fallback, ever (§5.3).
- **State machine + trust rules:** unpaired inbound connections limited to the pairing state machine;
  pairing request rate-limiting + unpaired-connection lifetime cap (§5.3 line 112); the
  **identity-changed** case (pinned cert no longer matches) is a distinct rejected state, never a
  silent re-TOFU (§7.1 line 187). Cert is pinned ONLY after SAS-confirm or QR-fingerprint-match.
- **Error/replay/downgrade semantics:** reject downgrade to code-less; nonce prevents replay.

**Review gate:** impartial architecture review of the design (downgrade/replay resistance, SAS
channel-binding soundness, cross-language determinism of the SAS bytes) before Task 2.

## Task 2 — JVM pairing implementation (TDD)
**Agent:** android-developer. In `:core:transport` (platform-free JVM): implement `Sas` (derivation
per spec), `QrToken` (encode/parse + fingerprint verify), and a `Pairing` layer that, on a
first-contact connection (peer cert not yet pinned), performs identity exchange, computes the SAS,
and returns a `PendingPairing{ sasCode, confirm(), reject() }` — `confirm()` pins the cert
(`TrustStore`) and completes; `reject()` tears down without pinning. Wire into `Connection` so an
unpinned peer yields pairing-pending rather than the current pre-pinned TOFU path; a pinned peer
keeps today's reconnect path. Fixtures: add SAS + QR-fingerprint known-answer vectors to
`proto/fixtures/` (shared, so Swift can assert the same vectors). Review gate.

## Task 3 — Swift pairing implementation (TDD)
**Agent:** macos-developer. Mirror Task 2 in `CompoteTransport`: `Sas`, `QrToken`, `Pairing` with
the same public shape (`PendingPairing`/confirm/reject), byte-identical SAS + fingerprint. MUST pass
the SAME known-answer vectors committed in Task 2 (`proto/fixtures/`). Review gate.

## Task 4 — Cross-platform integration rig (the M1 gate)
**Agent:** software-architect (owns `tools/interop/`) + verification. Extend
`tools/interop/run-interop.sh` (already proves raw JVM↔Swift mutual TLS) up the stack to run the
full M1 sequence over localhost between the real JVM stack and the real Swift stack:
1. **discover** (loopback beacon exchange — reuse `UdpBeacon`/`BonjourDiscovery` or a loopback shim),
2. **pair** — run BOTH the SAS path (assert both sides derive the identical grouped code, confirm,
   pin) AND the QR-token path (fingerprint match → pin), in both initiator directions,
3. **reconnect** — second connection now uses the pinned certs (TOFU reconnect, no pairing),
4. **capability exchange** + **ping/battery** round-trip.
Assert byte-level SAS parity (JVM-derived == Swift-derived) and known-answer-vector parity. Emit a
clear PASS/FAIL summary. This script is the runnable M1 acceptance gate.

## Task 5 — Whole-branch review + merge
Impartial whole-branch review (protocol correctness, cross-language SAS determinism, trust-pinning
only-after-confirm, no code-less path, no `:core:*` platform leakage). Fix blockers. Merge `--no-ff`
to `main` per the established per-sub-project cadence. Update ledger + memory.

## Tracked follow-ups (from reviews — not merge blockers)
Recorded from the architecture + whole-branch reviews; address before GA, not required for the M1 gate:
- **Half-open pairing on lost final ACCEPT (track before GA).** The SAS responder pins when it *writes*
  its final `PairingConfirm{ACCEPT}`, before confirming the initiator received it. If that last frame is
  lost: responder=pinned, initiator=unpinned; on reconnect the responder short-circuits to `.ready` and
  won't service the initiator's re-pair `PairingRequest`. Rare (lost final frame) and user-recoverable
  (unpair/re-pair). Fix candidates: live-socket "peek the first post-Identity frame" so an already-pinned
  responder still services a re-pair request, and/or an explicit pairing-completion ack. (Half-open
  *recovery* logic already exists and is tested at the `Pairing.responder` layer; the gap is wiring it
  into the live server loop.)
- **Server-loop enforcement (next sub-project — session/server layer).** `UNPAIRED_IDLE_TIMEOUT` and the
  §6 "an unpaired connection accepts only pairing bodies" rule live above `:core:transport`. Safe today
  because `establishOrPair` returns `NeedsPairing` with no `Session`, so no non-pairing body can be routed
  pre-pin — but the timeout + explicit rejection belong in the connection loop when it's built.
- **Rig coverage extensions.** Exercise the reverse TLS direction (JVM-initiator / Swift-responder), and
  replace the cross-language discovery file-shim with real mDNS in the manual matrix (§10 line 161).
- **`BlockingNWFrameTransport` promotion.** Lives in the Swift test target; promote to `Sources` only if
  production ever needs synchronous pairing over `NWConnection` (the real app path is async).

## Out of scope (later sub-projects)
Pairing **UI** (QR display/scan, SAS confirm screens, permission sequencing — §7.1/§7.3) is a
separate Android+Mac UI sub-project after the protocol interoperates. Resumable payload transfer +
pre-auth fuzzing (also in the §10 M1 rig) follow once the pairing/session rig is green. Actual mDNS
over a real LAN (vs. loopback shim) is validated in the manual matrix (§10 line 161).
