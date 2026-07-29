# Compote Wire Protocol (v1)

Status: normative. This document + `compote.proto` are the single source of truth.
Any behavior an implementation relies on that is not stated here must be added here first.

## 1. Framing
- A connection carries a sequence of **frames**. Each frame is:
  `uvarint(length) || message_bytes`
  where `length` is the byte count of `message_bytes` and `message_bytes` is a
  serialized `compote.v1.Envelope`.
- `uvarint` is the standard protobuf base-128 varint (LSB first, high bit = continuation).
- **MAX_FRAME_BYTES = 16 MiB (16777216).** A declared length greater than this MUST be
  rejected before allocating or reading the body.
- A decoder MUST reject: a truncated length varint; a varint longer than 10 bytes
  (> 64 bits); a declared length exceeding the remaining bytes; and a body that is not
  a valid `Envelope`.
- Canonical encoding: fields are serialized in ascending field-number order and proto3
  default values are omitted. Fixtures rely on this so that independent encoders agree
  byte-for-byte. Maps and unknown fields are avoided in fixtures to preserve this.

## 2. Envelope
- Every frame is exactly one `Envelope`.
- `protocol_version` (field 1) is present on every Envelope from v1 onward.
- `message_id` (field 2) correlates requests and responses; senders SHOULD set a unique id.
- `body` is a `oneof`. A peer that receives a `body` case it does not understand MUST
  ignore that frame (forward-compatible), never error the connection.

## 3. Versioning
- `protocol_version` is an integer. The supported window is **current and current-1 major**.
- A peer outside the window is surfaced to the UI as "update the other device"; it is not
  silently dropped.
- New features are added as new `oneof` cases + capability strings, negotiated in
  `Identity.incoming_capabilities`/`outgoing_capabilities`. Behavior is **capability-gated,
  never inferred from `protocol_version`**.

## 4. Roles & identity (recorded for later plans)
- Discovery service type: `_compote._tcp`; the listener port is advertised in the mDNS
  TXT record (a stable well-known default exists for manual add-by-IP).
- Transport is TLS 1.3 with per-device self-signed certs; the **dialer is always the TLS
  client**. On a simultaneous-connect race, the peer with the lexicographically smaller
  `device_id` is the dialer.
- `Identity` is exchanged immediately after the TLS handshake. `display_name` is only sent
  post-TLS; pre-TLS discovery advertises only an opaque `device_id`.

## 5. Pairing (first-contact trust establishment)

Pairing is the user-approved decision that turns an unknown peer certificate into a
**pinned** one. It runs on a single mutual-TLS connection (§4) over a peer whose
`device_id` is **not yet pinned**. Two verification paths exist — **QR** (primary, §5.3
of the design spec) and **SAS** (fallback). There is **no third, code-less path** (§5.4).

Concrete defaults (normative unless a later profile overrides them):

| Name | Value | Meaning |
|---|---|---|
| `PAIRING_TIMEOUT` | 120 s | From `PairingRequest` to the peer's `PairingConfirm`; exceeded → `TIMEOUT`, connection dropped. |
| `UNPAIRED_IDLE_TIMEOUT` | 30 s | An unpaired connection that sends no pairing progress is closed. |
| `PAIRING_RATE_LIMIT` | 5 attempts / 10 min | Per peer `device_id` **and** per source IP; beyond → `RATE_LIMITED`. |
| `QR_TOKEN_TTL` | 120 s | One-time token validity from QR generation; also single-use. |
| `PAIRING_NONCE_LEN` | 32 bytes | Exact length of `pairing_nonce`; any other length → `PROTOCOL_INCOMPATIBLE`. |
| `PAIRING_TOKEN_LEN` | 16 bytes | Exact length of `pairing_token`. |

### 5.1 Message flow (both paths, uniform)

The **initiator** is the dialer / TLS client (§4). After the TLS handshake and the
`Identity` exchange (§4), if the peer `device_id` is unpinned the connection enters the
pairing state machine (§6):

1. **initiator → responder** `PairingRequest{ pairing_nonce, [pairing_token] }`.
   `pairing_nonce` is 32 fresh random bytes. `pairing_token` is present **iff** this is a
   QR attempt (it is the token decoded from the scanned QR).
2. **responder → initiator** `PairingResponse{ pairing_nonce, outcome, [reject_reason] }`.
   - The responder may decline immediately with `outcome=REJECT` + a reason
     (`RATE_LIMITED`, `IDENTITY_CHANGED`, `INVALID_TOKEN`, `PROTOCOL_INCOMPATIBLE`); the
     attempt ends and no cert is pinned.
   - Otherwise `outcome=ACCEPT` and `pairing_nonce` is 32 fresh random bytes. Both sides now
     hold both leaf certs (from TLS) and both nonces, so both can compute the SAS (§5.3).
