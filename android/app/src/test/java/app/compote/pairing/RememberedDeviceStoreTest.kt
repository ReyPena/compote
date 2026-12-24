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
import java.nio.file.Files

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

    /** Task §1: the persisted last-known address (host+port) survives an encode/decode round-trip. */
    @Test fun rememberedDeviceCodecRoundTripsHostAndPort() {
        val d = RememberedDevice("mac-guid-42", "Rey's MacBook Pro", 1_722_000_000_000L, host = "192.168.1.42", port = 51_820)
        val back = decodeRememberedDevice(encodeRememberedDevice(d))!!
        assertEquals(d, back)
        assertEquals("192.168.1.42", back.host)
        assertEquals(51_820, back.port)
    }

    /** Task §1: an OLD three-field line (written before host/port existed) MUST decode, not crash. */
    @Test fun decodesOldHostLessLineWithEmptyAddress() {
        val oldLine = "1722000000000\tmac-guid-42\tRey's MacBook Pro" // exactly the pre-upgrade format
        val back = decodeRememberedDevice(oldLine)!!
        assertEquals("mac-guid-42", back.deviceId)
        assertEquals("Rey's MacBook Pro", back.displayName)
        assertEquals(1_722_000_000_000L, back.lastSeenEpochMs)
        assertEquals("no stored address on an old record", "", back.host)
        assertEquals(0, back.port)
    }

    /** An address round-trips through the FILE store too (not just the codec). */
    @Test fun storePersistsHostAndPort() {
        val s = store()
        val d = RememberedDevice("mac-1", "MacBook Pro", 99L, host = "10.0.0.9", port = 40_404)
        s.save(d)
        assertEquals(d, s.load())
    }

    // ---- Task §2: stored address is updated on a successful connect ----------------------------

    @Test fun rememberedAfterConnectRecordsTheConnectedAddress() {
        val d = rememberedAfterConnect(prior = null, deviceId = "mac-1", name = "Mac", host = "10.0.0.5", port = 5000, nowMs = 7L)
        assertEquals("10.0.0.5", d.host)
        assertEquals(5000, d.port)
        assertEquals(7L, d.lastSeenEpochMs)
    }

    /** Self-heal: connecting at a NEW IP overwrites the stale stored address for the same device. */
    @Test fun rememberedAfterConnectSelfHealsOnIpChange() {
        val prior = RememberedDevice("mac-1", "Mac", 1L, host = "10.0.0.5", port = 5000)
        val updated = rememberedAfterConnect(prior, "mac-1", "Mac", host = "10.0.0.99", port = 5000, nowMs = 2L)
        assertEquals("10.0.0.99", updated.host)
    }

    /** A blank host (e.g. a USB-tether adopt) must PRESERVE the prior Wi-Fi address, not wipe it. */
    @Test fun rememberedAfterConnectPreservesPriorAddressOnBlankHost() {
        val prior = RememberedDevice("mac-1", "Mac", 1L, host = "10.0.0.5", port = 5000)
        val updated = rememberedAfterConnect(prior, "mac-1", "Mac", host = null, port = 0, nowMs = 2L)
        assertEquals("10.0.0.5", updated.host)
        assertEquals(5000, updated.port)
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

    /** A crash while saving must leave the previous record, so the file is replaced, not rewritten. */
    @Test fun saveReplacesTheFileInsteadOfRewritingIt() {
        val dir = tmp.newFolder("atomic")
        val store = RememberedDeviceStore(File(dir, "remembered_device"))
        store.save(remembered)
        val link = Files.createLink(tmp.root.toPath().resolve("old"), File(dir, "remembered_device").toPath())
        val before = link.toFile().readText()

        store.save(remembered.copy(displayName = "Renamed"))

        assertEquals(before, link.toFile().readText())
        assertEquals("Renamed", store.load()!!.displayName)
        assertEquals(listOf("remembered_device"), dir.list()!!.toList())
    }
}
