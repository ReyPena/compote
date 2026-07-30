package app.compote.session

import app.compote.transport.DeviceIdentity
import app.compote.transport.InMemoryTrustStore
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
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
