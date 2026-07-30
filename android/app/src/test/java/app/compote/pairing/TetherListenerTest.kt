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
 * accept/adopt path without hardware). Asserts: (1) the listener binds the WILDCARD address so the
 * USB-tether interface is reachable exactly like Wi-Fi; (2) an already-PINNED peer is adopted as a
 * Ready session with capabilities negotiated identically to the Wi-Fi path; (3) an UNKNOWN peer is
 * DROPPED with no pin on either side — the USB path never re-pairs (pinned-only, no new trust path).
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

    @Test fun bindsTheWildcardAddressSoEveryInterfaceIncludingUsbIsReachable() {
        val listener = TetherListener(phone, InMemoryTrustStore(), phoneId, port = 0) { s, _ ->
            runCatching { s.close() }
        }
        try {
            listener.start()
            assertTrue("listener must be running after start", listener.isRunning)
            assertTrue("bound port must be a real ephemeral port", listener.boundPort > 0)
            val addr = listener.boundAddress
            assertNotNull(addr)
            // The whole point: bound to 0.0.0.0, not a single Wi-Fi address, so the USB-tether link
            // accepts the Mac's dial exactly like Wi-Fi.
            assertTrue("must bind the wildcard (all interfaces)", addr!!.isAnyLocalAddress)
        } finally {
            listener.close()
        }
    }

    @Test fun adoptsAnAlreadyPinnedPeerAsAReadySessionWithTheSameCapabilities() {
        // Both sides pinned == the Wi-Fi reconnect precondition. No pairing frames, no re-pair.
        val phoneStore = InMemoryTrustStore().apply { pin(mac.deviceId, mac.certificate) }
        val macStore = InMemoryTrustStore().apply { pin(phone.deviceId, phone.certificate) }
        val adopted = CompletableFuture<Session>()

        val listener = TetherListener(phone, phoneStore, phoneId, port = 0) { s, session ->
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

    @Test fun dropsAnUnknownPeerWithoutPairingOnEitherSide() {
        // Neither side has pinned the other → over the USB listener this must NOT pair (pinned-only).
        val phoneStore = InMemoryTrustStore()
        val macStore = InMemoryTrustStore()
        val adopted = CompletableFuture<Session>()

        val listener = TetherListener(phone, phoneStore, phoneId, port = 0) { s, session ->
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
                        // The dialer would try to pair; the listener refuses (never confirms) and closes,
                        // so confirm() resolves to a non-PINNED terminal — no pin is ever written.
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
            assertNotEquals("the USB listener must not pin an unknown peer", PairingResult.PINNED, result)
            assertNull("no server-side pin for an unknown peer", phoneStore.pinned(mac.deviceId))
            assertNull("no client-side pin either", macStore.pinned(phone.deviceId))
        } finally {
            runCatching { client?.close() }
            listener.close()
        }
    }
}
