package app.compote.pairing

import app.compote.session.ConnectionState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/**
 * Steady-state / remembered-device proofs (task §1–3). The launch-routing decision, the offline
 * Reconnect affordance, and the persisted roster are all pure / File-backed so they are exercised on
 * the JVM without a device — mirroring [IdentityStoreTest]'s File + [TemporaryFolder] pattern.
 */
class RememberedDeviceStoreTest {
    @get:Rule val tmp = TemporaryFolder()

    private fun store() = RememberedDeviceStore(File(tmp.newFolder("roster"), "remembered_device"))

    // ---- Launch routing (pure function of REAL paired-state) ----------------------------------

    private val remembered = RememberedDevice("mac-1", "Rey's MacBook Pro", 1_000L)

    @Test fun unpairedLaunchesIntoOnboarding() =
        assertEquals(PairingScreen.WELCOME, launchScreen(null, isPinned = false))

    @Test fun rememberedAndPinnedLaunchesIntoKnownDevice() =
        assertEquals(PairingScreen.KNOWN_DEVICE, launchScreen(remembered, isPinned = true))

    /** Roster present but the trust store has NO matching pin → onboarding (route off real state). */
    @Test fun rememberedWithoutPinOnboards() =
        assertEquals(PairingScreen.WELCOME, launchScreen(remembered, isPinned = false))

    // ---- Roster persistence (display name + deviceId + last-seen) ------------------------------

    @Test fun rememberedDeviceCodecRoundTrips() {
        val d = RememberedDevice("mac-guid-42", "Rey's MacBook Pro", 1_722_000_000_000L)
        assertEquals(d, decodeRememberedDevice(encodeRememberedDevice(d)))
    }

    @Test fun codecRejectsGarbageAndBlanks() {
        assertNull(decodeRememberedDevice(null))
        assertNull(decodeRememberedDevice(""))
        assertNull(decodeRememberedDevice("   "))
        assertNull(decodeRememberedDevice("not-a-record"))
        assertNull(decodeRememberedDevice("notanumber\tmac-1\tName"))
    }

    @Test fun displayNameWithControlCharsIsSanitizedButIdAndTimePreserved() {
        val d = RememberedDevice("mac-1", "Weird\tName\nHere", 7L)
        val back = decodeRememberedDevice(encodeRememberedDevice(d))!!
        assertEquals("mac-1", back.deviceId)
        assertEquals(7L, back.lastSeenEpochMs)
        assertFalse("display name must not carry control chars", back.displayName.any { it == '\t' || it == '\n' })
    }

    @Test fun storeSaveLoadClearRoundTrips() {
        val s = store()
        assertNull("empty store loads null", s.load())
        val d = RememberedDevice("mac-1", "MacBook Pro", 99L)
        s.save(d)
        assertEquals(d, s.load())
        s.clear()
        assertNull("clear must forget the device", s.load())
    }

    // ---- Forget → roster clear → onboarding ----------------------------------------------------

    @Test fun forgetReturnsLaunchToOnboarding() {
        val s = store()
        s.save(RememberedDevice("mac-1", "MacBook Pro", 1L))
        // Forget unpins too, so model the pin as present before Forget and gone after.
        assertEquals(PairingScreen.KNOWN_DEVICE, launchScreen(s.load(), isPinned = true))
        s.clear() // Forget clears the roster …
        assertEquals(PairingScreen.WELCOME, launchScreen(s.load(), isPinned = false)) // … next launch onboards.
    }

    // ---- Offline known-device shows Reconnect --------------------------------------------------

    @Test fun reconnectShownOnlyWhenNotConnected() {
        assertTrue(showReconnect(ConnectionState.PAIRED_OFFLINE))
        assertTrue(showReconnect(ConnectionState.OFFLINE))
        assertFalse(showReconnect(ConnectionState.CONNECTED))
        assertFalse(showReconnect(ConnectionState.CONNECTING))
    }
}
