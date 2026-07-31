package app.compote.session

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure (off-device) coverage of the foreground-service START/STOP decision seam and the notification
 * content line — the load-bearing policy that decides when [CompoteConnectionService] keeps the process
 * alive, verifiable without Robolectric.
 */
class ConnectionServiceControllerTest {

    @Test
    fun runsWhileConnectedOrConnectingForARealSession() {
        assertTrue(ConnectionServiceController.shouldRun(ConnectionState.CONNECTED, realSession = true))
        // CONNECTING (a reconnect in flight) also keeps the service up so a transient drop→reconnect
        // never demotes the process mid-reconnect.
        assertTrue(ConnectionServiceController.shouldRun(ConnectionState.CONNECTING, realSession = true))
    }

    @Test
    fun stopsWhenNoLiveSession() {
        for (state in listOf(
            ConnectionState.PAIRED_OFFLINE,
            ConnectionState.OFFLINE,
            ConnectionState.DISCOVERED,
            ConnectionState.PAIRING,
            ConnectionState.DEGRADED,
        )) {
            assertFalse(
                "no session-keepalive expected in $state",
                ConnectionServiceController.shouldRun(state, realSession = true),
            )
        }
    }

    @Test
    fun neverRunsForTheDebugLoopbackCosmeticConnected() {
        // The DEBUG loopback pair shows CONNECTED cosmetically but has no live peer/socket — the process
        // must NOT be pinned up for it.
        assertFalse(ConnectionServiceController.shouldRun(ConnectionState.CONNECTED, realSession = false))
        assertFalse(ConnectionServiceController.shouldRun(ConnectionState.CONNECTING, realSession = false))
    }

    @Test
    fun notificationContentNamesThePeer() {
        assertEquals("Compote is connected to Rey's Mac", ConnectionNotification.contentText("Rey's Mac"))
    }

    @Test
    fun notificationContentFallsBackWhenNameBlank() {
        assertEquals("Compote is connected to your Mac", ConnectionNotification.contentText(null))
        assertEquals("Compote is connected to your Mac", ConnectionNotification.contentText("   "))
    }
}
