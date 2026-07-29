# Manual test: pair your real Android phone with your real Mac over Wi-Fi

This guide walks you (a human, with two physical devices) through pairing the **Compote macOS app**
with the **Compote Android app** over the same Wi-Fi network, using the real mDNS discovery path
(`_compote._tcp`). It is the real-hardware complement to the automated Task-3 proof, which pairs an
Android emulator against a headless Mac listener over an `adb reverse` bridge (emulators can't pass
mDNS multicast, so the over-the-air discovery half needs real devices).

**What a successful run proves:** real mutual TLS 1.3 between the two devices, a real two-sided SAS
(the 6-digit code is derived independently on each device from both certificates — it is not sent over
the wire), and a Trust-On-First-Use pin persisted on **both** sides so future launches reconnect
silently.

---

## 0. Prerequisites

- A Mac and an Android phone (Android 8.0 / API 26 or newer) **on the same Wi-Fi network**.
- No VPN active on either device (see Troubleshooting).
- A "normal" home/personal Wi-Fi — many guest, hotel, and corporate networks block device-to-device
  traffic (AP/client isolation), which stops discovery. See Troubleshooting for the add-by-address
  fallback if you're stuck on such a network.

You do **not** need any account, internet connection, or cloud service. Everything stays on the LAN.

---

## 1. Build & install the Mac app

The v1 distribution is a signed/notarized DMG from GitHub releases; for a local test you can just run
it from Xcode:

1. Open `macos/Compote/Compote.xcodeproj` in Xcode.
2. Select the **Compote** scheme and your Mac as the run destination.
3. **Run** (⌘R). The onboarding window opens at "Welcome to Compote".