3. **each side → peer** `PairingConfirm{ outcome, [reject_reason] }` — that side's **final**
   decision. In the SAS path this is the human's confirm/reject of the displayed code; in the
   QR path it is auto-emitted (see §5.2). Both screens display the SAS concurrently in the SAS
   path, because the nonce round-trip (steps 1–2) precedes either decision.

**Pinning rule (critical, identical on both sides):** a side pins the peer's presented
leaf cert under the peer's `device_id` **iff** its own decision is ACCEPT **and** it has
received the peer's `PairingConfirm{ACCEPT}`. Any REJECT (from either side), any timeout,
or a dropped connection → **no pin**. This makes pinning strictly two-sided.

### 5.2 QR path (primary — stronger than SAS)

The displaying device (per the design spec, the Mac) generates a 16-byte one-time token and
renders a QR encoding this canonical URI:

```
compote://pair?v=1&ep=<host>:<port>&id=<device_id>&fp=<cert_fingerprint>&tk=<token_b64url>
```

- `v` — QR-format version, integer, currently `1`.
- `ep` — endpoint `host:port` the scanner should dial. IPv6 hosts are bracketed (`[::1]:5220`).
- `id` — the displaying device's `device_id` (percent-encoded).
- `fp` — the displaying device's **cert fingerprint** = **lowercase hex of `SHA-256(leaf cert DER)`**,
  exactly 64 hex chars. (Hex, not base64: case-insensitive, unambiguous, trivial to compare.)
- `tk` — the 16-byte one-time token, **base64url without padding** (22 chars).

All query values are percent-encoded per RFC 3986 where required.

**Verify rule (scanner side):** the scanner dials `ep`, completes mutual TLS, then computes
lowercase-hex `SHA-256` of the **presented TLS leaf cert DER** and compares it, constant-time,
to `fp`. **Match → the scanner may pin the displaying device's cert directly (no digit
comparison).** **Mismatch → hard abort: never pin, surface "identity mismatch".** The scanner
then sends `PairingRequest{ pairing_nonce, pairing_token = decode(tk) }`.

**Verify rule (displayer side):** the displayer validates the presented `pairing_token`:
it must exist, be unexpired (`QR_TOKEN_TTL`), and be unused. On success it marks the token
**used** (single-use) and proceeds; possession of the token proves the peer physically saw
the screen, so the displayer trusts the peer's identity without a digit comparison. On
failure → `PairingResponse{REJECT, INVALID_TOKEN}`.

In the QR path both sides therefore reach a verified decision without human digit entry, and
emit `PairingConfirm{ACCEPT}` automatically. The nonces are still exchanged and hashed (they
add transcript freshness), but the SAS code is not shown.

Rationale: the QR carries the displayer→scanner authentication (fingerprint) and the
scanner→displayer authentication (one-time token) in a single physically-witnessed artifact,
which is why the design spec calls it *stronger* than a compared code.

### 5.3 SAS short-code derivation (interop-critical — byte-exact)

The SAS is a 6-digit decimal code both users compare. It is derived **only** from the two
leaf certs and the two nonces actually seen on this connection, so a man-in-the-middle that
presents different certs to each side produces **different** codes on the two screens — the
human comparison then fails. This channel-binding is the entire security argument; implement
the bytes exactly.

**Inputs.** `cert_i`, `cert_r` = the initiator's and responder's TLS **leaf cert DER** bytes
(the exact bytes `X509Certificate.getEncoded()` / `SecCertificateCopyData` return).
`nonce_i`, `nonce_r` = `PairingRequest.pairing_nonce` and `PairingResponse.pairing_nonce`
(32 bytes each). Each nonce is bound to its owner's cert: `(cert_i, nonce_i)` and
`(cert_r, nonce_r)`.

**Canonical ordering.** Compare `cert_i` and `cert_r` as **unsigned byte strings,
lexicographically** (compare byte-by-byte; if one is a prefix of the other, the shorter is
smaller). Label the smaller-cert pair `(cert_lo, nonce_lo)` and the other `(cert_hi, nonce_hi)`.
`nonce_lo` is the nonce belonging to the owner of `cert_lo` (they travel together), **not**
the lexicographically smaller nonce. If the two cert DERs are byte-identical, abort (distinct
devices always have distinct keys; equality means a collision/attack).

**Hash input layout.** With `LP(b) = uint32_be(len(b)) || b` (a 4-byte big-endian unsigned
length prefix), the SHA-256 pre-image is the exact concatenation:

```
"compote-sas-v1"                         (14 ASCII bytes, no NUL terminator)
|| LP(cert_lo) || LP(nonce_lo)
|| LP(cert_hi) || LP(nonce_hi)
```

`digest = SHA-256(pre-image)`. Length prefixes make the concatenation unambiguous (no
`cert || nonce` boundary ambiguity); the `compote-sas-v1` label is domain separation and
versions the derivation (a future change ships as `compote-sas-v2`).

