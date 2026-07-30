package app.compote.pairing

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Android-free pieces of the discovery/dial fixes: the Bonjour TXT name/deviceId parsing and the
 * numeric-IP check that gates whether a QR `.local` endpoint gets resolved before we dial. Kept pure
 * so they run on the JVM without an emulator (NsdManager sees nothing on the NAT'd emulator anyway).
 */
class NsdNamingTest {
    private fun attrs(vararg pairs: Pair<String, String?>): Map<String, ByteArray?> =
        pairs.associate { (k, v) -> k to v?.toByteArray(Charsets.UTF_8) }

    // ---- Display name (TXT `n`) ---------------------------------------------------------------

    @Test fun displayNameReadsTxtN() {
        assertEquals(
            "Rey's MacBook Pro",
            peerDisplayName(attrs("n" to "Rey's MacBook Pro", "did" to "4943331E-DEAD-BEEF")),
        )
    }

    /** The whole point of the fix: a missing `n` must NOT surface the raw GUID as the label. */
    @Test fun displayNameFallsBackToFriendlyDefaultNeverGuid() {
        val name = peerDisplayName(attrs("did" to "4943331E-DEAD-BEEF-0000-000000000000"))
        assertEquals("Mac", name)
        assertFalse(name.contains("4943331E"))
    }

    @Test fun displayNameFallsBackWhenNIsBlank() {
        assertEquals("Mac", peerDisplayName(attrs("n" to "   ")))
        assertEquals("Mac", peerDisplayName(emptyMap()))
    }

    // ---- Pin key (TXT `did`) ------------------------------------------------------------------

    @Test fun deviceIdPrefersTxtDid() {
        assertEquals(
            "4943331E-DEAD-BEEF",
            peerDeviceId(attrs("did" to "4943331E-DEAD-BEEF"), "some-service-instance"),
        )
    }

    @Test fun deviceIdFallsBackToServiceName() {
        assertEquals("some-service-instance", peerDeviceId(emptyMap(), "some-service-instance"))
        assertEquals("some-service-instance", peerDeviceId(attrs("did" to ""), "some-service-instance"))
    }

    // ---- Numeric-IP gate for the QR `.local` resolve ------------------------------------------

    @Test fun ipv4LiteralIsNumeric() {
        assertTrue(isNumericIp("192.168.1.42"))
        assertTrue(isNumericIp("127.0.0.1"))
    }

    @Test fun ipv6LiteralIsNumeric() {
        assertTrue(isNumericIp("fe80::1"))
        assertTrue(isNumericIp("::1"))
        assertTrue(isNumericIp("fe80::1%en0"))
    }

    @Test fun dotLocalIsNotNumericSoItGetsResolved() {
        assertFalse(isNumericIp("Reys-MacBook-Pro.local"))
    }

    @Test fun bareHostnameAndGarbageAreNotNumeric() {
        assertFalse(isNumericIp("mymac"))
        assertFalse(isNumericIp("999.1.1.1"))
        assertFalse(isNumericIp("1.2.3"))
        assertFalse(isNumericIp(""))
    }
}
