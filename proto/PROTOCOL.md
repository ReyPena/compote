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

## 5. Conformance
- The `fixtures/valid/*.bin` are canonical framed Envelopes; a conforming decoder MUST
  decode each and re-encode to identical bytes, consuming the whole buffer with no trailing
  bytes.
- The `fixtures/invalid/*.bin` MUST each be rejected; the matching `*.reason` states why.
