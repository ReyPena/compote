# Plan: Architect security-review pass (pre-release threat model + sweep)

**Branch:** `feat/security-review` (off `main`, after USB merges). This is an AUDIT, not a feature — the
deliverable is a written threat model + a findings list; any must-fix code changes are applied on this branch
(TDD) and re-reviewed before merge. Runs BEFORE release-prep.

## Why
All features are built + individually reviewed. This pass looks at the WHOLE system's security posture end-to-end
and at the sensitive-data + trust surfaces together, plus the carry-forward items each plugin review flagged.

## Scope — do a real threat model
1. **Trust / pairing / transport (the core):** pinned mutual-TLS TOFU model; SAS (commit-then-reveal, the
   nonce-grinding MITM caught in design — re-verify the fix holds) + QR (fingerprint + one-time token);
   identity-changed = hard reject; per-device Keystore/Keychain-sealed identities; no false pin / no code-less
   pairing / no over-claim. Verify no path re-pairs or TOFUs silently on reconnect (Wi-Fi AND USB).
2. **The new inbound surface (USB `TetherListener`):** confirm the hardening (tether-IP bind, trust-only inbound,
   no pairing choreography with strangers, lifecycle teardown) fully closes the Wi-Fi-reachability + DoS window.
   Re-examine the all-interfaces question is truly resolved. Worker-pool exhaustion under flood.
3. **Sensitive-data at-rest + in-transit (per plugin):** notifications, clipboard, files, photos, SMS, contacts.
   For EACH: content rides only the encrypted session; NO plaintext at-rest cache (in-memory only, cleared on
   capability/session drop); NO PII/bodies/addresses/names/numbers/emails in logs; capability+permission gating
   with no over-claim. Specific carry-forwards collected below.
4. **Capability model:** a capability is advertised/active only when its permission is actually granted; a Mac
   `CapabilityRequest` only prompts, never auto-enables; no capability grants trust or bypasses pairing.
5. **Files/photos transfer:** path-traversal sanitize choke-point (adversarial name vectors incl. over-long),
   hash-verify + atomic-rename (no torn files), streamed-write bounded to offer.size (no disk exhaustion),
   temp `.part` at-rest (app-scoped; decide whether orphaned resumable parts need a TTL/GC — currently none;
   Android cache not reaped until OS clears cache).
6. **SMS flavor/policy gate:** re-prove the `play` merged manifest has ZERO SMS permissions + no receiver;
   recommend a CI assertion so it can't regress. Confirm SEND_SMS is requested (fixed) + send path bounded.
7. **Logging/telemetry sweep:** grep both stacks for any Log/print/NSLog/os_log that could emit sensitive
   content; confirm dev/loopback scaffolding is DEBUG/`BuildConfig.DEBUG`-gated and won't ship.
8. **Dependencies / license:** no GPL/copyleft anywhere; clean-room (no KDE Connect code); pinned crypto libs
   (BouncyCastle/JDK, swift-crypto/Apple Crypto, protobuf) — note versions + any CVE exposure.
9. **Secrets/committed artifacts:** local.properties/dist/keystores never committed; no embedded secrets.

## Carry-forward items collected from the plugin reviews (verify each is closed or triaged)
- **Files:** sanitize over-long-name vector coverage; `.part` orphan TTL/GC (none today); unbounded-write (FIXED —
  confirm the bound holds on both stacks).
- **Photos:** two-permission `photos` grant + granted-type-only enumeration (FIXED — confirm); in-memory-only
  thumbnails/listing survive any future macOS caching/Quick-Look; mid-transfer revoke (FIXED) + offer↔request
  correlation (FIXED).
- **SMS:** at-rest in-memory only (OS content://sms mirror is not a Compote cache — confirm); flavor gate CI
  assertion; send-path rate cap (FIXED — confirm bounded).
- **Contacts:** in-memory only; READ_CONTACTS only (no write scope); treat `contacts` as PII-equivalent to
  `messages` in the log audit; inbound re-gating (FIXED).
- **USB:** new inbound listener surface (HARDENED — re-verify); pinned-only on both link types.
- **Steady-state/pairing:** reconnect adopts only pinned; Forget unpins; Disconnect keeps pairing; bounded stray
  inbound.

## Method
Dispatch software-architect as the lead auditor with read access to the whole tree + all prior review notes.
Produce: (1) a threat-model doc `docs/superpowers/SECURITY.md` (assets, adversaries: LAN attacker / malicious
paired peer / lost-device / on-path; controls; residual risks), (2) a prioritized findings list (must-fix vs
should-fix vs accepted-risk). Apply must-fixes (TDD, per-platform agents), re-run the interop rig, re-review,
then merge `--no-ff`. Anything deliberately accepted for v1 is documented as a known residual risk.

## Out of scope
New features; a formal external pentest (recommend one pre-GA as a follow-up); fuzzing harness (nice-to-have,
can be a follow-up unless the pass finds a parser risk worth fuzzing).
