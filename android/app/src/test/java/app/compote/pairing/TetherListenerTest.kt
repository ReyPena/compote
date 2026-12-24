package app.compote.pairing

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import app.compote.transport.Connection
import app.compote.transport.DeviceIdentity
import app.compote.transport.Established
import app.compote.transport.InMemoryTrustStore
import app.compote.transport.PairingResult
import app.compote.transport.PinningTrustManager
import app.compote.transport.Session
import app.compote.transport.Tls
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

/**
 * The phone's USB-tether inbound listener, exercised over a real JVM mutual-TLS loopback (the same
 * pattern as [app.compote.transport] tests — USB is localhost-equivalent, so a socket dial proves the
 * accept/adopt path without hardware). Asserts: (1) the listener binds the TETHER address (loopback
 * here, a stand-in for `192.168.42.x`), NOT the wildcard, so it is unreachable from Wi-Fi/LAN, and
 * REFUSES to arm with no tether IP; (2) an already-PINNED peer is adopted as a Ready session with
 * capabilities negotiated identically to the Wi-Fi path; (3) a non-trusted (UNKNOWN) inbound peer is
 * DROPPED WITHOUT the pairing state machine ever running — no nonce_r is revealed and no pin is written
 * on either side (pinned-only, no new trust path).
 */
class TetherListenerTest {
    private val phone = DeviceIdentity.generate(deviceId = "phone-usb")
    private val mac = DeviceIdentity.generate(deviceId = "mac-usb")

