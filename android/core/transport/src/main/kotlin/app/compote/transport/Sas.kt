package app.compote.transport

import java.io.ByteArrayOutputStream
import java.security.MessageDigest

/**
 * Short Authentication String derivation (PROTOCOL.md §5.3) and the commit-then-reveal
 * commitment (§5.1). Byte-exact and language-agnostic so the Kotlin and Swift stacks derive
 * the identical grouped 6-digit code; the shared known-answer vectors live in
 * `proto/fixtures/pairing-kat.json`.
 */
object Sas {
    /** Exact length of a raw pairing nonce (`PAIRING_NONCE_LEN`). */
    const val NONCE_LEN: Int = 32

    private const val LABEL = "compote-sas-v1"

    /** The commitment to a nonce: `SHA-256(nonce)` (exactly 32 bytes). */
    fun commit(nonce: ByteArray): ByteArray =
        MessageDigest.getInstance("SHA-256").digest(nonce)

    /**
     * Derives the grouped 6-digit SAS ("NNN NNN") from both leaf cert DERs and both nonces.
     * `certI`/`nonceI` and `certR`/`nonceR` are the initiator's and responder's (cert, nonce)
     * pairs exactly as observed on this TLS connection; the nonce travels with its owner's cert.
     */
    fun derive(certI: ByteArray, nonceI: ByteArray, certR: ByteArray, nonceR: ByteArray): String {
        require(nonceI.size == NONCE_LEN) { "nonce_i must be $NONCE_LEN bytes, was ${nonceI.size}" }
        require(nonceR.size == NONCE_LEN) { "nonce_r must be $NONCE_LEN bytes, was ${nonceR.size}" }
        val order = compareUnsigned(certI, certR)
        require(order != 0) { "cert_i and cert_r are byte-identical (collision/attack)" }

        val certLo: ByteArray; val nonceLo: ByteArray; val certHi: ByteArray; val nonceHi: ByteArray
        if (order < 0) {
            certLo = certI; nonceLo = nonceI; certHi = certR; nonceHi = nonceR
        } else {
            certLo = certR; nonceLo = nonceR; certHi = certI; nonceHi = nonceI
        }

        val pre = ByteArrayOutputStream()
        pre.write(LABEL.toByteArray(Charsets.US_ASCII))
        lengthPrefixed(pre, certLo)
        lengthPrefixed(pre, nonceLo)
        lengthPrefixed(pre, certHi)
        lengthPrefixed(pre, nonceHi)

        val digest = MessageDigest.getInstance("SHA-256").digest(pre.toByteArray())
        val x = ((digest[0].toLong() and 0xFF) shl 24) or
            ((digest[1].toLong() and 0xFF) shl 16) or
            ((digest[2].toLong() and 0xFF) shl 8) or
            (digest[3].toLong() and 0xFF)
        val code = (x % 1_000_000L).toInt()
        val s = code.toString().padStart(6, '0')
        return "${s.substring(0, 3)} ${s.substring(3, 6)}"
    }

    /** `LP(b) = uint32_be(len(b)) || b`. */
    private fun lengthPrefixed(out: ByteArrayOutputStream, b: ByteArray) {
        val len = b.size
        out.write((len ushr 24) and 0xFF)
        out.write((len ushr 16) and 0xFF)
        out.write((len ushr 8) and 0xFF)
        out.write(len and 0xFF)
        out.write(b)
    }

    /** Unsigned byte-string lexicographic compare; a prefix sorts before the longer string. */
    private fun compareUnsigned(a: ByteArray, b: ByteArray): Int {
        val n = minOf(a.size, b.size)
        for (i in 0 until n) {
            val d = (a[i].toInt() and 0xFF) - (b[i].toInt() and 0xFF)
            if (d != 0) return d
        }
        return a.size - b.size
    }
}
