# Addendum: Review of the Commercial Pivot (Proprietary, Own-Protocol, GitHub-Only v1)

**Reviewer:** Same independent architecture reviewer (software-architect subagent) that produced `2026-07-23-architecture-review.md`.
**Scope:** Revises the original review in light of three new constraints: (1) proprietary/commercial licensing, no copyleft; (2) KDE Connect demoted to reference-only prior art — no interop, own wire format; (3) v1 distribution is GitHub direct download only.

---

## 0. Candid overall take on the pivot

The pivot is **internally coherent** — proprietary licensing and KDE Connect interop were always in tension (not legally, since re-implementation was defensible, but strategically and reputationally: selling a proprietary client into a GPL ecosystem's protocol invites hostility from that community and a moving-target compatibility burden you don't control). Cutting interop resolves original findings 2.2–2.5 at the root rather than patching them.

But be clear-eyed about what is being paid:

- **You lose the M1 de-risking the original review called the strongest thing in the spec.** With stock kdeconnect-android as the reference peer, M1 validated the entire stack against an implementation you didn't write. Now both endpoints are yours; a bug symmetric in both codebases passes every test and ships. Section (c) below is the *replacement* for that lost external oracle, and it must be resourced accordingly.
- **You lose the "day-one utility" goal (§2, goal 4) and the M1 success criterion.** The spec's goals section needs rewriting, not just the licensing section.
- **Sideload-only Android for a paid product is real friction** (unknown-sources flow, Restricted Settings unlock for the notification listener, no auto-update). Viable for an early-adopter v1, but it caps the addressable market and raises support cost per customer. See (e).
- **One thing improves silently:** the Play-flavor split is deferred along with Play distribution, so v1 can be a single full-featured build — a genuine simplification of the build and test matrix.

Net: the pivot is defensible and arguably cleaner for a commercial product, provided the owner accepts the M1 validation cost and the sideload ceiling knowingly.

---

## (a) Protocol: what to keep, change, and improve

**Right call now: a custom protocol that keeps KDE Connect's *architecture* and discards its *wire format*.** The architecture (mutual identity announcement, TLS 1.3 with per-device self-signed certs, TOFU pinning + SAS verification, capability negotiation, control channel + side-channel payload sockets) is sound prior art independent of KDE Connect — these are generic LAN-peer patterns. There is no reason to carry the wire-format debt.

### Keep (proven architecture)

1. **TLS 1.3, per-device self-signed certs, TOFU keyed by device ID, SAS short-code verification at pair time.** Keep the pinned-cert-change-is-hard-fail rule.
2. **Capability negotiation in the identity exchange.** Now gates *Tandem version skew* instead of foreign implementations.
3. **Control channel / payload side-channel split.**
4. **Three-tier discovery ladder** (mDNS + broadcast fallback + manual IP). Keep the mechanism, change the identifiers.

### Change (freed from compatibility)

5. **Service type and ports — resolve original finding 2.4 by construction.** Register an own Bonjour type (`_tandem._tcp` — register it with IANA/dns-sd) and pick a listener port outside 1716–1764 (dynamic port advertised via mDNS TXT record, one stable well-known default for the manual-IP path). Do **not** reuse `_kdeconnect._udp`.
6. **Framing: length-prefixed protobuf over newline-delimited JSON.** For a two-codebase product, protobuf with a single shared `.proto` repo is the divergence-killer — it mechanically solves original finding 1.2 because both codebases generate their codec from one source of truth. Length-prefixed varint framing; one `envelope` message with `type`, `id`, `body`. The single highest-leverage improvement the pivot unlocks.
7. **Versioning from day one — commercially load-bearing.** With a paid product you will have *paid version skew*. Specify now: protocol version in the identity exchange; a **minimum supported version window** (e.g., current and current−1 major); explicit "update the other device" UX outside the window; all feature evolution through capability flags, never version sniffing. A spec section, not a sentence.
8. **Fold the `tandem.*` extension namespace away.** Everything is first-class now; resume, QR pairing, etc. are just capabilities.

### Improve (things KDE Connect gets wrong that you can fix)

9. **Pairing: make QR pairing the primary flow.** QR encoding {endpoint, device ID, cert fingerprint, one-time pairing token} is *stronger* than SAS (no reliance on the user comparing digits). Keep SAS as fallback for the no-camera path. This also kills the v7-downgrade problem by construction — there is no legacy pairing mode. **Do not introduce one.**
10. **Cert lifecycle:** define lifetime and an in-band rotation handshake (new cert authenticated under the old pinned identity) in protocol v1, while it's cheap.
11. **Explicit session semantics:** define the simultaneous-connect dedup rule in the protocol spec itself (e.g., lexicographic device-ID comparison decides dialer), and make the TLS role convention boring (dialer = TLS client, always).
12. **Unpaired exposure:** identity broadcasts can advertise only an opaque device ID (name exchanged post-TLS); unpaired inbound connections limited to the pairing state machine only.