    private fun identity(deviceId: String, incoming: List<String>, outgoing: List<String>): Identity =
        Identity.newBuilder()
            .setDeviceId(deviceId)
            .setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1)
            .addAllIncomingCapabilities(incoming)
            .addAllOutgoingCapabilities(outgoing)
            .build()

    // Phone SENDS battery; Mac RECEIVES it. Both speak pairing. → negotiated == {pairing, battery}.
    private val phoneId = identity("phone-usb", incoming = listOf("compote.pairing"),
        outgoing = listOf("compote.pairing", "compote.battery"))
    private val macId = identity("mac-usb", incoming = listOf("compote.pairing", "compote.battery"),
        outgoing = listOf("compote.pairing"))

    private fun clientSocket(port: Int, clientStore: InMemoryTrustStore): SSLSocket =
        (Tls.sslContext(mac, PinningTrustManager(clientStore, expectedDeviceId = phone.deviceId))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket)
            .apply { enabledProtocols = arrayOf("TLSv1.3") }

    @Test fun bindsTheTetherAddressNotAllInterfaces() {
        val listener = TetherListener(phone, InMemoryTrustStore(), phoneId, bindAddress = "127.0.0.1",
            port = 0) { s, _ -> runCatching { s.close() } }
        try {
            listener.start()
            assertTrue("listener must be running after start", listener.isRunning)
            assertTrue("bound port must be a real ephemeral port", listener.boundPort > 0)
            val addr = listener.boundAddress
            assertNotNull(addr)
            // The whole point (Fix 1(a)): bound to the tether interface, NOT the wildcard — so a Wi-Fi
            // LAN stranger cannot reach the socket. Loopback stands in for the 192.168.42.x tether IP.
            assertFalse("must NOT bind the wildcard (0.0.0.0)", addr!!.isAnyLocalAddress)
            assertTrue("must bind the specified tether address", addr.isLoopbackAddress)
        } finally {
            listener.close()
        }
    }

    @Test fun refusesToArmWithoutATetherIp() {
        // No tether IP → not tethered → nothing to bind → the listener must not arm (Fix 1(a)). This is
        // also what makes it self-correcting on unplug: a re-arm has no address to bind to.
        val listener = TetherListener(phone, InMemoryTrustStore(), phoneId, bindAddress = null,
            port = 0) { s, _ -> runCatching { s.close() } }
        try {
            listener.start()
            assertFalse("must not be running without a tether IP", listener.isRunning)
            assertEquals("no port bound", -1, listener.boundPort)
            assertNull("no address bound", listener.boundAddress)
        } finally {
            listener.close()
        }
    }

    @Test fun closeDisarmsTheListener() {
        // This is the exact teardown PairingViewModel.stopTetherListener() invokes, which Fix 2 now wires
        // into onDisconnect() (alongside onForget/onCleared) so the listener is armed ONLY while the user
        // has not disconnected. After close() the listener is not running and holds no bound socket.
        val listener = TetherListener(phone, InMemoryTrustStore(), phoneId, bindAddress = "127.0.0.1",
            port = 0) { s, _ -> runCatching { s.close() } }
        listener.start()
        assertTrue("armed after start", listener.isRunning)
        listener.close()
        assertFalse("close() must disarm the listener (onDisconnect teardown)", listener.isRunning)
        assertEquals("no port bound after close", -1, listener.boundPort)
        assertNull("no address bound after close", listener.boundAddress)
    }

    @Test fun adoptsAnAlreadyPinnedPeerAsAReadySessionWithTheSameCapabilities() {
        // Both sides pinned == the Wi-Fi reconnect precondition. No pairing frames, no re-pair.
        val phoneStore = InMemoryTrustStore().apply { pin(mac.deviceId, mac.certificate) }
        val macStore = InMemoryTrustStore().apply { pin(phone.deviceId, phone.certificate) }
        val adopted = CompletableFuture<Session>()
        val readTimeout = CompletableFuture<Int>()

        val listener = TetherListener(phone, phoneStore, phoneId, bindAddress = "127.0.0.1",
            port = 0) { s, session ->
            readTimeout.complete(s.soTimeout)
            adopted.complete(session)
            runCatching { s.close() }
        }
        var client: SSLSocket? = null
        try {
            listener.start()
            client = clientSocket(listener.boundPort, macStore)
            // The Mac side runs the initiator: a pinned peer resolves to Ready with no human step.
            val est = Connection.establishOrPair(client, mac, macId, macStore)
            assertTrue("pinned peer must be Ready on the dialer too", est is Established.Ready)

            val session = adopted.get(5, TimeUnit.SECONDS)
            assertEquals(mac.deviceId, session.peer.deviceId)
            // An endless read would keep showing "Connected" after the Mac goes away without a close.
            assertEquals(PeerDial.SESSION_READ_IDLE_MS, readTimeout.get())
            // Capabilities are negotiated by the SAME Handshake as Wi-Fi — identical result.
            assertTrue("battery must negotiate", "compote.battery" in session.negotiated)
            assertTrue("pairing control must negotiate", "compote.pairing" in session.negotiated)
            // Pinned-only: the pre-existing pin is unchanged, nothing new written.
            assertEquals(mac.certificate, phoneStore.pinned(mac.deviceId))
        } finally {
            runCatching { client?.close() }
            listener.close()
        }
    }

    @Test fun dropsAnUnknownPeerWithoutRunningPairing() {
        // Neither side has pinned the other → over the USB listener this must NOT pair (pinned-only) and
        // must NOT enter the responder pairing state machine at all (Fix 1(b)).
        val phoneStore = InMemoryTrustStore()
        val macStore = InMemoryTrustStore()
        val adopted = CompletableFuture<Session>()

        val listener = TetherListener(phone, phoneStore, phoneId, bindAddress = "127.0.0.1",
            port = 0) { s, session ->
            adopted.complete(session)
            runCatching { s.close() }
        }
        val clientResult = CompletableFuture<PairingResult>()
        var client: SSLSocket? = null
        try {
            listener.start()
            client = clientSocket(listener.boundPort, macStore)
            val cs = client
            thread(name = "test-mac-initiator", isDaemon = true) {
                try {
                    when (val est = Connection.establishOrPair(cs, mac, macId, macStore)) {
                        // The dialer tries to pair (initiator: sends its commit, then reads the
                        // responder's reveal). The listener took the trust-only establish() path and
                        // dropped the socket WITHOUT ever running the responder, so the initiator never
                        // receives a nonce_r → it fails at the reveal read → PROTOCOL_ERROR. No pin.
                        is Established.NeedsPairing -> clientResult.complete(est.pending.confirm())
                        is Established.Ready -> clientResult.complete(PairingResult.PINNED)
                    }
                } catch (t: Throwable) {
                    clientResult.complete(PairingResult.PROTOCOL_ERROR)
                }
            }

            // The listener must NEVER adopt an unknown peer.
            var adoptedUnknown = true
            try {
                adopted.get(2, TimeUnit.SECONDS)
            } catch (_: TimeoutException) {
                adoptedUnknown = false
            }
            assertFalse("an unknown peer must never be adopted over USB", adoptedUnknown)

            val result = clientResult.get(5, TimeUnit.SECONDS)
            // PROTOCOL_ERROR (not a SAS/reject terminal) proves the responder pairing exchange never ran:
            // the initiator failed reading a nonce_r reveal that the listener never sent.
            assertEquals("listener must drop before revealing nonce_r (no pairing state machine)",
                PairingResult.PROTOCOL_ERROR, result)
            assertNotEquals("the USB listener must not pin an unknown peer", PairingResult.PINNED, result)
            assertNull("no server-side pin for an unknown peer", phoneStore.pinned(mac.deviceId))
            assertNull("no client-side pin either", macStore.pinned(phone.deviceId))
        } finally {
            runCatching { client?.close() }
            listener.close()
        }
    }
}
