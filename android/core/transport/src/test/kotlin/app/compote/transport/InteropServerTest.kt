package app.compote.transport

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable
import org.junit.jupiter.api.Assertions.assertEquals
import java.io.File
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

/**
 * Cross-language interop rig: the JVM side (this test) plays the mutual-TLS **server**; the real
 * Swift `TlsEndpoint`/`NetworkConnection` client (see `InteropClientTests.swift`) is the peer.
 *
 * Gated on `COMPOTE_INTEROP_DIR` so it is inert under a normal `./gradlew :core:transport:test`
 * run and only fires when the interop harness (`tools/interop/run-interop.sh`) drives it with a
 * shared coordination directory. Coordination is entirely file-based; see the harness script.
 *
 * Wire assertions proven from the JVM side:
 *  1. TLS 1.3 mutual handshake completes with the Swift client (recorded in jvm-result.txt).
 *  2. Identity envelopes exchange (peer.deviceId + negotiated capabilities recorded).
 *  3. The Swift client cert (pre-shared) evaluates TRUSTED here.
 *  4. The client cert DER presented on the wire is written to jvm-saw-swift.der so the harness can
 *     assert it is byte-identical to the DER Swift actually pinned (swift-cert.der).
 */
@EnabledIfEnvironmentVariable(named = "COMPOTE_INTEROP_DIR", matches = ".+")
class InteropServerTest {

    private val serverId = "jvm-interop-server"
    private val clientId = "swift-interop-client"

    /** Write via a temp file + atomic rename so a poller never observes a partial file. */
    private fun writeAtomic(target: File, bytes: ByteArray) {
        val tmp = File(target.parentFile, target.name + ".tmp")
        tmp.writeBytes(bytes)
        check(tmp.renameTo(target)) { "atomic rename failed for ${target.absolutePath}" }
    }

    private fun waitForFile(f: File, timeoutMs: Long): ByteArray {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (f.exists() && f.length() > 0) return f.readBytes()
            Thread.sleep(50)
        }
        error("timed out after ${timeoutMs}ms waiting for ${f.absolutePath}")
    }

    @Test
    fun jvmServerCompletesMutualTlsWithSwiftClient() {
        val dir = File(System.getenv("COMPOTE_INTEROP_DIR"))
        require(dir.isDirectory) { "COMPOTE_INTEROP_DIR is not a directory: $dir" }

        // Generate our identity and publish our cert DER for the Swift side to pin.
        val identity = DeviceIdentity.generate(deviceId = serverId)
        writeAtomic(File(dir, "jvm-cert.der"), identity.certificate.encoded)

        // Wait for the Swift client's cert DER, then pin it (pre-sharing the peer cert so the JVM
        // server can evaluate the client TRUSTED — assertion 3, reverse direction).
        val swiftDer = waitForFile(File(dir, "swift-cert.der"), 120_000)
        val swiftCert = CertificateFactory.getInstance("X.509")
            .generateCertificate(swiftDer.inputStream()) as X509Certificate
        val store = InMemoryTrustStore().apply { pin(clientId, swiftCert) }

        // Mutual-TLS 1.3 server. expectedDeviceId = clientId so the handshake also enforces the
        // pin (a CHANGED client cert would be rejected at the TLS layer).
        val ctx = Tls.sslContext(identity, PinningTrustManager(store, expectedDeviceId = clientId))
        val ss = ctx.serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true
        ss.enabledProtocols = arrayOf("TLSv1.3")
        ss.soTimeout = 120_000
        val port = ss.localPort

        // Readiness signal LAST: only publish the port once we are actually listening and pinned.
        writeAtomic(File(dir, "jvm-port.txt"), port.toString().toByteArray())

        ss.use {
            val socket = ss.accept() as SSLSocket
            socket.use {
                val local = Identity.newBuilder()
                    .setDeviceId(serverId)
                    .setDeviceType(DeviceType.DEVICE_TYPE_DESKTOP)
                    .setProtocolVersion(1)
                    .addAllIncomingCapabilities(listOf("sms"))
                    .addAllOutgoingCapabilities(listOf("battery"))
                    .build()

                val session = Connection.establish(socket, local, store)
                val presented = socket.session.peerCertificates.first() as X509Certificate

                // Record what the Swift client presented on the wire (assertion 4, reverse).
                writeAtomic(File(dir, "jvm-saw-swift.der"), presented.encoded)
                writeAtomic(
                    File(dir, "jvm-result.txt"),
                    ("trust=${session.trust}\n" +
                        "peer=${session.peer.deviceId}\n" +
                        "negotiated=${session.negotiated.sorted().joinToString(",")}\n" +
                        "tls=${socket.session.protocol}\n" +
                        "cipher=${socket.session.cipherSuite}\n").toByteArray()
                )

                // Fail loud from the JVM side too (the harness also cross-checks the files).
                assertEquals(Trust.TRUSTED, session.trust, "JVM server must evaluate the Swift client TRUSTED")
                assertEquals(clientId, session.peer.deviceId)
                assertEquals(setOf("battery", "sms"), session.negotiated)
                assertEquals("TLSv1.3", socket.session.protocol)
            }
        }
    }
}
