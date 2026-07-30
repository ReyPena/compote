package app.compote.pairing

import android.content.Intent
import java.net.Inet4Address
import java.net.NetworkInterface

/**
 * USB-tethering transport support (see docs/superpowers/plans/2026-07-30-usb-tethering.md).
 *
 * When the user turns on **USB tethering** (Settings → Hotspot & tethering → USB tethering) Android
 * brings up an RNDIS/NCM USB network interface and becomes the DHCP server/gateway on the private
 * `192.168.42.0/24` link (the phone is `192.168.42.129`). Both devices then have IPs on that link, so
 * the Mac can open a TCP socket to the phone and run the SAME pinned-mTLS session Compote already uses
 * over Wi-Fi. USB is therefore a TRANSPORT/DISCOVERY addition, never a new trust path.
 *
 * This file is deliberately split: the classification/copy/deep-link *logic* is pure (unit-testable on
 * the JVM with no device — mirrors [peerDisplayName] / [isNumericIp]); only [scanInterfaces] and the
 * `Intent` builders touch Android and are exercised on-device.
 *
 * Honesty constraint (§ plan): Android gives apps NO API to enable tethering, so we can only DETECT it
 * and DEEP-LINK to the setting — never toggle it silently.
 */

/** The private /24 Android hands out when USB tethering is on; the phone is the gateway at `.129`. */
const val USB_TETHER_SUBNET_PREFIX: String = "192.168.42."

/** The phone's own address on the USB-tether link — the gateway the Mac dials. */
const val USB_TETHER_GATEWAY_IP: String = "192.168.42.129"

/** Deep-link target: the AOSP USB/tethering settings component (pure constants; [tetherSettingsIntent]
 *  wraps them). Kept as bare strings so the deep-link target is assertable in a JVM unit test. */
const val TETHER_SETTINGS_PACKAGE: String = "com.android.settings"
const val TETHER_SETTINGS_CLASS: String = "com.android.settings.TetherSettings"

/** Fallback action when the direct [TETHER_SETTINGS_CLASS] component is missing (OEM-varying); equals
 *  `android.provider.Settings.ACTION_WIRELESS_SETTINGS`. */
const val TETHER_SETTINGS_FALLBACK_ACTION: String = "android.settings.WIRELESS_SETTINGS"

/** interface-name hints that a link is a USB/RNDIS/NCM tether (best-effort; vendor-varying). */
private val USB_IF_NAME_HINTS = listOf("rndis", "usb", "ncm")

/** One network interface reduced to (name, its IPv4 literals) — the pure input to [detectUsbTether]. */
data class NetIf(val name: String, val ipv4: List<String>)

/** Whether a USB-tether link is up, and if so the phone's address on it. */
sealed interface UsbTetherState {
    /** A USB-tether link is up; [phoneIp] is the phone's address on it (the gateway, typically `.129`). */
    data class Active(val phoneIp: String) : UsbTetherState

    /** No USB-tether link detected. */
    data object Inactive : UsbTetherState
}

/** True iff [ip] is inside the USB-tether /24 (`192.168.42.0/24`). Pure. */
fun isTetherSubnet(ip: String): Boolean = ip.startsWith(USB_TETHER_SUBNET_PREFIX)

/** True iff any interface *name* looks like a USB tether link (secondary, best-effort hint). Pure. */
fun hasUsbInterfaceName(interfaces: List<NetIf>): Boolean =
    interfaces.any { i -> USB_IF_NAME_HINTS.any { i.name.lowercase().startsWith(it) } }

/**
 * Classifies a scan of the phone's interfaces into a USB-tether state. Active iff ANY interface holds a
 * `192.168.42.x` address — that /24 is the definitive signal (Android's fixed tether subnet), so we do
 * not depend on OEM-varying interface names. When several tether-subnet addresses exist the gateway
 * `.129` is preferred. Pure so it is unit-testable without a device (an emulator has no USB link).
 */
fun detectUsbTether(interfaces: List<NetIf>): UsbTetherState {
    val tetherIps = interfaces.flatMap { it.ipv4 }.filter { isTetherSubnet(it) }
    if (tetherIps.isEmpty()) return UsbTetherState.Inactive
    val phoneIp = tetherIps.firstOrNull { it == USB_TETHER_GATEWAY_IP } ?: tetherIps.first()
    return UsbTetherState.Active(phoneIp)
}

/** The phone's tether IP if a USB tether is up, else null — for reporting reachability to the Mac. */
fun tetherIp(interfaces: List<NetIf>): String? =
    (detectUsbTether(interfaces) as? UsbTetherState.Active)?.phoneIp

/** The honest, user-facing "Connect over USB" affordance — pure so its copy + routing are unit-testable. */
data class UsbAffordance(
    val title: String,
    val body: String,
    /** Label for the deep-link button, or null when the affordance is purely informational. */
    val actionLabel: String?,
    /** Whether tapping the action should deep-link to the OS USB-tethering setting. */
    val deepLinkToSettings: Boolean,
)

/**
 * Maps a detected [UsbTetherState] to the affordance copy. Inactive → an honest CTA that deep-links to
 * the setting and states plainly that Android can't toggle it for us; Active → an informational note
 * that the Mac may now connect over the cable (no deep-link). Pure.
 */
fun usbAffordance(state: UsbTetherState): UsbAffordance = when (state) {
    is UsbTetherState.Active -> UsbAffordance(
        title = "USB tethering is on",
        body = "Your Mac can connect over the USB cable now — no Wi-Fi needed. Connect to this phone " +
            "from the Mac.",
        actionLabel = null,
        deepLinkToSettings = false,
    )
    UsbTetherState.Inactive -> UsbAffordance(
        title = "Connect over USB",
        body = "Enable USB tethering to connect without Wi-Fi. Android can't switch it on for you — " +
            "open Settings and turn on “USB tethering”.",
        actionLabel = "Open USB tethering settings",
        deepLinkToSettings = true,
    )
}

// ---- Android surface (not unit-tested; exercised on-device) -----------------------------------------

/** Scans the phone's live interfaces into the pure [NetIf] shape [detectUsbTether] consumes. */
fun scanInterfaces(): List<NetIf> =
    runCatching {
        NetworkInterface.getNetworkInterfaces()?.asSequence()?.map { ni ->
            NetIf(
                name = ni.name ?: "",
                ipv4 = ni.inetAddresses.asSequence()
                    .filterIsInstance<Inet4Address>()
                    .mapNotNull { it.hostAddress }
                    .toList(),
            )
        }?.toList().orEmpty()
    }.getOrDefault(emptyList())

/**
 * Primary deep-link Intent to the OS USB-tethering toggle (the AOSP `TetherSettings` component). We can
 * NOT enable tethering programmatically (no app API), so this only OPENS the setting. Callers should
 * fall back to [tetherSettingsFallbackIntent] on `ActivityNotFoundException`.
 */
fun tetherSettingsIntent(): Intent =
    Intent(Intent.ACTION_MAIN)
        .setClassName(TETHER_SETTINGS_PACKAGE, TETHER_SETTINGS_CLASS)
        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

/** Fallback deep-link when the direct tether-settings component is absent (OEM-varying). */
fun tetherSettingsFallbackIntent(): Intent =
    Intent(TETHER_SETTINGS_FALLBACK_ACTION).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