> The Mac now advertises `_compote._tcp` and listens for inbound TLS connections using a **persistent
> identity** (a P-256 key + self-signed cert stored in the Keychain, or a sandbox-container file when
> the Keychain isn't available under ad-hoc signing). The certificate is byte-identical across
> launches, so a paired phone keeps trusting this Mac after you quit and reopen it.

## 2. Build & install the phone APK

The v1 distribution is a sideloaded APK from GitHub releases; for a local test:

```bash
cd android
./gradlew :app:assembleDebug
"$HOME/Library/Android/sdk/platform-tools/adb" install -r app/build/outputs/apk/debug/app-debug.apk
```

(or build/run from Android Studio). Launch **Compote** on the phone — it opens at "Connect your Mac."

> The phone also uses a **persistent identity** (an Android-Keystore-sealed key + cert) and pins into a
> persistent on-disk trust store, so the pairing survives reinstalling nothing and relaunching.

---

## 3. Permissions to grant

**On the Mac — Local Network (required):**
- During onboarding the Mac reaches an "Allow local-network access" step and macOS shows:
  *"Compote" would like to find and connect to devices on your local network.* — **choose Allow.**
  This is what lets the phone and Mac see each other over Bonjour/mDNS.
- If you dismissed it or it's off later: **System Settings ▸ Privacy & Security ▸ Local Network**, and
  turn **Compote** on. (The app shows an inline "Local Network access is off" banner with an *Open
  Settings* button when it detects the denial.)

**On the phone — nothing is required to start pairing.**
- The app requests no runtime permission to discover and pair over the code path. (Local network
  discovery uses `NsdManager` + a Wi-Fi multicast lock, which need no user grant.)
- **Camera** is only requested if you use the QR scanner (see the note in §6). Denying it is never a
  wall — the app falls back to the code path.
- **Notifications** are offered later, after pairing, in the permission hub — not needed for this test.

---

## 4. Pair (the code / SAS path — the one that's wired end-to-end)

1. **On the Mac**, finish onboarding until it shows **"Scan this with your phone"** (the *Show the
   code* screen). Leave it open. Below the QR it also shows this Mac's **name and address** — note the
   address; you'll only need it for the add-by-address fallback.
2. **On the phone**, from "Connect your Mac." tap **"Enter code instead."** The phone starts looking
   for your Mac (**"Looking for your Mac…"**).
3. Within a few seconds your Mac should appear as a tappable row (**"on this network"**). **Tap it.**
4. The phone shows a **6-digit code** and asks **"Does this match the code on your Mac?"** Do **not**
   confirm yet — first look at the Mac.
5. **On the phone, tap "Codes match — Confirm"** *(the phone confirms first — this is by design).*
6. **Now the Mac** shows **"Your phone confirmed. Do these codes match?"** with the **same 6-digit
   code**. Check that the two codes are identical, then **click "Codes match — Confirm"** on the Mac.

### Expected result

- The **same** 6-digit code appears on both screens.
- The phone lands on **"Paired"** (with the Blend Seam accent) and the Mac lands on **"You're paired
  with your phone."**
- Quit and relaunch either app: they **reconnect automatically** with no code — the pin persisted on
  both sides.

If the codes are **not** identical, **reject** on either side. A mismatch means you're pairing with the
wrong device, or (rarely) someone else is on your network — stop and retry somewhere you trust. No pin
is written on a reject.

---

## 5. Troubleshooting

If the phone doesn't see the Mac within ~10-15 seconds, it surfaces **"Can't see your Mac?"** — tap it
for the on-device troubleshooter (the connection doctor). Work down the rungs:

1. **Same Wi-Fi network.** The phone shows the subnet it's on (e.g. `192.168.1.x`). Make sure the Mac
   is on the **same** Wi-Fi SSID and subnet — not Ethernet on another subnet, not a 5 GHz vs 2.4 GHz
   band that's isolated, not a different AP.
2. **A VPN is active.** VPNs almost always hide local devices. **Turn the VPN off on both devices** and
   retry. (The phone auto-detects an active VPN and calls it out; on the Mac, disable any VPN/firewall
   that blocks local traffic.)
3. **Guest / public Wi-Fi (AP or client isolation).** Guest networks, hotels, and many offices stop
   devices from seeing each other. Use a home/personal network, or use the add-by-address fallback
   below.
4. **Add by address (always-available fallback).** On the Mac's *Show the code* screen, read the
   **address** it displays (e.g. `192.168.1.42:57621`). On the phone's troubleshooter, under **"Still
   stuck? Add by address,"** type that `IP:port` and tap **Connect**. This dials the Mac directly over
   TLS and drops you straight into the same 6-digit code confirmation as §4 (steps 4-6). This bypasses
   discovery entirely, so it works even when mDNS is blocked.

On the Mac, **"Phone not connecting?"** opens the connection doctor with the Mac-side view (it confirms
the app is advertising `_compote._tcp`, etc.).

---

## 6. Current limits & notes (as of this sub-project)

- **Persistent identity — fixed.** Both apps now keep a stable identity across launches, so pairing
  survives quitting/reopening either app. (Earlier builds minted a fresh cert every launch, which
  showed up as a false "this device's identity has changed" on reconnect. That's resolved.)
- **Use the code (SAS) path, not the QR scan, for now.** The Mac displays a QR (and the phone has a
  working QR scanner), but the **QR-token auto-pair responder mode on the Mac is a deferred
  follow-up** — the Mac's inbound path currently runs in **SAS mode**. Scanning the QR against the
  current Mac app will not complete the pair; discover-and-tap (or add-by-address) + the 6-digit code
  is the path that's wired end-to-end. When QR-token responder mode lands, scanning the QR will
  auto-pair with no code compare.
- **Device name is generic for now.** The phone refers to the Mac as **"your Mac"** (and the Mac to the
  phone as **"your phone"**); a friendly, user-set device name is a later nicety. If you use
  add-by-address, the phone labels the peer with the address you typed.
- **The phone confirms first, then the Mac.** This ordering is intentional (the initiator commits
  before the responder can derive the code), so the Mac's Confirm button stays disabled — showing
  "Confirm on your phone first" — until the phone has confirmed.
- **FileVault (Mac, informational).** After pairing, the Mac may suggest turning on FileVault so cached
  data is encrypted at rest. It's informational and never blocks pairing.