**Digit extraction.** Take `digest[0..3]` (the first 4 bytes), read them as a **32-bit
big-endian unsigned** integer `x`, and compute `code = x mod 1_000_000`. Render `code`
zero-padded to exactly **6 digits**, displayed grouped as `"NNN NNN"` (two groups of three,
single ASCII space). (Modulo bias from 2³² mod 10⁶ is ≈0.02% — negligible for a single
human-verified code inside the connection lifetime cap.)

**Known-answer vector** (self-check; DER blobs are placeholders):

```
cert_i  = 01020304            (hex)          nonce_i = AA × 32 bytes
cert_r  = 01020305            (hex)          nonce_r = BB × 32 bytes
  -> cert_lo = 01020304 (nonce_lo = AA×32), cert_hi = 01020305 (nonce_hi = BB×32)
pre-image (hex) =
  636f6d706f74652d7361732d763100000004010203040000002 0 aa…aa(32)
  000000040102030500000020 bb…bb(32)
  (exactly: 636f6d706f74652d7361732d7631 00000004 01020304 00000020 <32×aa>
            00000004 01020305 00000020 <32×bb>)
digest  = d51376f67905f82fba9220c01142a690ec93141fe1020ae968c80fb33795284f
x       = 0xD51376F6 = 3574822646
code    = 3574822646 mod 1000000 = 822646
SAS     = "822 646"
```

### 5.4 Replay / downgrade / error semantics

- **Replay:** each attempt uses fresh 32-byte nonces, so the SAS transcript is unique per
  connection; a captured pairing exchange replayed later yields a different SAS (or fails).
- **One-time token:** single-use and `QR_TOKEN_TTL`-bounded; a replayed, expired, or unknown
  token → `PairingResponse{REJECT, INVALID_TOKEN}`.
- **No code-less downgrade:** every `PairingRequest` MUST carry a 32-byte `pairing_nonce`
  (enabling SAS) and MAY additionally carry a token (QR). There is **no** message that
  requests pairing without a verification path, so downgrade-to-code-less is *unrepresentable*
  on the wire. A request with an absent/empty/wrong-length nonce → `PROTOCOL_INCOMPATIBLE`.
- **Reason triggers** (`PairingRejectReason`): `USER_REJECTED` — a human declined the SAS;
  `IDENTITY_CHANGED` — see §6; `RATE_LIMITED` — `PAIRING_RATE_LIMIT` exceeded;
  `PROTOCOL_INCOMPATIBLE` — `protocol_version` outside the supported window (§3) or a malformed
  pairing field (e.g. bad nonce length); `TIMEOUT` — `PAIRING_TIMEOUT` elapsed;
  `INVALID_TOKEN` — QR token unknown/expired/already used.

## 6. Pairing state machine & trust rules

The design spec's connection lifecycle is
`discovered → pairing → paired-offline → connecting → connected → degraded → offline`.
Pairing occupies the **`pairing`** state; the rules below govern what a connection may do
before it is trusted.

- **Unpaired connections are pairing-only.** After TLS + `Identity`, a connection whose peer
  `device_id` is not pinned is in `pairing`. It MUST accept **only** `Identity` and the three
  pairing bodies (`PairingRequest` / `PairingResponse` / `PairingConfirm`). Any other `body`
  case (`ping`, `battery`, future features) received before pinning is a protocol violation →
  drop the connection. (This is stricter than §2's forward-compat "ignore unknown body": the
  ignore rule applies to *paired* connections; an *unpaired* connection is a bare pairing
  channel.)
- **Trust evaluation on `Identity`** (keyed by `device_id`, using the presented leaf cert):
  - *unknown* `device_id` → enter the pairing flow (§5).
  - *pinned and cert DER matches* → trusted; proceed toward `connecting`/`connected` (the
    existing reconnect path — no pairing).
  - *pinned but cert DER differs* → **identity-changed**: respond
    `PairingResponse{REJECT, IDENTITY_CHANGED}` (or refuse the transition), drop, and surface
    the design spec's "This device's identity has changed / Forget and pair again" flow
    (§7.1). This is a **distinct rejected state — never a silent re-TOFU.**
- **Pin only after confirm.** The cert is written to the trust store **only** when the §5.1
  pinning rule is satisfied (SAS-confirm on both sides, or QR fingerprint-match + valid token
  on the respective sides). Never on an unconfirmed `UNKNOWN`; never on `CHANGED`.
- **Abuse bounds.** Pairing attempts are rate-limited (`PAIRING_RATE_LIMIT`); an unpaired
  connection is closed at `UNPAIRED_IDLE_TIMEOUT` of no progress and at `PAIRING_TIMEOUT`
  overall. Pre-TLS discovery advertises only the opaque `device_id` (design spec §5.3); the
  human `display_name` is exchanged only post-TLS, inside `Identity`.

## 7. Conformance
- The `fixtures/valid/*.bin` are canonical framed Envelopes; a conforming decoder MUST
  decode each and re-encode to identical bytes, consuming the whole buffer with no trailing
  bytes.
- The `fixtures/invalid/*.bin` MUST each be rejected; the matching `*.reason` states why.
