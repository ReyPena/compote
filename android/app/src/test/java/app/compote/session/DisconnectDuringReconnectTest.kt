package app.compote.session

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.atomic.AtomicInteger

/**
 * Reproduces the Disconnect-during-reconnect race (review MUST-FIX). It drives the SAME pieces the
 * ViewModel's reconnect main-hop uses — the real [sessionIsStale] fence, a real [SessionChannel] over
 * a loopback socket, the real [ConnectionCoordinator], and a battery-registration counter standing in
 * for the `ACTION_BATTERY_CHANGED` receiver — and asserts that a Disconnect racing a drop-triggered
 * reconnect stays paired-offline: the just-built session is torn down (not adopted), so there is no
 * revert to CONNECTED and no re-registered battery receiver (no leak).
 */
class DisconnectDuringReconnectTest {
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
            negotiated = setOf(Capabilities.BATTERY),
            registry = PluginRegistry().apply { register(BatteryPlugin) },
            peerDeviceId = "mac-1",
            onClose = { runCatching { socket.close() } },
        ).also { it.start() }

    @Test
    fun disconnectWhileReconnectDialingStaysPairedOfflineAndUnregistersBattery() {
        val coordinator = ConnectionCoordinator { }
        // Registration count for the battery receiver: start() increments, stop() decrements.
        val batteryRegistered = AtomicInteger(0)
        fun startBattery() { batteryRegistered.incrementAndGet() }
        fun stopBattery() { if (batteryRegistered.get() > 0) batteryRegistered.decrementAndGet() }

        // 1) A live session came up and the battery receiver registered.
        val (c1, a1) = socketPair()
        val ch1 = channelOver(a1)
        coordinator.connected(ch1)
        startBattery()
        assertEquals(ConnectionState.CONNECTED, coordinator.state)
        assertEquals(1, batteryRegistered.get())

        // 2) The link dropped → paired-offline, battery stopped; a reconnect starts dialing.
        stopBattery()
        coordinator.onDrop()
        val capturedGen = 7 // the generation captured when the reconnect attempt began
        coordinator.connecting()
        val (c2, a2) = socketPair() // the reconnect "succeeds" and builds a fresh channel...
        val ch2 = channelOver(a2)

        // 3) ...but the USER hit Disconnect while it was dialing. onDisconnect() sets userDisconnected,
        //    bumps the generation, stops battery, and moves the coordinator to paired-offline.
        val userDisconnected = true
        val currentGen = 8 // generation bumped by onDisconnect()
        stopBattery()
        coordinator.disconnect()
        assertEquals(ConnectionState.PAIRED_OFFLINE, coordinator.state)

        // 4) The reconnect's main-hop adoption check runs (the real ViewModel logic).
        if (sessionIsStale(userDisconnected, capturedGen, currentGen)) {
            ch2.close() // stale → tear the just-built session down, do NOT re-register battery
        } else {
            coordinator.connected(ch2)
            startBattery()
        }

        // No revert: still paired-offline, the raced channel is closed, and NO battery receiver remains.
        assertEquals(ConnectionState.PAIRED_OFFLINE, coordinator.state)
        assertFalse("stale reconnect session must be closed", ch2.isOpen)
        assertEquals("battery receiver must NOT be re-registered after Disconnect", 0, batteryRegistered.get())

        c1.close(); a1.close(); c2.close(); a2.close()
    }

    @Test
    fun freshReconnectIsAdoptedWhenNotDisconnectedAndGenerationMatches() {
        // Control: same generation, not disconnected → the reconnect IS adopted (proves the guard
        // does not over-reject the normal reconnect path).
        assertFalse(sessionIsStale(userDisconnected = false, capturedGen = 3, currentGen = 3))
        assertTrue(sessionIsStale(userDisconnected = true, capturedGen = 3, currentGen = 3))
        assertTrue(sessionIsStale(userDisconnected = false, capturedGen = 3, currentGen = 4))
    }
}
