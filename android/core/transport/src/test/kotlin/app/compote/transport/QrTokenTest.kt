package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Assertions.assertThrows

class QrTokenTest {
    private val certDer = "3082beef0102".chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private val token = ByteArray(16) { it.toByte() }

    @Test
    fun fingerprintIsLowercaseHexSha256() {
        val fp = QrToken.fingerprint(certDer)
        assertEquals(64, fp.length)
        assertTrue(Regex("[0-9a-f]{64}").matches(fp))
    }

    @Test
    fun tokenEncodesAsBase64UrlNoPad22Chars() {
        val uri = QrToken.build("192.168.1.5", 5220, "dev-abc", certDer, token)
        val parsed = QrToken.parse(uri)
        assertArrayEquals(token, parsed.token)
        // 16 bytes base64url no pad == 22 chars
        val tk = uri.substringAfter("tk=")
        assertEquals(22, tk.length)
        assertFalse(tk.contains("="))
    }

    @Test
    fun roundTripIpv4() {
        val uri = QrToken.build("192.168.1.5", 5220, "dev-abc", certDer, token)
        val parsed = QrToken.parse(uri)
        assertEquals(1, parsed.version)
        assertEquals("192.168.1.5", parsed.host)
        assertEquals(5220, parsed.port)
        assertEquals("dev-abc", parsed.deviceId)
        assertEquals(QrToken.fingerprint(certDer), parsed.fingerprint)
        assertArrayEquals(token, parsed.token)
    }

    @Test
    fun roundTripIpv6IsBracketed() {
        val uri = QrToken.build("::1", 5220, "dev-abc", certDer, token)
        assertTrue(uri.contains("%5B") || uri.contains("[")) // bracketed then percent-encoded
        val parsed = QrToken.parse(uri)
        assertEquals("::1", parsed.host)
        assertEquals(5220, parsed.port)
    }

    @Test
    fun roundTripPercentEncodesDeviceId() {
        val uri = QrToken.build("h", 1, "a b/c?d", certDer, token)
        val parsed = QrToken.parse(uri)
        assertEquals("a b/c?d", parsed.deviceId)
    }

    @Test
    fun verifyPresentedCertMatches() {
        val fp = QrToken.fingerprint(certDer)
        assertTrue(QrToken.verifyPresentedCert(certDer, fp))
    }

    @Test
    fun verifyPresentedCertRejectsMismatch() {
        val fp = QrToken.fingerprint(certDer)
        val other = "deadbeef".chunked(2).map { it.toInt(16).toByte() }.toByteArray()
        assertFalse(QrToken.verifyPresentedCert(other, fp))
    }

    @Test
    fun parseRejectsWrongScheme() {
        assertThrows(IllegalArgumentException::class.java) {
            QrToken.parse("https://pair?v=1&ep=h:1&id=x&fp=00&tk=AA")
        }
    }
}