---

## (b) Disposition of the original 12 prioritized findings

| # | Original finding | Disposition under the pivot |
|---|---|---|
| 1 (High) | v8/SAS pairing version policy; no v7 downgrade | **Transformed, easier.** No legacy peers → no downgrade path unless you create one. Replaced by own version-window policy + "never add a code-less pairing mode." |
| 2 (High) | `core:session` layer, packet routing, plugin registry | **Unchanged, still High.** Owning the wire format makes a clean typed interface easier. |
| 3 (High) | Data-at-rest on Mac; Room DB purpose; purge-on-unpair | **Unchanged — raised in commercial weight.** Paying customers' SMS history on a Mac is a liability question. |
| 4 (Med) | Unpair/revocation, cert rotation, hard-fail on cert change | **Unchanged; easier** — rotation in-band per (a)10. |
| 5 (Med) | KDE Connect port/service coexistence | **Resolved by construction.** Closed. |
| 6 (Med) | Sleep/wake end-to-end | **Unchanged.** BLE advertisement now fully yours to design against the CDM filter. |
| 7 (Med) | Photo deletion reconciliation, generation resets | **Unchanged.** |
| 8 (Med) | Clipboard concealed/transient types | **Unchanged.** |
| 9 (Med) | Auto-update, diagnostics, telemetry posture | **Escalates to High.** GitHub-only means the update channel *is* product infrastructure — see (e). Sparkle is MIT, survives the no-copyleft rule; implies a full dependency-license audit (see (d)). |
| 10 (Med) | SMS/MMS cache semantics | **Unchanged.** |
| 11 (Med) | Trim distribution; trim interop CI | **Superseded.** Distribution: adopted, further than recommended (proprietary can't use F-Droid anyway). Interop CI: **deleted** — replaced by the conformance rig in (c). |
| 12 (Low) | Roll-up | **Mixed.** Dedup/TLS role → promoted into protocol spec. Shared fixtures → absorbed by shared `.proto` + conformance corpus. QR → primary pairing. Resume-as-extension → moot. Clean-room rule → **escalates sharply** (d). KonnectMac coordination → **dead**; strike open question #2. Trusted-networks toggle, "degraded" definition → unchanged Low. |

Also newly void/needing rewrite in the spec: §1 interop framing, §2 goal 4, §5.2 entirely, §5.5 interop suite, §7 licensing, §8 M1 success criterion, §9 questions 2–3.

---

## (c) M1 validation without an external reference peer

The pivot's biggest engineering-risk transfer. Replace the stock-KDE-Connect success criterion with a **three-layer conformance strategy**, treated as M1 scope:

1. **Single source of truth for the wire format.** One repo/directory containing the `.proto` schemas *and* a prose protocol spec (state machines for discovery, pairing, session, transfer; error semantics; version rules). Both apps generate codecs from it.
2. **Shared golden-fixture conformance corpus, consumed by both test suites.** Binary packet fixtures + expected decoded forms + *invalid* fixtures with required error behavior. Fixtures authored against the spec, **not exported from one implementation** — otherwise Kotlin's bugs become Swift's test expectations.
3. **Cross-platform integration rig as the M1 success criterion.** CI runs the actual Kotlin transport/session stack (JVM, no emulator — `core:*` is platform-free) against the actual Swift stack (macOS runner) over localhost: discover → pair (QR and SAS paths) → reconnect after kill → capabilities → ping/battery → one resumable payload transfer with mid-transfer kill. **New M1 success criterion: rig green in CI, plus one manual real-device pairing on real Wi-Fi.** Include pre-auth packet fuzzing.
4. **Spec-first discipline:** any behavior not derivable from the written spec found during implementation must be written *into* the spec before the code merges. The spec, not either codebase, is the protocol.

Honest cost: roughly 1–2 engineer-weeks that the stock-KDE-Connect criterion previously gave for free. Budget it explicitly in M1.

---

## (d) Legal and commercial hygiene

1. **Clean-room rule (now materially important).** Recommended standing rule: *No contributor writing Tandem protocol/transport/plugin code may read KDE Connect, Valent, or GSConnect source code. Permitted references: the Valent protocol documentation (verify its doc license), published blog posts/talks, and packet captures of KDE Connect traffic on your own devices. Any contributor who has substantially read GPL source in this domain writes design notes/spec text only; someone else implements from the spec.* Record the rule and reference whitelist in CONTRIBUTING — diligence material in any future acquisition/audit. Studying architecture as prior art is fine (copyright protects expression, not ideas); the wire-format divergence is itself evidence of independent creation.
2. **Full dependency license audit becomes a v1 gate.** Automated license scanner in CI with an allowlist (MIT/BSD/Apache-2.0; **flag LGPL for explicit decision**). Sparkle (MIT) passes; check every transitive Android dependency.
3. **Trademark distance.** Never use "KDE Connect" in product naming or marketing beyond factual nominative reference. The name-check open question now needs a *commercial* trademark search.
4. **Licensing/entitlement infrastructure is a new, unspecified subsystem.** License keys or account-based entitlement, activation UX, refund story, trial mode. Prefer a signed offline license file with occasional optional validation — do *not* make a "no cloud account" privacy product phone home aggressively. **The largest genuinely new scope from the pivot; appears nowhere in the spec.** Needs its own section, landing M1–M2 (at minimum a stub honoring license files) — retrofitting entitlement into a shipped free binary creates a grandfathering mess.
5. **Paid upgrades × protocol versioning.** If the business model includes paid major versions, the version-window policy is also a *pricing* policy. Decide the posture now; it shapes capability-negotiation design. Free today, expensive after v1 ships.
6. **Privacy/commercial posture:** the telemetry decision hardens into a marketable commitment ("local-only, no telemetry" or "opt-in diagnostics"). Write it down; it is a selling point and a constraint on update/licensing plumbing.

---

## (e) Viability of GitHub-only distribution for paying customers

**Mac side — viable, with two must-ships:**
- **Sparkle auto-update in v1, not M2–M3.** With paying customers and no App Store, manual re-download is not acceptable for security fixes to a network-listening app. Signed appcast, EdDSA-signed updates, staged rollout. Also the protocol-migration delivery vehicle.
- Notarization + hardened runtime; Gatekeeper-first-launch note in onboarding.

**Android side — viable only for an early-adopter market, and only with the following in v1:**
- **An in-app update mechanism.** Sideloaded APKs don't self-update. Minimum: update check against GitHub releases + download + hand-off to the package installer. Without this, version-window enforcement will strand customers on stale phone builds while their Mac auto-updates — the worst skew case, manufactured by the distribution asymmetry. Must be stated in the spec.
- **A first-run guided flow for sideload friction**, core UX not documentation: unknown-sources enable, then the Android 13+ Restricted Settings unlock for the notification listener, with in-app detection of whether the listener is bound and a deep-linked walkthrough, per Android version (13 vs 14+ flows differ). If it's a support ticket instead of a wizard, support cost eats margin.
- **Signing hygiene:** stable APK signing key, fingerprint documented publicly.
- **Candid note:** sideload-only meaningfully limits the paying audience (no Play discovery, install friction, managed devices may block sideloading), and Google tightens sideload UX yearly. Fine for v1 willingness-to-pay validation; revisit Play (`play` flavor, SMS-less) by M4 — keep the flavor mechanism in the design even though one flavor ships in v1.

---

## Revised prioritized recommendations (supersedes the original list where noted)

1. **(High)** Write the Tandem protocol spec as a first-class artifact: protobuf schemas + prose state machines, own service type (`_tandem._tcp`, IANA-registered) and port strategy, version-window policy, capability flags, dedup and TLS-role rules, cert rotation. Replaces spec §5.2 wholesale.
2. **(High)** Add the licensing/entitlement subsystem to the spec (offline-friendly signed license, activation UX, trial posture); slot into M1–M2. *(New — largest new scope from the pivot.)*
3. **(High)** Replace the M1 success criterion with the cross-platform conformance rig of (c); budget 1–2 weeks.
4. **(High)** `core:session`/`TandemSession` layer — unchanged from original #2.
5. **(High)** Data-at-rest section — unchanged from original #3, raised commercial weight.
6. **(High)** Update channels in v1 on **both** platforms: Sparkle on Mac, in-app GitHub-release updater on Android; stable signing key, published fingerprint.
7. **(Med)** Clean-room rule + reference whitelist in CONTRIBUTING; automated dependency-license scan in CI with copyleft blocklist; commercial trademark search for the name.
8. **(Med)** QR-primary pairing spec (endpoint + fingerprint + one-time token), SAS fallback; no code-less pairing mode ever.
9. **(Med)** Unpair/revocation/rotation — unchanged.
10. **(Med)** Sleep/wake end-to-end — unchanged.
11. **(Med)** Restricted-Settings guided unlock as a tested, versioned wizard step; sideload friction treated as core UX.
12. **(Med)** Photo deletion reconciliation and generation resets, clipboard concealed types, SMS/MMS cache semantics — all unchanged.
13. **(Low)** Define "degraded" state; trusted-network pause toggle; minimize pre-auth identity disclosure; strike the KonnectMac open question and rewrite spec §§1–2, 5.5, 7, 9 for the new posture; keep the flavor mechanism dormant for a later Play return.

**Revised verdict: still approve-with-changes.** The pivot removes an entire class of external-compatibility risk and is the right structure for a commercial product, but it converts free external validation into work you must now do yourself (conformance rig), adds one genuinely new subsystem the spec doesn't mention (licensing/entitlement), and makes the dual-platform update channel a v1 hard requirement rather than a fast-follow. None of that is a reason not to proceed — it is a reason not to start M1 until items 1–3 above are in the spec.
