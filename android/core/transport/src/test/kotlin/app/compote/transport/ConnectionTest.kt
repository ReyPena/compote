package app.compote.transport

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

class ConnectionTest {
    private fun idProto(d: DeviceIdentity, caps: List<String>) =
        Identity.newBuilder().setDeviceId(d.deviceId).setDeviceType(DeviceType.DEVICE_TYPE_DESKTOP)
            .setProtocolVersion(1).addAllIncomingCapabilities(caps).addAllOutgoingCapabilities(caps).build()

    @Test
    fun establishesSessionWithTrustAndCapabilities() {
        val server = DeviceIdentity.generate(deviceId = "srv")
        val client = DeviceIdentity.generate(deviceId = "cli")
        val serverStore = InMemoryTrustStore().apply { pin("cli", client.certificate) }
        val clientStore = InMemoryTrustStore().apply { pin("srv", server.certificate) }

        val ss = Tls.sslContext(server, PinningTrustManager(serverStore, "cli"))
            .serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true; ss.enabledProtocols = arrayOf("TLSv1.3")
        val port = ss.localPort
        val serverSession = CompletableFuture<Session>()
        thread {
            val s = ss.accept() as SSLSocket
            serverSession.complete(Connection.establish(s, idProto(server, listOf("compote.ping")), serverStore))
            s.close(); ss.close()
        }

        val cs = Tls.sslContext(client, PinningTrustManager(clientStore, "srv"))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket
        cs.enabledProtocols = arrayOf("TLSv1.3")
        val clientSession = Connection.establish(cs, idProto(client, listOf("compote.ping")), clientStore)

        assertEquals("srv", clientSession.peer.deviceId)
        assertEquals(Trust.TRUSTED, clientSession.trust)
        assertEquals(setOf("compote.ping"), clientSession.negotiated)
        val srv = serverSession.get(5, TimeUnit.SECONDS)
        assertEquals("cli", srv.peer.deviceId)
        assertEquals(Trust.TRUSTED, srv.trust)
        cs.close()
    }

    @Test
    fun reportsChangedTrustToCaller() {
        val server = DeviceIdentity.generate(deviceId = "srv")
        val impostor = DeviceIdentity.generate(deviceId = "srv")
        val client = DeviceIdentity.generate(deviceId = "cli")
        // client accepts the handshake (expectedDeviceId null) but has a DIFFERENT cert pinned for "srv"
        val clientStore = InMemoryTrustStore().apply { pin("srv", impostor.certificate) }

        val ss = Tls.sslContext(server, PinningTrustManager(InMemoryTrustStore(), null))
            .serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true; ss.enabledProtocols = arrayOf("TLSv1.3")
        val port = ss.localPort
        thread {
            val s = ss.accept() as SSLSocket
            try { Connection.establish(s, idProto(server, listOf()), InMemoryTrustStore()) } catch (_: Exception) {}
            s.close(); ss.close()
        }

        val cs = Tls.sslContext(client, PinningTrustManager(clientStore, expectedDeviceId = null))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket
        cs.enabledProtocols = arrayOf("TLSv1.3")
        val session = Connection.establish(cs, idProto(client, listOf()), clientStore)
        assertEquals(Trust.CHANGED, session.trust)
        cs.close()
    }
}
