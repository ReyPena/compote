package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import java.io.File

/**
 * Asserts the JVM implementation reproduces the shared cross-language known-answer vectors in
 * `proto/fixtures/pairing-kat.json`. The Swift stack (Task 3) asserts the identical file, proving
 * byte-for-byte SAS / commit / fingerprint agreement.
 *
 * Uses a tiny hand-rolled JSON reader (no test-only JSON dependency) over the flat, quoted-string
 * fixture format.
 */
class PairingKatFixturesTest {
    private val fixture: String = run {
        var dir = File(System.getProperty("user.dir")).absoluteFile
        while (!File(dir, "proto/fixtures/pairing-kat.json").exists()) {
            dir = dir.parentFile ?: error("could not locate proto/fixtures/pairing-kat.json")
        }
        File(dir, "proto/fixtures/pairing-kat.json").readText()
    }

    private fun hex(s: String): ByteArray = s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private fun toHex(b: ByteArray): String = b.joinToString("") { "%02x".format(it) }

    /** All values for a given key, in document order. */
    private fun values(key: String): List<String> =
        Regex("\"$key\"\\s*:\\s*\"([^\"]*)\"").findAll(fixture).map { it.groupValues[1] }.toList()

    @Test
    fun sasVectorsMatch() {
        val certI = values("cert_i"); val nonceI = values("nonce_i")
        val certR = values("cert_r"); val nonceR = values("nonce_r")
        val codes = values("code")
        assertTrue(certI.size >= 3, "expected >=3 SAS vectors")
        for (i in certI.indices) {
            assertEquals(
                codes[i],
                Sas.derive(hex(certI[i]), hex(nonceI[i]), hex(certR[i]), hex(nonceR[i])),
                "SAS vector #$i",
            )
        }
    }

    @Test
    fun commitVectorsMatch() {
        val nonces = values("nonce"); val commits = values("commit")
        assertTrue(nonces.size >= 3, "expected >=3 commit vectors")
        for (i in nonces.indices) {
            assertEquals(commits[i], toHex(Sas.commit(hex(nonces[i]))), "commit vector #$i")
        }
    }

    @Test
    fun qrFingerprintAndUriMatch() {
        val der = values("cert_der").first()
        val fp = values("fingerprint").first()
        assertEquals(fp, QrToken.fingerprint(hex(der)))
        assertTrue(QrToken.verifyPresentedCert(hex(der), fp))

        val host = values("endpoint_host").first()
        val port = Regex("\"endpoint_port\"\\s*:\\s*(\\d+)").find(fixture)!!.groupValues[1].toInt()
        val deviceId = values("device_id").first()
        val token = hex(values("token").first())
        val expectedUri = values("uri").first()
        assertEquals(expectedUri, QrToken.build(host, port, deviceId, hex(der), token))
    }
}
