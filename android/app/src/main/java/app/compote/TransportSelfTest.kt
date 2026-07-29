package app.compote

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import app.compote.transport.Connection
import app.compote.transport.DeviceIdentity
import app.compote.transport.InMemoryTrustStore
import app.compote.transport.PinningTrustManager
import app.compote.transport.Session
import app.compote.transport.Tls
import app.compote.transport.Trust
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

data class TransportSelfTestResult(val passed: Boolean, val lines: List<String>)

/**
 * De-risking spike: runs a real, in-process mutual-TLS 1.3 loopback (JVM SSLServerSocket/SSLSocket)
 * using `:core:transport`'s BouncyCastle-backed [DeviceIdentity.generate] + [Connection.establish],
 * proving the whole stack works on-device (not just on a desktop JVM). Does real socket I/O, so
 * this MUST be invoked off the main thread.
 */
object TransportSelfTest {
    private fun identity(d: DeviceIdentity, caps: List<String>) =
        Identity.newBuilder()
            .setDeviceId(d.deviceId)
            .setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1)
            .addAllIncomingCapabilities(caps)
            .addAllOutgoingCapabilities(caps)
            .build()

    fun run(): TransportSelfTestResult {
        val lines = mutableListOf<String>()
        var ok = true

        try {
            // 1. Generate two device identities (P-256 self-signed certs via BouncyCastle).
            val server = DeviceIdentity.generate(deviceId = "spike-srv")
            val client = DeviceIdentity.generate(deviceId = "spike-cli")
            lines += "identity generation: OK (server=${server.deviceId}, client=${client.deviceId})"

            // 2. Pin each other's cert (simulating a prior pairing step).
            val serverStore = InMemoryTrustStore().apply { pin(client.deviceId, client.certificate) }
            val clientStore = InMemoryTrustStore().apply { pin(server.deviceId, server.certificate) }

            // 3. Start a real TLS 1.3 mutual-auth server socket on loopback.
            val serverContext = Tls.sslContext(server, PinningTrustManager(serverStore, client.deviceId))
            val serverSocket = serverContext.serverSocketFactory.createServerSocket(0) as SSLServerSocket
            serverSocket.needClientAuth = true
            serverSocket.enabledProtocols = arrayOf("TLSv1.3")
            val port = serverSocket.localPort
            lines += "server socket bound: 127.0.0.1:$port"

            val serverSessionFuture = CompletableFuture<Session>()
            val serverError = CompletableFuture<Throwable?>()
            thread(name = "transport-selftest-server") {
                try {
                    val accepted = serverSocket.accept() as SSLSocket
                    val session = Connection.establish(
                        accepted,
                        identity(server, listOf("compote.selftest")),
                        serverStore,
                    )
                    serverSessionFuture.complete(session)
                    accepted.close()
                } catch (t: Throwable) {
                    serverError.complete(t)
                    serverSessionFuture.completeExceptionally(t)
                } finally {
                    runCatching { serverSocket.close() }
                }
            }

            // 4. Connect the client end and run the mutual-TLS handshake + identity exchange.
            val clientContext = Tls.sslContext(client, PinningTrustManager(clientStore, server.deviceId))
            val clientSocket = clientContext.socketFactory.createSocket("127.0.0.1", port) as SSLSocket
            clientSocket.enabledProtocols = arrayOf("TLSv1.3")
            val clientSession = Connection.establish(
                clientSocket,
                identity(client, listOf("compote.selftest")),
                clientStore,
            )
            lines += "client handshake: OK (protocol=${clientSocket.session.protocol}, cipher=${clientSocket.session.cipherSuite})"
            clientSocket.close()

            val serverSession = serverSessionFuture.get(10, TimeUnit.SECONDS)

            val clientTrustOk = clientSession.trust == Trust.TRUSTED && clientSession.peer.deviceId == server.deviceId
            val serverTrustOk = serverSession.trust == Trust.TRUSTED && serverSession.peer.deviceId == client.deviceId
            ok = ok && clientTrustOk && serverTrustOk

            lines += "client session: trust=${clientSession.trust} peer=${clientSession.peer.deviceId} (${if (clientTrustOk) "OK" else "FAIL"})"
            lines += "server session: trust=${serverSession.trust} peer=${serverSession.peer.deviceId} (${if (serverTrustOk) "OK" else "FAIL"})"
        } catch (t: Throwable) {
            ok = false
            lines += "EXCEPTION: ${t::class.qualifiedName}: ${t.message}"
        }

        return TransportSelfTestResult(ok, lines)
    }
}
