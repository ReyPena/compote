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
- **Device metadata (display-only).** `Identity` additionally carries static metadata for the
  peer to show its user: `display_name` (field 2 — the human name, e.g. "Rey's Pixel 8"),
  `manufacturer` (field 9 — OEM, e.g. "Google"/"Samsung"), and `model` (field 10 — hardware
  model, e.g. "Pixel 8"/"SM-S918B"). These are exchanged in the `Identity` at the pairing
  handshake so a peer has them immediately after pairing. They are **display-only and never a
  trust input**: identity and trust remain the **pinned leaf cert + `device_id`** (§5, §6); a
  changed `display_name`/`manufacturer`/`model` has no bearing on trust and MUST NOT be treated
  as identity. All three are optional (proto3 empty-string default) and forward-compatible —
  absence renders as unknown/blank in the UI, never an error.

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
| `PAIRING_NONCE_LEN` | 32 bytes | Exact length of a revealed nonce (`nonce_r`, `nonce_reveal`) when present; any other length → `PROTOCOL_INCOMPATIBLE`. |
| `NONCE_COMMIT_LEN` | 32 bytes | Exact length of `nonce_commit` (a SHA-256 digest); any other length → `PROTOCOL_INCOMPATIBLE`. |
| `PAIRING_TOKEN_LEN` | 16 bytes | Exact length of `pairing_token`. |

### 5.1 Message flow (both paths, uniform) — commit-then-reveal

The SAS nonce exchange is **ZRTP-style commit-then-reveal**: each side must fix its nonce
contribution *before* it learns the peer's contribution, which is what makes the short SAS
actually channel-binding (see §5.5 for the attack this closes). The initiator commits first
(it sends a hash of its nonce), the responder then reveals its nonce, and only then does the
initiator reveal its own.

The **initiator** is the dialer / TLS client (§4). After the TLS handshake and the
`Identity` exchange (§4), if the peer `device_id` is unpinned the connection enters the
pairing state machine (§6). The message order below is **normative and fixed** — an
implementation MUST send/expect exactly this sequence:

1. **initiator → responder** `PairingRequest{ nonce_commit, [pairing_token] }`.
   The initiator picks a fresh 32-byte `nonce_i`, keeps it secret, and sends
   `nonce_commit = SHA-256(nonce_i)` (exactly 32 bytes). `pairing_token` is present **iff**
   this is a QR attempt (the token decoded from the scanned QR; §5.2).
2. **responder → initiator** `PairingResponse{ pairing_nonce, outcome, [reject_reason] }`.
   - The responder may decline immediately with `outcome=REJECT` + a reason
     (`RATE_LIMITED`, `IDENTITY_CHANGED`, `INVALID_TOKEN`, `PROTOCOL_INCOMPATIBLE`); the
     attempt ends and no cert is pinned.
   - Otherwise `outcome=ACCEPT` and `pairing_nonce` = `nonce_r`, a fresh 32-byte value the
     responder now **reveals**. (The responder is safe to reveal because the initiator has
     already committed and can no longer choose `nonce_i` to force a match.) The initiator can
     now compute the SAS (it holds `nonce_i`, `nonce_r`, and both leaf certs); the responder
     cannot yet (it lacks `nonce_i`).
3. **initiator → responder** `PairingConfirm{ outcome, [reject_reason], nonce_reveal = nonce_i }`.
   The initiator **reveals** `nonce_i` (exactly 32 bytes) and sets `outcome` to its **final**
   decision (SAS path: the human's confirm/reject of the code the initiator now displays;
   QR path: auto-`ACCEPT`). On receipt the responder MUST verify
   `SHA-256(nonce_reveal) == nonce_commit` **before** deriving the SAS or pinning; mismatch →
   `PairingResponse`-less hard stop: reply `PairingConfirm{REJECT, PROTOCOL_INCOMPATIBLE}` and
   drop, **no pin**. Only after a successful verify does the responder derive the SAS and (SAS
   path) display it to its user.
4. **responder → initiator** `PairingConfirm{ outcome, [reject_reason] }` — the responder's
   **final** decision (SAS path: its human's confirm/reject; QR path: auto-`ACCEPT`).
   `nonce_reveal` is empty in the responder's confirm.

Because the responder can only display the SAS after step 3, the **initiator's** user
necessarily confirms first and the **responder's** user second; this ordering is inherent to
commit-then-reveal and is normative. (This is a minor UX sequencing, not a security ordering:
neither side pins until both `ACCEPT`.)

**Pinning rule (critical, identical on both sides):** a side pins the peer's presented
leaf cert under the peer's `device_id` **iff** its own decision is ACCEPT **and** it has
received the peer's `PairingConfirm{ACCEPT}` (and, on the responder, only after the commit
verified). Any REJECT (from either side), any commit-verify failure, any timeout, or a
dropped connection → **no pin**. This makes pinning strictly two-sided.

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
then runs the normal §5.1 sequence as initiator, i.e. its `PairingRequest` carries
`nonce_commit` **and** `pairing_token = decode(tk)`.

