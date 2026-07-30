# Connectivity tiers + connection liveness (research note, 2026-07-29)

## MVP DECISION (user, 2026-07-29): connectivity MVP = **Wi-Fi + USB only**
Ship Tier 0 (same-LAN Wi-Fi, mDNS + direct TLS) and **Tier 1 USB tethering** as the MVP connectivity
surface. **Defer** Bluetooth/BLE (Tier 2) and all truly-remote / cross-network options (Tier 3: relay,
NAT traversal, overlay VPN) as post-MVP roadmap. Phone-hotspot is a documented fallback, not a built
feature. Rationale: covers "same Wi-Fi" + "same place, no shared Wi-Fi" with zero cloud/account and no
new trust surface (the pinned-TLS transport rides both unchanged).

**USB-tethering MVP scope:** when the phone is USB-tethered, phone+Mac share a direct link (Android's
tether subnet is 192.168.42.0/24, phone gateway 192.168.42.129, Mac gets an RNDIS/ECM interface). Work
needed: advertise/browse `_compote._tcp` over the tether interface (or, as a reliable fallback, a
"connect over USB" affordance that dials the known tether gateway) — pairing + session code unchanged.
Sequenced AFTER the in-flight pairing fixes + the connection-liveness watcher.

---


Two user asks: (1) a **connection watcher** so both apps reset state when the link drops; (2) how to
connect **when the phone and Mac aren't on the same Wi-Fi** (user suggested the phone open a network
for the Mac to join).

## Key enabling fact
Compote's trust is **pinned self-signed cert + mutual TLS**, which is **transport-agnostic** — it works
over *any* bidirectional IP link (LAN, USB tether, hotspot, VPN overlay, relayed socket). So adding new
ways to connect is mostly a **discovery/reachability** problem, not a security redesign. The pairing +
session code stays the same; only "how do they find + reach each other" changes.

## (1) Connection liveness watcher — DO (near-term, after the handshake fix)
Today pairing completes but nothing monitors the live link, so a phone leaving Wi-Fi leaves the Mac
showing stale "connected". Fix on BOTH sides:
- Hold the paired session's connection open (or a lightweight keepalive/heartbeat) and observe it:
  macOS `NWConnection.stateUpdateHandler` (`.failed`/`.cancelled`) + periodic ping; Android watch the
  socket / a heartbeat on the session.
- On drop → transition `ConnectionState` to **paired-offline** (not "connected"), update the menu-bar
  indicator + phone UI immediately; on reappearance → auto-reconnect (rediscover/redial, pinned cert →
  silent TOFU reconnect, no re-pair).
- Ties into the existing state machine (`discovered→pairing→paired-offline→connecting→connected→
  degraded→offline`) and the menu-bar indicator. This is the tracked "session-liveness" follow-up.

## (2) Cross-network connectivity — tiers (research-backed)
**Platform reality (researched):** there is **no native cross-platform direct-radio P2P between Android
and macOS.** Apple's AWDL (what `Network.framework` `includePeerToPeer` uses) is **proprietary/Apple-only**;
Wi-Fi Aware (NAN) is the open equivalent but **macOS doesn't expose it** (Android does). Wi-Fi Direct is
Android-side only. So "phone and Mac talk directly over the air with no AP" is **not** available to us the
way AirDrop/AWDL is within Apple's ecosystem. That shapes the options:

- **Tier 0 — same LAN (shipping):** mDNS `_compote._tcp` + direct mutual-TLS. Done.
- **Tier 1 — together, no shared Wi-Fi (near-term, cheap, offline, no cloud):** give them a *shared IP
  link* the existing transport rides unchanged:
  - **USB tethering (recommended):** phone plugged into Mac → RNDIS/tether interface → direct IP.
    Most robust, no radio/AP juggling, no internet tradeoff. Great "same desk, hostile/again no Wi-Fi".
  - **Phone Wi-Fi hotspot (the user's idea):** phone becomes the AP, Mac joins → shared L2 → direct
    connection. Works, and validated by the transport-agnostic point above. Tradeoffs: the Mac's
    internet then routes via the phone (or the Mac needs Ethernet), and the user must switch Wi-Fi
    networks manually. Good wireless fallback; a bit more friction than USB.
  - Both need only: discovery over the tether/hotspot interface (or the existing **manual add-by-IP**),
    plus UX that guides the switch. No security or protocol change.
- **Tier 2 — presence/low-bandwidth (mid-term):** **Bluetooth/BLE** is genuinely cross-platform and
  offline — good for presence/wake and a low-bandwidth control channel (clipboard, notifications,
  battery), poor for files/photos. Aligns with the spec's CDM/BLE reconnect note.
- **Tier 3 — truly remote, different networks / phone on cellular (later, product decision):** needs
  either
  - **NAT traversal** (ICE/STUN hole-punch + **TURN relay** fallback, à la WebRTC / Tailscale DERP), or
  - an **overlay VPN** (WireGuard-based mesh; KDE Connect's documented remote path is literally "install
    Tailscale/ZeroTier and use the virtual-LAN IP"), or
  - a **hosted cloud relay** (Pushbullet-style) — simplest UX, but full cloud.
  All three require infrastructure + an identity/account and change the current **"local-first, no cloud,
  no account"** positioning. The pinned-cert TLS means a relay only ever sees ciphertext (E2E preserved),
  which is the right way to do it — but this is a deliberate roadmap + cost + privacy-messaging decision,
  likely a **paid-tier** feature. Cheapest first step: officially support **"bring your own overlay"**
  (document Tailscale/ZeroTier + manual-IP), like KDE Connect, before building our own relay.

## Recommendation
- Now: build the **liveness watcher** (1) after the handshake fix.
- Next cheap win for "not same Wi-Fi": **USB tethering** + polish the **manual add-by-IP** path (and
  document the phone-hotspot option). Zero new trust surface — the transport already rides any IP link.
- Defer Tier 3 (remote) as an explicit product decision; if/when we do it, prefer NAT-traversal-with-
  relay-fallback where the relay is **E2E-blind** (pinned TLS), or "bring your own Tailscale" as the
  interim, to protect the no-cloud stance.

Sources: Apple Developer Forums / AWDL research (AWDL is Apple-proprietary; `includePeerToPeer`),
Android Wi-Fi Aware (source.android.com), Tailscale NAT-traversal writeups, KDE-Connect-over-Tailscale.
