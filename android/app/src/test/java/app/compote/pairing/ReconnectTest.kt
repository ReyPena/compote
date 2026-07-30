package app.compote.pairing

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import app.compote.transport.Connection
import app.compote.transport.DeviceIdentity
import app.compote.transport.InMemoryTrustStore
import app.compote.transport.PinningTrustManager
import app.compote.transport.Tls
import app.compote.transport.TrustStore
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

/**
 * Reconnect proof (task §1/§4): a relaunch reconnect re-adopts ONLY an already-pinned + matching peer
 * via [PeerDial.reconnect] — it takes the `.ready` fast path and hands back a live socket, and it
 * NEVER re-pairs / TOFUs an unknown peer (no false pin). Uses a real `SSLServerSocket` responder on
 * loopback exactly as the transport's reconnect proof does, but drives the production [PeerDial].
 */
class ReconnectTest {
    private fun idProto(d: DeviceIdentity) =
        Identity.newBuilder().setDeviceId(d.deviceId).setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1).addAllIncomingCapabilities(listOf("compote.pairing"))
            .addAllOutgoingCapabilities(listOf("compote.pairing")).build()

    /** Stands up the Mac side: accepts one connection and runs [Connection.establishOrPair]. */
    private fun startResponder(mac: DeviceIdentity, macStore: TrustStore, expectPhone: String?): Pair<Int, () -> Unit> {
        val ss = (Tls.sslContext(mac, PinningTrustManager(macStore, expectPhone))
            .serverSocketFactory.createServerSocket(0) as SSLServerSocket).apply {
            needClientAuth = true; enabledProtocols = arrayOf("TLSv1.3"); soTimeout = 10_000
        }
        val t = thread(isDaemon = true) {
            runCatching {
                val s = ss.accept() as SSLSocket
                s.enabledProtocols = arrayOf("TLSv1.3")
                Connection.establishOrPair(s, mac, idProto(mac), macStore)
                Thread.sleep(300) // keep the socket alive long enough for the initiator to adopt it
                s.close()
            }
        }
        return ss.localPort to { runCatching { ss.close() }; t.interrupt() }
    }

    @Test
    fun reconnectAdoptsAlreadyPinnedPeerAndReturnsLiveSocket() {
        val phone = DeviceIdentity.generate(deviceId = "phone-a")
        val mac = DeviceIdentity.generate(deviceId = "mac-a")
        val phoneStore = InMemoryTrustStore().apply { pin("mac-a", mac.certificate) }
        val macStore = InMemoryTrustStore().apply { pin("phone-a", phone.certificate) }
        val (port, stop) = startResponder(mac, macStore, expectPhone = "phone-a")
        try {
            val dialer = PeerDial(phone, phoneStore, idProto(phone))
            val socket = dialer.reconnect("127.0.0.1", port, expectedDeviceId = "mac-a")
            assertNotNull("a pinned + matching peer must yield a live session socket", socket)
            assertNotNull("the reconnect must have negotiated capabilities", dialer.negotiated)
            socket?.close()
        } finally {
            stop()
        }
    }

    @Test
    fun reconnectNeverRePairsAnUnknownPeer() {
        val phone = DeviceIdentity.generate(deviceId = "phone-b")
        val mac = DeviceIdentity.generate(deviceId = "mac-b")
        val phoneStore = InMemoryTrustStore() // NOT pinned — a stranger, not a remembered peer
        val macStore = InMemoryTrustStore()
        val (port, stop) = startResponder(mac, macStore, expectPhone = null)
        try {
            val dialer = PeerDial(phone, phoneStore, idProto(phone))
            val socket = dialer.reconnect("127.0.0.1", port, expectedDeviceId = "mac-b")
            assertNull("reconnect must refuse an unknown peer (never re-pair)", socket)
            assertNull("reconnect must NOT TOFU/pin a new peer", phoneStore.pinned("mac-b"))
        } finally {
            stop()
        }
    }
}
