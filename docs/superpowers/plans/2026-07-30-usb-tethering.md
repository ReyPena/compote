# Plan: USB-tethering connectivity (Wi-Fi + USB = the connectivity MVP)

**Branch:** `feat/usb` (off `main`). Completes the connectivity MVP (Wi-Fi already works; add USB).
**Why (user):** "focus on usb and wifi first and have that as mvp." A wired path that works with no Wi-Fi / captive
/ hostile networks, and is faster + more reliable for big file/photo transfers.

## Reality / mechanism (document it honestly)
When the user enables **USB tethering** on the phone (Settings → Hotspot & tethering → USB tethering), Android
brings up an RNDIS/NCM USB network interface. On macOS this appears as a USB Ethernet interface; the phone is the
DHCP server/gateway on a private subnet (typically `192.168.42.0/24`, phone = `192.168.42.129`). Both devices then
have IPs on that link and can open TCP sockets to each other — the SAME pinned-mTLS session/transport Compote
already uses over Wi-Fi. So USB is a **transport/discovery** addition, NOT a new security path: pairing, pinning,
capabilities, plugins all ride unchanged.
Constraints: the user must toggle USB tethering ON (we can DEEP-LINK to the setting + detect the interface, but
can't silently enable it — Android gives apps no API to turn on tethering without system privilege). mDNS/Bonjour
may or may not traverse the RNDIS link; don't rely on it — use a **direct-IP dial to the tether gateway** as the
primary USB discovery, with mDNS as a bonus if it works.

## Task 1 — macOS: detect the USB link + dial the phone (TDD/self-test)
- Detect a USB-Ethernet interface appearing/disappearing (NWPathMonitor / SCNetworkInterface / `getifaddrs` for a
  `192.168.42.0/24` address on an interface that isn't Wi-Fi). Surface it in AppState as a "USB" path.
- When a paired/pinned peer is known and a USB link is up, **dial the tether gateway** (`192.168.42.129:<port>`,
  and/or enumerate the link's gateway) over the existing `TlsEndpoint`/reconnect path — pinned-trust only, no
  re-pair. Prefer USB over Wi-Fi when both are up (or make it a preference; default: prefer USB for throughput).
- Show the active transport (Wi-Fi vs USB) on the Connected screen (a small "over USB" indicator). Reconnect logic
  handles switching links (USB unplugged → fall back to Wi-Fi; both down → paired-offline).
- Self-test: interface-appears → dial gateway; USB preferred; USB drop → Wi-Fi fallback; only pinned peer adopted.

## Task 2 — Android: advertise/listen on the tether interface + a USB affordance (TDD)
- Ensure the listener/responder binds on **all interfaces** (or explicitly the tether interface) so a dial over the
  USB subnet is accepted — the phone is the gateway/server on that link. Confirm the pinned-mTLS listener accepts
  the Mac's USB-side connection exactly like Wi-Fi.
- A **"Connect over USB"** affordance/onboarding hint: detect USB-tethering state where possible; if not tethered,
  deep-link to the tethering setting with a short explanation ("Enable USB tethering to connect without Wi-Fi").
  Detect the tether interface being up (ConnectivityManager `TYPE_ETHERNET`/tether APIs where available; else a
  best-effort interface scan). Honest UI when we can't auto-detect.
- Keep discovery working: NsdManager on Wi-Fi as today; USB relies on the Mac's direct-IP dial to the gateway, so
  the phone side is mostly "accept + advertise its tether IP" (report the tether IP in the connection info if known).
- Tests: listener accepts a connection on the tether subnet; USB-state detection + deep-link intent; no re-pair
  (pinned-only) on the USB path; capabilities/session identical to Wi-Fi.

## Task 3 — architect review + whole-branch review + merge
Oversight: USB is transport-only — pairing/pinning/capabilities/plugins UNCHANGED (no new trust path, no
re-pair, pinned-only adoption on USB); link-switch (Wi-Fi↔USB) doesn't drop the session uncleanly or leak; the
Mac prefers/falls-back correctly; honest UI (can't silently enable tethering); no plaintext/PII; both build +
tests + interop (the existing rig still green — USB is localhost-equivalent so a dedicated rig phase may be
unnecessary; add one only if it proves the interface-selection logic). Merge `--no-ff`. Feed the USB path into
the security-review pass (confirm the listener binding on the tether interface doesn't widen exposure beyond the
pinned peer). **After this merge: connectivity MVP (Wi-Fi + USB) complete → architect SECURITY-REVIEW pass → release-prep → MANUAL TEST PLAN.**

## Out of scope
Bluetooth; remote/relay/overlay (Tailscale-style) — deferred; auto-enabling tethering (no API); Wi-Fi Direct / AWDL.
