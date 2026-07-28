package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.assertThrows
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLHandshakeException
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

class TlsLoopbackTest {
    private fun serverSocket(identity: DeviceIdentity, tm: PinningTrustManager): SSLServerSocket {
        val ss = Tls.sslContext(identity, tm).serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true
        ss.enabledProtocols = arrayOf("TLSv1.3")
        return ss
    }

    @Test
    fun mutualTlsWithMatchingPinsExchangesData() {
        val server = DeviceIdentity.generate(deviceId = "srv")
        val client = DeviceIdentity.generate(deviceId = "cli")
        val serverStore = InMemoryTrustStore().apply { pin("cli", client.certificate) }
        val clientStore = InMemoryTrustStore().apply { pin("srv", server.certificate) }

        val ss = serverSocket(server, PinningTrustManager(serverStore, expectedDeviceId = "cli"))
        val port = ss.localPort
        val got = CompletableFuture<String>()
        thread {
            val s = ss.accept() as SSLSocket
            s.startHandshake()
            got.complete(s.inputStream.bufferedReader().readLine())
            s.close(); ss.close()
        }

        val cs = Tls.sslContext(client, PinningTrustManager(clientStore, expectedDeviceId = "srv"))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket
        cs.enabledProtocols = arrayOf("TLSv1.3")
        cs.startHandshake()
        cs.outputStream.write("hello\n".toByteArray()); cs.outputStream.flush()
        assertEquals("hello", got.get(5, TimeUnit.SECONDS))
        assertEquals("TLSv1.3", cs.session.protocol)
        cs.close()
    }

    @Test
    fun clientRejectsServerWhosePinChanged() {
        val server = DeviceIdentity.generate(deviceId = "srv")
        val impostor = DeviceIdentity.generate(deviceId = "srv") // same id, different cert
        val client = DeviceIdentity.generate(deviceId = "cli")
        // client pinned the impostor's cert for "srv", but the real server presents a different one
        val clientStore = InMemoryTrustStore().apply { pin("srv", impostor.certificate) }
        val serverStore = InMemoryTrustStore() // accepts unknown client (expectedDeviceId null on server side here)

        val ss = serverSocket(server, PinningTrustManager(serverStore, expectedDeviceId = null))
        val port = ss.localPort
        thread { try { (ss.accept() as SSLSocket).startHandshake() } catch (_: Exception) {} finally { ss.close() } }

        val cs = Tls.sslContext(client, PinningTrustManager(clientStore, expectedDeviceId = "srv"))
            .socketFactory.createSocket("127.0.0.1", port) as SSLSocket
        cs.enabledProtocols = arrayOf("TLSv1.3")
        assertThrows<SSLHandshakeException> { cs.startHandshake() }
        cs.close()
    }
}
