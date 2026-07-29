package app.compote.transport

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import java.io.File
import java.security.SecureRandom
import java.security.cert.X509Certificate
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

/**
 * Cross-language integration rig, Phase C: the QR-token pairing path. The JVM side is the
 * **displayer** — it renders the canonical QR pairing URI (its own cert fingerprint + a one-time
 * token) and acts as the pairing responder with a matching `QrTokenPolicy`. The real Swift scanner
 * (`InteropQrClientTests.swift`) parses the URI, dials, and pins on fingerprint match with NO SAS.
 *
 * Gated on `COMPOTE_INTEROP_DIR` so it is inert under a normal `./gradlew :core:transport:test`.
 */
@EnabledIfEnvironmentVariable(named = "COMPOTE_INTEROP_DIR", matches = ".+")
class InteropQrServerTest {

    private val serverId = "jvm-qr-server"
    private val clientId = "swift-qr-client"

    private fun log(msg: String) = println("[jvm-qr] $msg")

    private fun writeAtomic(target: File, bytes: ByteArray) {
        val tmp = File(target.parentFile, target.name + ".tmp")
        tmp.writeBytes(bytes)
        check(tmp.renameTo(target)) { "atomic rename failed for ${target.absolutePath}" }
    }

    @Test
    fun qrTokenPathPinsWithoutSas() {
        val dir = File(System.getenv("COMPOTE_INTEROP_DIR"))
        require(dir.isDirectory) { "COMPOTE_INTEROP_DIR is not a directory: $dir" }

        val identity = DeviceIdentity.generate(deviceId = serverId)
        val store = InMemoryTrustStore() // EMPTY: QR pins on first contact.

        val ctx = Tls.sslContext(identity, PinningTrustManager(store, expectedDeviceId = clientId))
        val ss = ctx.serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true
        ss.enabledProtocols = arrayOf("TLSv1.3")
        ss.soTimeout = 120_000
        val port = ss.localPort

        val local = Identity.newBuilder()
            .setDeviceId(serverId)
            .setDeviceType(DeviceType.DEVICE_TYPE_DESKTOP)
            .setProtocolVersion(1)
            .addAllIncomingCapabilities(listOf("ping"))
            .addAllOutgoingCapabilities(listOf("ping"))
            .build()

        // Render the QR the scanner will "scan": our own fingerprint + a one-time token.
        val token = ByteArray(QrToken.TOKEN_LEN).also { SecureRandom().nextBytes(it) }
        val certDer = identity.certificate.encoded
        val uri = QrToken.build("127.0.0.1", port, serverId, certDer, token)
        val tokenPolicy = QrTokenPolicy(token, expiresAtEpochMs = System.currentTimeMillis() + 120_000)
        log("displayer QR fingerprint=${QrToken.fingerprint(certDer)}")

        // Readiness signal LAST.
        writeAtomic(File(dir, "qr.txt"), uri.toByteArray())

        ss.use {
            (ss.accept() as SSLSocket).use { socket ->
                socket.soTimeout = 120_000
                val est = Connection.establishOrPair(
                    socket, identity, local, store, tokenPolicy = tokenPolicy,
                )
                require(est is Established.NeedsPairing) { "expected NeedsPairing (auto-resolved QR), got $est" }
                assertNull(est.pending.sasCode, "QR path must NOT surface a SAS code")
                assertEquals(PairingResult.PINNED, est.pending.result, "QR token match must auto-pin")
                val presented = socket.session.peerCertificates.first() as X509Certificate
                assertEquals(Trust.TRUSTED, store.evaluate(clientId, presented))
                log("QR pair: PINNED (no SAS)")

                writeAtomic(
                    File(dir, "jvm-result.txt"),
                    ("qr-pair=PINNED\n" +
                        "sas-shown=${est.pending.sasCode ?: "none"}\n" +
                        "fingerprint=${QrToken.fingerprint(certDer)}\n").toByteArray(),
                )
            }
        }
    }
}
