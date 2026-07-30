package app.compote.pairing

import android.provider.Settings
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Android-free pieces of the USB-tethering transport: interface classification (is a USB tether
 * up, and what's the phone's IP on it), the honest "Connect over USB" affordance copy/routing, and the
 * deep-link target constants. Kept pure so they run on the JVM without an emulator (an emulator has no
 * USB-tether link, so real detection is exercised on hardware — proven here by construction).
 */
class UsbTetherTest {
    private fun ifs(vararg pairs: Pair<String, List<String>>): List<NetIf> =
        pairs.map { (name, ips) -> NetIf(name, ips) }

    // ---- Subnet membership --------------------------------------------------------------------

    @Test fun tetherSubnetMatchesTheAndroidTetherRange() {
        assertTrue(isTetherSubnet("192.168.42.1"))
        assertTrue(isTetherSubnet(USB_TETHER_GATEWAY_IP))
        assertFalse(isTetherSubnet("192.168.1.42")) // ordinary Wi-Fi /24 — not the tether range
        assertFalse(isTetherSubnet("10.0.2.16")) // emulator NAT
    }

    // ---- Detection ----------------------------------------------------------------------------

    @Test fun detectsUsbTetherFromTheGatewayAddress() {
        val state = detectUsbTether(
            ifs(
                "wlan0" to listOf("192.168.1.42"),
                "rndis0" to listOf(USB_TETHER_GATEWAY_IP),
            ),
        )
        assertEquals(UsbTetherState.Active(USB_TETHER_GATEWAY_IP), state)
    }

    @Test fun detectsUsbTetherByAddressEvenWhenTheInterfaceNameIsOemVaried() {
        // Definitive signal is the 192.168.42.x address, not the (vendor-varying) interface name.
        val state = detectUsbTether(ifs("ncm0" to listOf("192.168.42.129")))
        assertEquals(UsbTetherState.Active("192.168.42.129"), state)
    }

    @Test fun prefersTheGatewayIpWhenSeveralTetherAddressesExist() {
        val state = detectUsbTether(ifs("rndis0" to listOf("192.168.42.5", USB_TETHER_GATEWAY_IP)))
        assertEquals(UsbTetherState.Active(USB_TETHER_GATEWAY_IP), state)
    }

    @Test fun wifiOnlyIsNotTethered() {
        val state = detectUsbTether(
            ifs("wlan0" to listOf("192.168.1.42"), "lo" to listOf("127.0.0.1")),
        )
        assertEquals(UsbTetherState.Inactive, state)
    }

    @Test fun tetherIpReportsThePhoneAddressWhenUpAndNullOtherwise() {
        assertEquals(USB_TETHER_GATEWAY_IP, tetherIp(ifs("rndis0" to listOf(USB_TETHER_GATEWAY_IP))))
        assertNull(tetherIp(ifs("wlan0" to listOf("192.168.1.42"))))
    }

    @Test fun usbInterfaceNameHintIsBestEffortSecondarySignal() {
        assertTrue(hasUsbInterfaceName(ifs("rndis0" to emptyList())))
        assertTrue(hasUsbInterfaceName(ifs("usb0" to emptyList())))
        assertFalse(hasUsbInterfaceName(ifs("wlan0" to emptyList())))
    }

    // ---- Affordance (honest copy + routing) ---------------------------------------------------

    @Test fun inactiveAffordanceDeepLinksAndIsHonestAboutTheLimitation() {
        val a = usbAffordance(UsbTetherState.Inactive)
        assertTrue(a.deepLinkToSettings)
        assertEquals("Open USB tethering settings", a.actionLabel)
        // Honesty: the copy must state Android can't enable tethering for the user.
        assertTrue(a.body.contains("can't switch it on", ignoreCase = true))
        assertTrue(a.body.contains("Wi-Fi"))
    }

    @Test fun activeAffordanceIsInformationalWithNoDeepLink() {
        val a = usbAffordance(UsbTetherState.Active(USB_TETHER_GATEWAY_IP))
        assertFalse(a.deepLinkToSettings)
        assertNull(a.actionLabel)
    }

    // ---- Deep-link target (well-formed) -------------------------------------------------------

    @Test fun deepLinkTargetsTheAospTetherSettingsComponent() {
        assertEquals("com.android.settings", TETHER_SETTINGS_PACKAGE)
        assertEquals("com.android.settings.TetherSettings", TETHER_SETTINGS_CLASS)
    }

    @Test fun fallbackActionEqualsTheWirelessSettingsAction() {
        // The fallback string must match the platform constant exactly (a typo would silently no-op).
        assertEquals(Settings.ACTION_WIRELESS_SETTINGS, TETHER_SETTINGS_FALLBACK_ACTION)
    }
}