**Verify rule (displayer side):** the displayer validates the presented `pairing_token`:
it must exist, be unexpired (`QR_TOKEN_TTL`), and be unused. On success it marks the token
**used** (single-use) and proceeds; possession of the token proves the peer physically saw
the screen, so the displayer trusts the peer's identity without a digit comparison. On
failure → `PairingResponse{REJECT, INVALID_TOKEN}`.

**No QR→SAS downgrade (normative).** A MITM must not be able to strip `pairing_token` to
force the weaker SAS path. Therefore: **a responder that displayed a QR for the current
pairing session MUST reject a token-less (SAS-path) `PairingRequest` for that session** with
`PairingResponse{REJECT, INVALID_TOKEN}`. The SAS path is valid **only** for sessions in
which the responder displayed **no** QR (the explicit no-camera / manual-code mode). A
pairing session is the responder's current pairing UI activation; while a QR with a live
token is outstanding, only token-bearing requests are accepted.

In the QR path both sides therefore reach a verified decision without human digit entry, and
emit `PairingConfirm{ACCEPT}` automatically. The nonces are still committed/revealed and
hashed (they add transcript freshness and keep the §5.1 sequence uniform), but the SAS code
is not shown.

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
**as observed on THIS TLS connection, never re-encoded** — the exact stored/received bytes
that `X509Certificate.getEncoded()` (JSSE) and `SecCertificateCopyData` (Security.framework)
return for the peer/self leaf certificate. An implementation MUST NOT parse-and-re-serialize
the certificate before hashing (re-encoding can change DER byte-for-byte and would break
cross-language agreement). `nonce_i` = `PairingConfirm.nonce_reveal` (the initiator's revealed
nonce, after the responder has verified `SHA-256(nonce_i) == PairingRequest.nonce_commit`);
`nonce_r` = `PairingResponse.pairing_nonce` (the responder's revealed nonce). Both are exactly
32 bytes — **an `ACCEPT` `PairingResponse` or a `PairingConfirm` reveal whose nonce field is
not exactly 32 bytes MUST be rejected** (`PROTOCOL_INCOMPATIBLE`), before any hashing. Each
nonce is bound to its owner's cert: `(cert_i, nonce_i)` and `(cert_r, nonce_r)`.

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

The SAS derivation is unchanged by commit-then-reveal (the commitment only authenticates the
nonce *exchange*, not the SAS input), so this vector remains valid.

**Commitment known-answer vector** (for the §5.1 step-1 / step-3 check):

```
nonce_i      = AA × 32 bytes
nonce_commit = SHA-256(nonce_i)
             = e0e77a507412b120f6ede61f62295b1a7b2ff19d3dcc8f7253e51663470c888e
```

### 5.4 Replay / downgrade / error semantics

- **Replay:** each attempt uses fresh 32-byte nonces, so the SAS transcript is unique per
  connection; a captured pairing exchange replayed later yields a different SAS (or fails).
- **Nonce grinding (commit-then-reveal):** see §5.5.
- **One-time token:** single-use and `QR_TOKEN_TTL`-bounded; a replayed, expired, or unknown
  token → `PairingResponse{REJECT, INVALID_TOKEN}`.
- **No code-less downgrade:** every `PairingRequest` MUST carry a 32-byte `nonce_commit`
  (enabling SAS) and MAY additionally carry a token (QR). There is **no** message that
  requests pairing without a verification path, so downgrade-to-code-less is *unrepresentable*
  on the wire. A request with an absent/empty/wrong-length `nonce_commit` → `PROTOCOL_INCOMPATIBLE`.
- **No QR→SAS downgrade:** see §5.2 (a QR-displaying responder rejects token-less requests).
- **Reason triggers** (`PairingRejectReason`): `USER_REJECTED` — a human declined the SAS;
  `IDENTITY_CHANGED` — see §6; `RATE_LIMITED` — `PAIRING_RATE_LIMIT` exceeded;
  `PROTOCOL_INCOMPATIBLE` — `protocol_version` outside the supported window (§3) or a malformed
  pairing field (e.g. bad nonce length); `TIMEOUT` — `PAIRING_TIMEOUT` elapsed;
  `INVALID_TOKEN` — QR token unknown/expired/already used.

### 5.5 Why commit-then-reveal (the grinding attack it closes)

Without a commitment, a man-in-the-middle that terminates both TLS legs learns both leaf certs
and both nonces and gets to **choose** the nonce it forwards on each leg. Because the SAS is a
short (6-digit) hash over those attacker-controlled nonces, the MITM can **grind offline** —
try ~10⁶ candidate forwarded-nonces (a fraction of a second of SHA-256, well inside
`PAIRING_TIMEOUT`) until the code it forces onto the initiator's screen equals the code it
forces onto the responder's screen. Both humans then see matching codes and confirm a
man-in-the-middled channel. `PAIRING_RATE_LIMIT` does not help — the grinding is entirely local
to the attacker. A short hash over attacker-chosen input is therefore **not** channel binding.

Commit-then-reveal removes the attacker's freedom: the initiator publishes `SHA-256(nonce_i)`
in step 1, fixing `nonce_i` before anyone reveals a raw nonce. The responder reveals `nonce_r`
in step 2 already bound to that commitment; it cannot grind `nonce_r` because it does not yet
know `nonce_i`. The initiator reveals `nonce_i` in step 3, and the responder verifies it
against the commitment before deriving the SAS — so the initiator cannot substitute a ground
`nonce_i` either. Neither side (nor a MITM in the middle) can choose a nonce *after* seeing the
peer's, which is exactly the property a short SAS needs.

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
- **Half-open pairing recovery (normative).** The final `PairingConfirm{ACCEPT}` (§5.1 step 4,
  or step 3 as seen by the responder) can be lost in transit, leaving **one side pinned and
  the other not**. The unpinned side will re-initiate pairing on the next connection, so the
  already-pinned side MUST handle it: **a `PairingRequest` arriving from a peer whose
  `device_id` is already pinned AND whose presented leaf DER *matches* the pin MUST be treated
  as a re-pair — accept it and re-run the §5.1 confirm flow — NOT as an unpaired-only-surface
  violation.** Re-pinning the identical cert is idempotent, so this is safe. This applies
  **only** when the DER matches the existing pin; a pinned `device_id` presenting a *different*
  DER is `IDENTITY_CHANGED` (the hard reject above), never a re-pair.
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

## 8. Capabilities & live reporting (post-pairing session)

Feature bodies flow only on a **paired** connection (§6): once both sides are pinned, the
connection proceeds to `connected` and exchanges feature envelopes. What a peer will send /
accept is negotiated by the capability strings in `Identity.incoming_capabilities` /
`outgoing_capabilities` (§3) — behavior is **capability-gated, never inferred from
`protocol_version`**. A capability id is an opaque lowercase ASCII token.

### 8.1 Canonical capability ids

| Capability id | Body | Meaning |
|---|---|---|
| `battery` | `Battery` (Envelope field 18) | The advertiser (in its `outgoing_capabilities`) will send live `Battery` reports over the established session. A peer that wants to receive them lists `battery` in its `incoming_capabilities`; the capability is negotiated (present on both) before any report is sent. |
| `ping` | `Ping` (Envelope field 17) | Liveness/echo. |
| `notifications` | (plugin) | The phone mirrors its OS notifications to the desktop. Gated on notification-access being granted on the phone. |
| `messages` | `SmsConversationsRequest`/`SmsConversationList`/`SmsThreadRequest`/`SmsThread`/`SmsSendRequest`/`SmsSendResult`/`SmsIncoming` (Envelope fields 38–44) | Phone → Mac SMS browse + send + live receive (§8.9): the Mac pages conversations and threads, sends texts, and receives live incoming pushes. Gated on `READ_SMS`/`RECEIVE_SMS`/`SEND_SMS` **and shipped in the sideload/`full` Android flavor only** — the Play flavor never declares the permissions and never advertises `messages`. |
| `contacts` | `ContactsRequest`/`ContactsList`/`ContactRequest`/`ContactDetail` (Envelope fields 45–48) | Phone → Mac read-only contacts browse + search (§8.10): the Mac pages the contact book (alphabetical by display name), optionally filters by a search `query`, and fetches full per-contact detail. Also the name-resolution source the SMS/notification plugins call when granted. Gated on `READ_CONTACTS`; read-only (no write permission ever). |
| `files` | `FileOffer`/`FileAccept`/`FileChunk`/`FileComplete`/`FileCancel` (Envelope fields 28–32) | Bidirectional file transfer (§8.7): either peer may offer a file, streamed in chunks over the established session, SHA-256-verified and offset-resumable. Gated on storage / `READ_MEDIA_*` on the phone. |
| `photos` | `PhotoLibraryRequest`/`PhotoListing`/`PhotoThumbnailRequest`/`PhotoThumbnail`/`PhotoDownloadRequest` (Envelope fields 33–37) | Phone → Mac photo/video browse + download (§8.8): the Mac pages the phone's library (newest-first), fetches downscaled thumbnails, and pulls **originals over the file engine** (§8.7). Gated on `READ_MEDIA_IMAGES`/`READ_MEDIA_VIDEO`. |
| `clipboard` | (plugin) | The phone shares clipboard contents. No special OS permission (app-level enable). |

(The example id `compote.battery` from planning was **not** adopted — the canonical token is the
bare `battery`, already used by the transport/session layer. Ids are additive; new features ship
as new ids, never by repurposing an existing one.) A capability id is an opaque lowercase ASCII
token; ids above are the **canonical set**. The `notifications`…`clipboard` ids are
**display/feature-gating only** — like every capability string they are **never a trust input**,
and a receiver MUST NOT infer trust or bypass pairing from them (identity/trust remain the pinned
leaf cert + `device_id`, §5, §6). An unrecognized id is ignored, never an error (§2, §3).

### 8.3 `CapabilityUpdate` — live enabled set (phone → Mac)

`CapabilityUpdate` (Envelope field 22) carries the **live, authoritative** set of capability ids
the phone currently has **enabled AND granted**. Semantics:

- **Direction & prerequisite.** Sent by the phone over an **established** (paired, §6) session.
- **When to send.** Once on connect (the current enabled set), then again **whenever it changes** —
  the user toggles a capability on/off, or the underlying OS permission is granted/revoked (the
  phone re-checks on resume). Each message carries the **full** current set (not a delta).
- **Relationship to `Identity.outgoing_capabilities`.** `Identity.outgoing_capabilities` is the
  set **advertised at handshake**; `CapabilityUpdate` is the **live** set the Mac should display and
  gate on. A `CapabilityUpdate` **supersedes/refines** the handshake set mid-session: the Mac MUST
  treat the most recent `CapabilityUpdate` as authoritative for what the phone actually shares now
  (an id present at handshake but absent from the latest update is **not** currently enabled).
- **Trust.** Display/feature-gating only; never a trust input. Ids the Mac does not recognize are
  ignored (§3).

### 8.4 `CapabilityRequest` — advisory ask (Mac → phone)

`CapabilityRequest` (Envelope field 23) is an **advisory** request from the Mac asking the phone to
enable one capability (`capability` = a canonical id). On receipt the phone surfaces the relevant
OS permission prompt / enable flow to its user; it **does NOT auto-enable** — the user must still
grant the permission. It is purely a hint: the **authoritative** result is whatever the phone
reports in its next `CapabilityUpdate`. An unrecognized/already-enabled id is a no-op. Never a trust
input.

### 8.2 `Battery` report semantics

- **Direction & prerequisite.** Sent by the peer that advertised `battery` in
  `outgoing_capabilities`, only after the capability is negotiated and the session is
  `connected`. In v1 the phone (`DEVICE_TYPE_PHONE`) is the sender and the desktop displays it.
- **When to send.** One report on connect (initial state), then **on-change** (level, charging,
  or low transitions), **throttled** so rapid changes coalesce (e.g. minimum ~30 s between
  level-only reports; charging/low transitions may send immediately). Throttling is a sender
  policy, not wire-normative.
- **Fields.** `level` = battery percentage `0..100`; `charging` = plugged-in/charging; `low` =
  the OS-reported low-battery/low-power state (a display hint — a receiver MUST NOT synthesize
  `low` from `level`, and MUST tolerate `low=false` while `level` is small).
- **Forward-compat.** `Battery` is an ordinary feature body: unknown future fields are ignored
  (§2), and a peer that never negotiated `battery` simply never sends/expects it.

### 8.5 Notification mirroring (phone → Mac)

Three bodies mirror the phone's OS notifications to the desktop, all **gated by the
`notifications` capability** (§8.1): they are sent ONLY when the phone has notification-access
granted AND the capability is enabled and negotiated (present in the live `CapabilityUpdate`,
§8.3). When the toggle is off or access is revoked, none of these bodies are sent. Icons are
intentionally omitted (`app_name` only) to keep frames small.

| Body | Envelope field | Direction | Meaning |
|---|---|---|---|
| `Notification` | 24 | phone → Mac | A notification was posted or updated on the phone. |
| `NotificationRemoved` | 25 | phone → Mac | A notification was removed/dismissed on the phone. |
| `NotificationAction` | 26 | Mac → phone | Act on a mirrored notification (v1: dismiss only). |

- **`key`.** `Notification.key` is the phone's **stable notification key**. It is the sole
  correlation handle across the three bodies: re-sending a `Notification` with the same `key`
  is an **update** of the existing mirror; `NotificationRemoved.key` removes that mirror; and
  `NotificationAction.key` names the notification to act on. The Mac echoes the `key` it
  received; it never mints its own.
- **`Notification` fields.** `app_name` = human app label (no icon transferred);
  `package_name` = source app package/bundle id; `title`/`text` = the notification title and
  body/preview (either may be empty); `posted_at_ms` = phone wall-clock post time in epoch
  millis; `dismissible` = true iff the user can dismiss it (clearable / not ongoing);
  `category` = an optional OS category hint (e.g. `msg`/`email`/`call`, may be empty).
- **`NotificationAction`.** `action` is a nested enum `{ ACTION_UNSPECIFIED = 0,
  ACTION_DISMISS = 1 }`. In v1 the Mac sends `ACTION_DISMISS` when the user dismisses the
  mirrored notification on the Mac → the phone cancels the underlying notification (which then
  produces a `NotificationRemoved` for any other mirror). `ACTION_UNSPECIFIED` is ignored.
  Reply and other actions are a future extension (new enum values / bodies, additive).
- **Forward-compat.** All three are ordinary feature bodies: unknown future fields and
  unknown `Action` enum values are ignored (§2, §3); a peer that never negotiated
  `notifications` never sends/expects them.

> **PRIVACY (normative).** Notification content is **sensitive** — it routinely contains SMS
> bodies, 2FA/OTP codes, and message previews. It therefore flows **only** over the encrypted,
> paired session (§6) and **only** while the `notifications` capability is enabled. The Mac
> **SHOULD NOT** persist notification plaintext beyond what a live display requires: mirrored
> content is held in memory for the currently-shown notifications and dropped on
> `NotificationRemoved` / disconnect / capability-off. There is **no plaintext cache database**
> and no on-disk log of notification `title`/`text`. Implementations MUST NOT write notification
> content to application logs. This handling feeds the tracked security-review pass.

### 8.6 Clipboard sharing (bidirectional)

One body shares clipboard contents between the phone and the Mac, **gated by the `clipboard`
capability** (§8.1): it is sent ONLY while the capability is enabled and negotiated (present in
the live `CapabilityUpdate`, §8.3) on both peers. When the toggle is off, no `Clipboard` body is
sent or accepted. Unlike notifications, the flow is **bidirectional** — either peer may send.

| Body | Envelope field | Direction | Meaning |
|---|---|---|---|
| `Clipboard` | 27 | phone ↔ Mac | The sender's clipboard changed; apply `text` locally. |

- **Fields.** `text` = the clipboard contents as UTF-8 (the only content type in v1);
  `at_ms` = the sender's wall-clock time the clipboard changed, epoch millis (advisory — useful
  for last-write-wins tie-breaks and staleness, never a trust input).
