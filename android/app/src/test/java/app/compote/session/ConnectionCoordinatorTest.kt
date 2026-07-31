package app.compote.session

import app.compote.transport.DeviceIdentity
import app.compote.transport.InMemoryTrustStore
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.ServerSocket
import java.net.Socket

class ConnectionCoordinatorTest {
    private fun socketPair(): Pair<Socket, Socket> {
        val server = ServerSocket(0)
        val client = Socket("127.0.0.1", server.localPort)
        val accepted = server.accept()
        server.close()
        return client to accepted
    }

    private fun channelOver(socket: Socket): SessionChannel =
        SessionChannel(
            input = socket.getInputStream(),
            output = socket.getOutputStream(),
            negotiated = emptySet(),
            registry = PluginRegistry(),
            peerDeviceId = "mac-1",
            onClose = { runCatching { socket.close() } },
        ).also { it.start() }

    @Test
    fun connectedThenDisconnectGoesPairedOfflineViaLegalTransitions() {
        val states = mutableListOf<ConnectionState>()
        val coordinator = ConnectionCoordinator { states.add(it) }
        val (client, accepted) = socketPair()
        val channel = channelOver(accepted)

        coordinator.connected(channel)
        assertEquals(ConnectionState.CONNECTED, coordinator.state)
        // Went PAIRED_OFFLINE -> CONNECTING -> CONNECTED (all legal per the state machine).
        assertEquals(listOf(ConnectionState.CONNECTING, ConnectionState.CONNECTED), states)

        coordinator.disconnect()
        assertEquals(ConnectionState.PAIRED_OFFLINE, coordinator.state)
        assertFalse("disconnect must close the live channel", channel.isOpen)
        assertNull(coordinator.channel)
        client.close()
    }

    @Test
    fun dropGoesPairedOffline() {
        val coordinator = ConnectionCoordinator { }
        val (client, accepted) = socketPair()
        coordinator.connected(channelOver(accepted))
        coordinator.onDrop()
        assertEquals(ConnectionState.PAIRED_OFFLINE, coordinator.state)
        assertNull(coordinator.channel)
        client.close(); accepted.close()
    }

    @Test
    fun inboundAdoptIsRejectedWhileConnectingOrConnectedOrDisconnected() {
        // P2-10: an inbound (USB-tether) dial may adopt ONLY with no live-or-pending session.
        assertTrue(shouldAdoptInbound(userDisconnected = false, ConnectionState.PAIRED_OFFLINE))
        assertTrue(shouldAdoptInbound(userDisconnected = false, ConnectionState.OFFLINE))
        // A mid-flight Wi-Fi reconnect (CONNECTING) must fence a concurrent tether adopt → no double-adopt.
        assertFalse(shouldAdoptInbound(userDisconnected = false, ConnectionState.CONNECTING))
        assertFalse(shouldAdoptInbound(userDisconnected = false, ConnectionState.CONNECTED))
        // A user Disconnect suppresses any inbound adopt regardless of state.
        assertFalse(shouldAdoptInbound(userDisconnected = true, ConnectionState.PAIRED_OFFLINE))
    }

    @Test
    fun concurrentConnectingThenTetherAdoptYieldsExactlyOneConnected() {
        // Model the race with the exact guard the VM uses: a reconnect has moved to CONNECTING and is
        // about to adopt; a USB dial arrives concurrently. Only the reconnect may adopt.
        val coordinator = ConnectionCoordinator { }
        coordinator.connecting() // Wi-Fi reconnect in flight → CONNECTING (pending session)

        // The tether-adopt guard runs on the same (main) thread as the coordinator state.
        val tetherMayAdopt = shouldAdoptInbound(userDisconnected = false, coordinator.state)
        assertFalse("tether adopt must be rejected while a reconnect is pending", tetherMayAdopt)

        // The reconnect completes and adopts exactly one channel.
        val (client, accepted) = socketPair()
        coordinator.connected(channelOver(accepted))
        assertEquals(ConnectionState.CONNECTED, coordinator.state)
        assertNotNull(coordinator.channel)
        client.close()
    }

    @Test
    fun disconnectNeverUnpinsTheStore() {
        // Prove the Disconnect path keeps the pairing pin (Disconnect != Forget/unpair). The
        // coordinator holds no store reference, so it structurally cannot unpin.
        val store = InMemoryTrustStore()
        val peer = DeviceIdentity.generate(deviceId = "mac-1")
        store.pin("mac-1", peer.certificate)
        assertNotNull("precondition: peer is pinned", store.pinned("mac-1"))

        val coordinator = ConnectionCoordinator { }
        val (client, accepted) = socketPair()
        coordinator.connected(channelOver(accepted))
        coordinator.disconnect()

        assertNotNull("Disconnect must NOT remove the pin", store.pinned("mac-1"))
        assertEquals(ConnectionState.PAIRED_OFFLINE, coordinator.state)
        client.close(); accepted.close()
    }
}
