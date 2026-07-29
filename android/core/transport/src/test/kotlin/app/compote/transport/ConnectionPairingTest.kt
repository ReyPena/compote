package app.compote.transport

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertInstanceOf
import org.junit.jupiter.api.Assertions.assertNotNull
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

class ConnectionPairingTest {
    private fun idProto(d: DeviceIdentity, caps: List<String>) =
        Identity.newBuilder().setDeviceId(d.deviceId).setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1).addAllIncomingCapabilities(caps).addAllOutgoingCapabilities(caps).build()

    @Test
    fun unpinnedPeersPairOverTlsAndPinBothSides() {
        val server = DeviceIdentity.generate(deviceId = "srv")
        val client = DeviceIdentity.generate(deviceId = "cli")
        val serverStore = InMemoryTrustStore()
        val clientStore = InMemoryTrustStore()

        val ss = Tls.sslContext(server, PinningTrustManager(serverStore, null))
            .serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true; ss.enabledProtocols = arrayOf("TLSv1.3")
        val port = ss.localPort
        val serverOut = CompletableFuture<Pair<String?, PairingResult>>()
        thread {
            val s = ss.accept() as SSLSocket
            val est = Connection.establishOrPair(s, server, idProto(server, listOf("compote.ping")), serverStore)
            est as Established.NeedsPairing
            val res = est.pending.confirm()
            serverOut.complete(est.pending.sasCode to res)
            s.close(); ss.close()
        }

        val cs = Tls.sslContext(client, PinningTrustManager(clientStore, null))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket
        cs.enabledProtocols = arrayOf("TLSv1.3")
        val est = Connection.establishOrPair(cs, client, idProto(client, listOf("compote.ping")), clientStore)
        assertInstanceOf(Established.NeedsPairing::class.java, est)
        est as Established.NeedsPairing
        assertEquals("srv", est.peer.deviceId)
        assertNotNull(est.pending.sasCode)
        val clientRes = est.pending.confirm()

        val (serverSas, serverRes) = serverOut.get(5, TimeUnit.SECONDS)
        assertEquals(est.pending.sasCode, serverSas)     // byte-identical SAS across the wire
        assertEquals(PairingResult.PINNED, clientRes)
        assertEquals(PairingResult.PINNED, serverRes)
        assertArrayEquals(server.certificate.encoded, clientStore.pinned("srv")!!.encoded)
        assertArrayEquals(client.certificate.encoded, serverStore.pinned("cli")!!.encoded)
        cs.close()
    }

    @Test
    fun pinnedMatchingPeerTakesReconnectPath() {
        val server = DeviceIdentity.generate(deviceId = "srv")
        val client = DeviceIdentity.generate(deviceId = "cli")
        val serverStore = InMemoryTrustStore().apply { pin("cli", client.certificate) }
        val clientStore = InMemoryTrustStore().apply { pin("srv", server.certificate) }

        val ss = Tls.sslContext(server, PinningTrustManager(serverStore, "cli"))
            .serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true; ss.enabledProtocols = arrayOf("TLSv1.3")
        val port = ss.localPort
        val serverOut = CompletableFuture<Established>()
        thread {
            val s = ss.accept() as SSLSocket
            serverOut.complete(Connection.establishOrPair(s, server, idProto(server, listOf()), serverStore))
            s.close(); ss.close()
        }

        val cs = Tls.sslContext(client, PinningTrustManager(clientStore, "srv"))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket
        cs.enabledProtocols = arrayOf("TLSv1.3")
        val est = Connection.establishOrPair(cs, client, idProto(client, listOf()), clientStore)
        assertInstanceOf(Established.Ready::class.java, est)
        assertEquals(Trust.TRUSTED, (est as Established.Ready).session.trust)
        assertInstanceOf(Established.Ready::class.java, serverOut.get(5, TimeUnit.SECONDS))
        cs.close()
    }
}