- **Text-only MVP.** Only plain text is carried. Rich clipboard types (images, files, RTF) are a
  future extension (new fields/bodies, additive per §2/§3); a v1 peer ignores what it can't render.
- **Size cap.** Clipboard payloads can be large. A sender **SHOULD** skip sharing clipboard text
  larger than **~100 KB**; a receiver **MAY** ignore an oversize `Clipboard`. This is a soft guard
  to keep frames small, not a wire-enforced limit.
- **Loop prevention (implementer responsibility).** Because the flow is bidirectional and both
  sides observe their own OS clipboard, a naïve implementation echoes values back and forth
  forever. Each side **MUST** record the last value it received (or set locally) and **MUST NOT**
  re-send a clipboard change that equals that value. The `at_ms` field aids de-duplication. The
  protocol carries no loop token; suppression is the implementers' responsibility on each platform.
- **Platform reality (normative context).** macOS `NSPasteboard` is freely readable/writable.
  **Android 10+ restricts the clipboard**: only a foreground app (or the active IME) may read or
  modify it. Android→Mac sharing is therefore best-effort (while Compote is foregrounded or on an
  explicit "Send clipboard" action); Mac→Android `setPrimaryClip` applies when the app is
  foregrounded, else is stashed and applied on next foreground. Implementations MUST communicate
  this limitation honestly in the UI rather than fail silently.
