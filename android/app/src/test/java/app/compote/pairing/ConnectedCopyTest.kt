package app.compote.pairing

import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Locks the state-aware body copy on the connected / known-device screen (task §2) so a non-technical
 * user understands connecting vs offline vs connected. The status color + glyph carry the locked
 * system (amber reconnecting, gray offline, green connected) via [StatusKind]; this proves the
 * accompanying sentence is distinct and honest per state (never a single generic line).
 */
class ConnectedCopyTest {
    private val peer = "Rey's MacBook Pro"

    @Test fun `connected copy reassures it reconnects automatically`() {
        val copy = connectedBodyCopy(StatusKind.CONNECTED, peer)
        assertTrue(copy.contains(peer))
        assertTrue("connected copy should mention automatic reconnect", copy.contains("automatic"))
    }

    @Test fun `reconnecting copy names the reconnect in progress`() {
        val copy = connectedBodyCopy(StatusKind.CONNECTING, peer)
        assertTrue(copy.contains(peer))
        assertTrue("reconnecting copy should say it's reconnecting", copy.lowercase().contains("reconnect"))
    }

    @Test fun `offline copy is honest and points at the Reconnect action`() {
        val copy = connectedBodyCopy(StatusKind.OFFLINE, peer)
        assertTrue(copy.contains(peer))
        assertTrue("offline copy should say it's offline", copy.lowercase().contains("offline"))
        assertTrue("offline copy should point at Reconnect", copy.contains("Reconnect"))
    }

    @Test fun `the three live states read differently`() {
        val c = connectedBodyCopy(StatusKind.CONNECTED, peer)
        val r = connectedBodyCopy(StatusKind.CONNECTING, peer)
        val o = connectedBodyCopy(StatusKind.OFFLINE, peer)
        assertTrue("connected vs reconnecting must differ", c != r)
        assertTrue("reconnecting vs offline must differ", r != o)
        assertTrue("connected vs offline must differ", c != o)
    }
}
