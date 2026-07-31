package app.compote.pairing

import app.compote.session.ConnectionState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure list/state mapping for the Known Devices screen (this task). The remembered single-device store
 * is rendered as a LIST (0 or 1 entries) so the UX reads as "known devices" and is future-proof, while
 * persistence stays single-device. These proofs pin the row's live status label + the available actions
 * per connection state (offline → Reconnect, live → Disconnect, Forget always) and the empty state —
 * all Android-free so they run on the JVM without a device, mirroring [RememberedDeviceStoreTest].
 */
class KnownDevicesTest {
    private val remembered = RememberedDevice("mac-1", "Rey's MacBook Pro", 1_000L)

    // ---- Empty state ---------------------------------------------------------------------------

    @Test fun emptyStoreProducesNoRows() {
        assertTrue(knownDeviceRows(null, ConnectionState.PAIRED_OFFLINE).isEmpty())
    }

    // ---- One remembered device → exactly one row -----------------------------------------------

    @Test fun rememberedDeviceProducesOneRowNamedAndIdentified() {
        val rows = knownDeviceRows(remembered, ConnectionState.PAIRED_OFFLINE)
        assertEquals(1, rows.size)
        assertEquals("Rey's MacBook Pro", rows[0].displayName)
        assertEquals("mac-1", rows[0].deviceId)
    }

    @Test fun modelIsShownWhenKnownAndOmittedWhenNot() {
        assertEquals("MacBook Pro", knownDeviceRows(remembered, ConnectionState.CONNECTED, model = "MacBook Pro")[0].model)
        assertNull(knownDeviceRows(remembered, ConnectionState.CONNECTED)[0].model)
    }

    // ---- Live status mapping (same system as the connected screen) -----------------------------

    @Test fun connectedMapsToConnectedGlyphAndLabel() {
        val row = knownDeviceRows(remembered, ConnectionState.CONNECTED)[0]
        assertEquals(StatusKind.CONNECTED, row.statusKind)
        assertEquals("Connected", row.statusLabel)
    }

    @Test fun connectingMapsToReconnecting() {
        val row = knownDeviceRows(remembered, ConnectionState.CONNECTING)[0]
        assertEquals(StatusKind.CONNECTING, row.statusKind)
        assertEquals("Reconnecting", row.statusLabel)
    }

    @Test fun offlineMapsToNamedOfflineLabel() {
        val row = knownDeviceRows(remembered, ConnectionState.PAIRED_OFFLINE)[0]
        assertEquals(StatusKind.OFFLINE, row.statusKind)
        assertEquals("Rey's MacBook Pro · offline", row.statusLabel)
    }

    // ---- Available actions per state -----------------------------------------------------------

    @Test fun offlineOffersReconnectAndForgetButNotDisconnect() {
        val actions = knownDeviceRows(remembered, ConnectionState.PAIRED_OFFLINE)[0].actions
        assertTrue(KnownDeviceAction.RECONNECT in actions)
        assertTrue(KnownDeviceAction.FORGET in actions)
        assertTrue(KnownDeviceAction.DISCONNECT !in actions)
    }

    @Test fun liveOffersDisconnectAndForgetButNotReconnect() {
        val actions = knownDeviceRows(remembered, ConnectionState.CONNECTED)[0].actions
        assertTrue(KnownDeviceAction.DISCONNECT in actions)
        assertTrue(KnownDeviceAction.FORGET in actions)
        assertTrue(KnownDeviceAction.RECONNECT !in actions)
    }

    @Test fun connectingOffersDisconnectNotReconnect() {
        val actions = knownDeviceRows(remembered, ConnectionState.CONNECTING)[0].actions
        assertTrue(KnownDeviceAction.DISCONNECT in actions)
        assertTrue(KnownDeviceAction.RECONNECT !in actions)
    }

    @Test fun forgetIsAlwaysAvailable() {
        for (state in ConnectionState.values()) {
            assertTrue(
                "Forget must be offered in $state",
                KnownDeviceAction.FORGET in knownDeviceRows(remembered, state)[0].actions,
            )
        }
    }
}