- **Forward-compat.** `Clipboard` is an ordinary feature body: unknown future fields are ignored
  (§2, §3); a peer that never negotiated `clipboard` never sends or expects it.

> **PRIVACY (normative).** Clipboard content is **sensitive** — it routinely contains passwords,
> 2FA/OTP codes, API tokens, and personal text. It therefore flows **only** over the encrypted,
> paired session (§6) and **only** while the `clipboard` capability is enabled. Neither peer may
> persist clipboard plaintext beyond the **live OS pasteboard** (plus, on Android, a single
> pending value awaiting foreground application, held in memory and dropped on
> disconnect / capability-off). There is **no plaintext clipboard-history database** in v1.
> Implementations MUST NOT write clipboard `text` to application logs. This handling feeds the
> tracked security-review pass.

### 8.7 File transfer (bidirectional, resumable, verified)

Five bodies move one file at a time between the phone and the Mac, **gated by the `files`
capability** (§8.1): they are sent ONLY while `files` is enabled and negotiated (present in the
live `CapabilityUpdate`, §8.3) on both peers. The flow is **bidirectional** — either peer may
offer. In v1 chunks ride the **established session** (the same encrypted frame stream as every
other body); a dedicated payload side-channel socket is a documented **follow-up**, not v1.

| Body | Envelope field | Direction | Meaning |
|---|---|---|---|
| `FileOffer` | 28 | offer → peer | "I want to send you this file" — carries `name`, `size`, `mime`, and the whole-file `sha256`. |
| `FileAccept` | 29 | peer → offer | "Send it, starting at `resume_offset`" (0 for fresh; a partial length to resume). |
| `FileChunk` | 30 | offer → peer | One contiguous slice of file bytes at absolute `offset`. |
| `FileComplete` | 31 | offer → peer | "That was the last byte" — the receiver now verifies + commits. |
| `FileCancel` | 32 | either | Abort this transfer; the receiver deletes its temp part. |

