package app.compote.transport

import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNotEquals
import org.junit.jupiter.api.Assertions.assertThrows

class SasTest {
    private fun hex(s: String): ByteArray =
        s.chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    private fun toHex(b: ByteArray): String =
        b.joinToString("") { "%02x".format(it) }

    private val nonceAA = ByteArray(32) { 0xAA.toByte() }
    private val nonceBB = ByteArray(32) { 0xBB.toByte() }

    @Test
    fun commitKnownAnswer() {
        assertEquals(
            "e0e77a507412b120f6ede61f62295b1a7b2ff19d3dcc8f7253e51663470c888e",
            toHex(Sas.commit(nonceAA)),
        )
    }

    @Test
    fun commitIsSha256Length() {
        assertEquals(32, Sas.commit(nonceBB).size)
    }

    @Test
    fun deriveKnownAnswerVector() {
        val sas = Sas.derive(hex("01020304"), nonceAA, hex("01020305"), nonceBB)
        assertEquals("822 646", sas)
    }

    @Test
    fun deriveIsCanonicalOrderIndependent() {
        // Swap the roles: cert_i/cert_r reversed, nonces travel with their certs.
        val forward = Sas.derive(hex("01020304"), nonceAA, hex("01020305"), nonceBB)
        val reversed = Sas.derive(hex("01020305"), nonceBB, hex("01020304"), nonceAA)
        assertEquals(forward, reversed)
        assertEquals("822 646", reversed)
    }

    @Test
    fun deriveDiffersForDifferentPeerCert() {
        // A MITM presenting a different cert to one side yields a different SAS.
        val honest = Sas.derive(hex("01020304"), nonceAA, hex("01020305"), nonceBB)
        val mitm = Sas.derive(hex("01020304"), nonceAA, hex("01020306"), nonceBB)
        assertNotEquals(honest, mitm)
    }

    @Test
    fun deriveRejectsIdenticalCerts() {
        assertThrows(IllegalArgumentException::class.java) {
            Sas.derive(hex("01020304"), nonceAA, hex("01020304"), nonceBB)
        }
    }

    @Test
    fun deriveRejectsWrongNonceLength() {
        assertThrows(IllegalArgumentException::class.java) {
            Sas.derive(hex("01020304"), ByteArray(31), hex("01020305"), nonceBB)
        }
        assertThrows(IllegalArgumentException::class.java) {
            Sas.derive(hex("01020304"), nonceAA, hex("01020305"), ByteArray(33))
        }
    }

    @Test
    fun codeIsAlwaysSixDigitsGrouped() {
        val sas = Sas.derive(hex("00"), nonceAA, hex("01"), nonceBB)
        assert(Regex("\\d{3} \\d{3}").matches(sas)) { "unexpected format: $sas" }
    }
}