- **Chunking & bounded memory.** The sender streams the file in ~**64 KiB** `FileChunk`s from
  `resume_offset` to EOF; neither side buffers the whole file in memory. Chunks are contiguous
  and in ascending `offset`; a receiver MUST reject an out-of-order/gapped `offset`.
- **End-to-end verification (normative).** `FileOffer.sha256` is the SHA-256 of the entire source
  file (exactly 32 bytes). The receiver computes a running SHA-256 over the bytes it commits
  (including any resumed prefix) and, on `FileComplete`, MUST verify the digest equals
  `FileOffer.sha256` **and** the committed length equals `FileOffer.size`. On any mismatch the
  transfer FAILS: the receiver deletes its temp part and MUST NOT leave a partial file at the
  destination.
- **Temp file + atomic rename (normative).** The receiver writes into a **temp part file**, never
  directly to the destination. Only after the hash + size verify does it **atomically rename** the
  temp file onto the destination path (same filesystem). A reader of the destination therefore
  never observes a torn/partial file.
- **Name sanitization (SECURITY, normative).** `FileOffer.name` is attacker-controlled. The
  receiver MUST reduce it to a bare **basename**: strip any directory components and path
  separators (`/` and `\`), reject/neutralize `.`/`..` and empty/hidden-only names, and never
  interpret it as an absolute or relative path. The file is created strictly inside the receiver's
  chosen destination directory. This closes path traversal (`../../etc/authorized_keys`,
  `C:\Windows\...`, NUL-embedded names, etc.).
- **Resume.** If the receiver already holds a temp part for the **same** file (matched by
  sanitized name + identical `sha256`) whose length ≤ `size`, it replies `FileAccept.resume_offset
  = partLength`; the sender seeks there and streams only the remaining bytes. Resume is valid only
  when the source is unchanged — the offer's `size` + `sha256` are the unchanged-source proof, and
  the final full-file hash check is the backstop (a stale/mismatched part fails verification and is
  discarded, never committed). A fresh offer (no matching part, or a mismatch) uses
  `resume_offset = 0`.
- **Interrupt vs. cancel.** A dropped connection mid-transfer LEAVES the temp part in place so the
  next offer can resume it. An explicit `FileCancel` (or a verification failure) DELETES the temp
  part. Either distinction never leaves a partial at the destination.
- **Sizing / disk.** `size` is advisory-checked: a receiver MAY refuse offers beyond a size cap or
  when free disk space is insufficient (reply `FileCancel`). Not wire-enforced.
- **Forward-compat.** These are ordinary feature bodies: unknown future fields are ignored (§2,
  §3); a peer that never negotiated `files` never sends or expects them.

> **PRIVACY (normative).** File contents are **sensitive**. They flow **only** over the encrypted,
> paired session (§6) and **only** while the `files` capability is enabled. Implementations MUST
> NOT write file **contents** to application logs (log sizes/ids/outcomes only), and MUST NOT
> leave plaintext copies outside the destination the user chose (the temp part lives in a
> scratch/temp area and is deleted on cancel/failure). This handling feeds the tracked
> security-review pass.

### 8.8 Photos (phone → Mac browse + download)

Five bodies let the Mac browse the phone's photo/video library and pull originals, **gated by the
`photos` capability** (§8.1): they are sent ONLY while `photos` is enabled and negotiated (present
in the live `CapabilityUpdate`, §8.3) on both peers **and** the phone holds
`READ_MEDIA_IMAGES`/`READ_MEDIA_VIDEO`. When the toggle is off or the media permission is revoked,
none of these bodies are sent or served (the Mac MUST NOT render the gallery until the phone has
confirmed `photos` in a `CapabilityUpdate`).

This is **phone → Mac only** in the MVP: the Mac enumerates and downloads; there is **no Mac →
phone photo push** (pushing files to the phone is the `files` plugin's share path, §8.7).

| Body | Envelope field | Direction | Meaning |
|---|---|---|---|
| `PhotoLibraryRequest` | 33 | Mac → phone | "Give me a page of the library" — `limit`, `before_ms`, opaque `cursor`. |
| `PhotoListing` | 34 | phone → Mac | One page of `PhotoItem` metadata (no pixels) + `next_cursor`. |
| `PhotoThumbnailRequest` | 35 | Mac → phone | "Thumbnail these ids" — the visible grid cells. |
| `PhotoThumbnail` | 36 | phone → Mac | One downscaled JPEG for an id (long edge ≤ ~256 px, ≤ ~32 KB). |
| `PhotoDownloadRequest` | 37 | Mac → phone | "Send me the original for this id" — answered via the **file engine** (§8.7). |

- **Paging (cursor, newest-first).** `PhotoListing` items are ordered **newest-first** by capture
  time. `PhotoLibraryRequest.limit` bounds a page (the phone clamps to a server maximum; `0` ⇒
  server default); `before_ms` returns only items taken strictly before that epoch-millis (`0` ⇒
  most recent). `cursor` is an **opaque** continuation — the Mac echoes back a prior
  `PhotoListing.next_cursor` to fetch the next page and stops when `next_cursor` is empty. The
  cursor is phone-defined; the Mac MUST treat it as an opaque token, never parse it.
- **Thumbnail size budget (normative).** A `PhotoThumbnail.jpeg` is a **downscaled** JPEG with a
  long edge of **≤ ~256 px** and a payload of **≤ ~32 KB**, so a screen full of grid cells stays
  within the frame-size budget and the phone never decodes/ships full frames (no OOM/frame
  blowups). Thumbnails are NOT originals.
- **Originals ride the verified/resumable file engine (normative).** A `PhotoDownloadRequest` is
  **not** answered with a photos-specific transfer body. The phone resolves the `id` and REUSES the
  file transfer engine (§8.7): it sends a `FileOffer` (name/size/whole-file `sha256`) and streams
  `FileChunk`s, end-to-end SHA-256-verified and offset-resumable, committed via temp-file + atomic
  rename. There is **no parallel photo transfer path**. The received `PhotoItem.name` is
  attacker-controlled and MUST be sanitized to a bare basename on the receiver exactly as in §8.7.
- **Ids are opaque handles.** `PhotoItem.id` is a phone-local handle (e.g. a MediaStore id), never
  a filesystem path; the Mac uses it only in `PhotoThumbnailRequest`/`PhotoDownloadRequest`.
- **Forward-compat.** Ordinary feature bodies: unknown future fields are ignored (§2, §3); a peer
  that never negotiated `photos` never sends or expects them.

> **PRIVACY (normative).** The library **listing** and **thumbnails** are **sensitive** (they
> reveal what is in the user's camera roll). They flow **only** over the encrypted, paired session
> (§6) and **only** while the `photos` capability is enabled. Implementations MUST NOT keep a
> **plaintext at-rest cache** of the listing or thumbnails — they live in an **in-memory** cache
> only and are dropped when the session ends or `photos` is disabled. Do **not** log photo names,
> paths, or EXIF (log ids/counts/outcomes only). Originals inherit §8.7's privacy handling. This
> handling feeds the tracked security-review pass.

### 8.9 Messages / SMS (phone → Mac mirror + send)

Seven bodies let the Mac browse the phone's SMS conversations, open a thread, send a text, and
receive live incoming messages, **gated by the `messages` capability** (§8.1) **AND a build
flavor**. They are sent ONLY while `messages` is enabled and negotiated (present in the live
`CapabilityUpdate`, §8.3) on both peers **and** the phone holds `READ_SMS`/`RECEIVE_SMS` (and
`SEND_SMS` for the send path). When the toggle is off or a permission is revoked, none of these
bodies are sent or served (the Mac MUST NOT render Messages until the phone has confirmed
`messages` in a `CapabilityUpdate`).

This is **phone → Mac only**: the Mac enumerates, reads, and drives sends; the phone owns the SMS
subsystem. Sending is **Mac-driven and capability-gated** — the phone only sends a text in response
to an `SmsSendRequest` on an established, `messages`-enabled session.

**Flavor gate (normative, hard release-gate).** `READ_SMS`/`RECEIVE_SMS`/`SEND_SMS` are Google Play
**restricted permissions**: an app needs to be the default SMS handler or pass a Permissions
Declaration to use them, and Compote is a companion, not a default SMS app. Therefore **SMS ships
in the sideload/`full` Android flavor ONLY**. The Play (`play`) flavor MUST NOT declare or reference
the SMS permissions at all (permissions + the `SMS_RECEIVED` receiver live only in the `full`
source set), MUST NOT include the `SmsPlugin`, and MUST NOT advertise `messages` in
`Identity.*_capabilities` or any `CapabilityUpdate`. The merged `play` manifest therefore contains
**zero** SMS permissions. This is an automatic must-fix if violated (store-rejection / policy risk).

| Body | Envelope field | Direction | Meaning |
|---|---|---|---|
| `SmsConversationsRequest` | 38 | Mac → phone | "Give me a page of conversations" — `limit`, opaque `cursor`. |
| `SmsConversationList` | 39 | phone → Mac | One page of `SmsConversation` summaries (most-recent-first) + `next_cursor`. |
| `SmsThreadRequest` | 40 | Mac → phone | "Open this thread" — `thread_id`, `limit`, opaque `cursor`. |
| `SmsThread` | 41 | phone → Mac | One page of `SmsMessage` within the thread (most-recent-first) + `next_cursor`. |
| `SmsSendRequest` | 42 | Mac → phone | "Send this text" — `thread_id`/`address`, `body`, `client_ref`. |
| `SmsSendResult` | 43 | phone → Mac | Outcome of an `SmsSendRequest` — `client_ref` echoed, `ok`/`error`. |
| `SmsIncoming` | 44 | phone → Mac | Live push of a newly-received SMS (`inbound=true`, `status=0`). |

- **Text SMS MVP (MMS/RCS deferred).** v1 carries **plain-text SMS only**. MMS, RCS, and
  group/media messaging are **out of scope** and deferred to a future additive extension (new
  fields/bodies per §2/§3); a v1 peer ignores what it can't render. Long messages are the sender's
  concern (multipart send on the phone) — the wire still carries a single `body`.
- **Paging (cursor, most-recent-first).** `SmsConversationList` and `SmsThread` are ordered
  **most-recent-first**. `limit` bounds a page (the phone clamps to a server maximum; `0` ⇒ server
  default); `cursor` is an **opaque** continuation — the Mac echoes back a prior `next_cursor` to
  fetch the next page and stops when `next_cursor` is empty. The cursor is phone-defined; the Mac
  MUST treat it as opaque, never parse it.
- **`status` values.** `SmsMessage.status` is `0 received`, `1 sending`, `2 sent`, `3 failed`. An
  inbound message is `received`; an outbound message the Mac just requested is `sending`, then
  transitions to `sent` or `failed`. A receiver MUST tolerate unknown future status ints.
- **Send correlation (`client_ref`).** `SmsSendRequest.client_ref` is a **Mac-minted opaque token**;
  the phone echoes it in `SmsSendResult` (and in any mirrored sent row) so the Mac can match the
  optimistic bubble it drew to the confirmed/failed outcome. The Mac never mints the phone-local
  message `id`; the phone assigns it and returns it in `SmsSendResult.id`.
- **Ids are opaque handles.** `SmsConversation.thread_id` and `SmsMessage.id` are phone-local
  handles (e.g. MediaStore/Telephony ids), never anything the Mac parses.
- **Contact names.** `SmsConversation.display_name` is populated only if the `contacts` capability
  is granted on the phone; otherwise it is empty and the Mac shows the `address`.
- **Forward-compat.** Ordinary feature bodies: unknown future fields and unknown `status` ints are
  ignored (§2, §3); a peer that never negotiated `messages` never sends or expects them.

> **PRIVACY (normative).** SMS `body` and `address` are **HIGHLY sensitive** — they routinely carry
> 2FA/OTP codes and private conversations, and are among the most abuse-prone data on the device.
> They flow **only** over the encrypted, paired session (§6) and **only** while the `messages`
> capability is enabled. Implementations MUST NOT keep a **plaintext at-rest cache** of message
> bodies, addresses, or conversation snippets — they live in an **in-memory** cache only and are
> dropped when the session ends or `messages` is disabled. Message **bodies and addresses MUST NOT
> appear in logs** (log ids/counts/outcomes only — never `body`, `address`, `snippet`, or
> `display_name`). Combined with the flavor gate above, this handling feeds the tracked
> security-review pass.

### 8.10 Contacts (phone → Mac read-only browse + search)

Four bodies let the Mac browse and search the phone's contact book, **gated by the `contacts`
capability** (§8.1): they are sent ONLY while `contacts` is enabled and negotiated (present in the
live `CapabilityUpdate`, §8.3) on both peers **and** the phone holds `READ_CONTACTS`. When the
toggle is off or the permission is revoked, none of these bodies are sent or served (the Mac MUST
NOT render Contacts until the phone has confirmed `contacts` in a `CapabilityUpdate`).

This is **phone → Mac only and READ-ONLY**: the Mac enumerates, searches, and reads; the phone owns
the contact book. There is **no Mac → phone create/edit/delete** path in v1 (deferred), and the app
**never requests a contacts WRITE permission** — only `READ_CONTACTS`. The contacts provider is
additionally the **name-resolution source** the SMS/notification plugins optionally call: they map a
number to a display name **only** when `contacts` is granted (e.g. `SmsConversation.display_name`,
§8.9), otherwise they leave the name empty and show the raw address.

| Body | Envelope field | Direction | Meaning |
|---|---|---|---|
| `ContactsRequest` | 45 | Mac → phone | "Give me a page of contacts" — `limit`, opaque `cursor`, optional search `query`. |
| `ContactsList` | 46 | phone → Mac | One page of `Contact` (alphabetical by display name) + `next_cursor`. |
| `ContactRequest` | 47 | Mac → phone | "Give me full detail for this id" — a `Contact.id`. |
| `ContactDetail` | 48 | phone → Mac | The full `Contact` for a `ContactRequest`. |

- **Paging (cursor, alphabetical).** `ContactsList` items are ordered **alphabetically by display
  name**. `ContactsRequest.limit` bounds a page (the phone clamps to a server maximum; `0` ⇒ server
  default); `cursor` is an **opaque** continuation — the Mac echoes back a prior
  `ContactsList.next_cursor` to fetch the next page and stops when `next_cursor` is empty. The cursor
  is phone-defined; the Mac MUST treat it as an opaque token, never parse it.
- **Search (`query`).** `ContactsRequest.query` is an optional filter matched by the phone against
  the contact name / phone number / email (a substring/`LIKE` match); empty ⇒ all contacts. Search
  and paging compose (a `query` result is itself paged via `cursor`). Filtering happens **on the
  phone** so no unmatched contact data leaves the device.
- **Contact fields.** A `Contact` aggregates `display_name`, `phones`, `emails`, and `org` per
  contact; `phones`/`emails` are repeated `ContactField{label, value}` (label = a human hint like
  `mobile`/`home`/`work`, may be empty). Any field may be empty. `ContactsList` MAY carry a summary
  (e.g. display name + primary number) and the Mac fetches the rest via `ContactRequest` →
  `ContactDetail`; a phone MAY also populate full contacts directly in the list.
- **Ids are opaque handles.** `Contact.id` is a phone-local handle (e.g. a `ContactsContract`
  contact id), never a filesystem path or anything the Mac parses; it is used only in
  `ContactRequest`.
- **Avatar size budget (normative).** `Contact.avatar_thumb` is **OPTIONAL** — a small **downscaled
  JPEG** with a payload of **≤ ~16 KB** (modest long edge), so a screen full of contact rows stays
  within the frame-size budget and the phone never ships full-resolution photos. Empty ⇒ the Mac
  renders a monogram fallback. Avatars MAY be omitted entirely in the MVP (deferred) without
  affecting the rest of the flow.
- **Forward-compat.** Ordinary feature bodies: unknown future fields are ignored (§2, §3); a peer
  that never negotiated `contacts` never sends or expects them.

> **PRIVACY (normative).** The contact book is **sensitive PII** — names, phone numbers, and email
> addresses of the user's personal and professional network. It flows **only** over the encrypted,
> paired session (§6) and **only** while the `contacts` capability is enabled. Implementations MUST
> NOT keep a **plaintext at-rest cache** of contacts — the browse listing, per-contact detail, and
> the number→name resolution map live in an **in-memory** cache only and are dropped when the
> session ends or `contacts` is disabled. Contact **names, numbers, and emails MUST NOT appear in
> logs** (log ids/counts/outcomes only — never `display_name`, a `ContactField.value`, or `org`).
> Read-only + no write permission bounds the blast radius. This handling feeds the tracked
> security-review pass.
