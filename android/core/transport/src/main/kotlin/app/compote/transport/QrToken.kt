package app.compote.transport

import java.security.MessageDigest
import java.util.Base64

/**
 * The QR pairing URI (PROTOCOL.md §5.2):
 *
 * `compote://pair?v=1&ep=<host>:<port>&id=<device_id>&fp=<cert_fingerprint>&tk=<token_b64url>`
 *
 * The displaying device builds it; the scanning device parses it, dials `ep`, and — after mutual
 * TLS — verifies the presented leaf cert DER against `fp`.
 */
data class QrToken(
    val version: Int,
    val host: String,
    val port: Int,
    val deviceId: String,
    val fingerprint: String,
    val token: ByteArray,
) {
    companion object {
        const val VERSION: Int = 1
        const val TOKEN_LEN: Int = 16
        private const val SCHEME_PREFIX = "compote://pair?"

        /** Lowercase hex `SHA-256(leaf cert DER)`, exactly 64 chars. */
        fun fingerprint(certDer: ByteArray): String =
            MessageDigest.getInstance("SHA-256").digest(certDer)
                .joinToString("") { "%02x".format(it) }

        /** Constant-time compare of `SHA-256(presentedDer)` (lowercase hex) against `fp`. */
        fun verifyPresentedCert(presentedDer: ByteArray, fp: String): Boolean {
            val computed = fingerprint(presentedDer).toByteArray(Charsets.US_ASCII)
            val expected = fp.lowercase().toByteArray(Charsets.US_ASCII)
            return MessageDigest.isEqual(computed, expected)
        }

        fun build(host: String, port: Int, deviceId: String, certDer: ByteArray, token: ByteArray): String {
            require(token.size == TOKEN_LEN) { "token must be $TOKEN_LEN bytes, was ${token.size}" }
            val ep = if (host.contains(':')) "[$host]:$port" else "$host:$port"
            val tk = Base64.getUrlEncoder().withoutPadding().encodeToString(token)
            return buildString {
                append(SCHEME_PREFIX)
                append("v=").append(VERSION)
                append("&ep=").append(percentEncode(ep))
                append("&id=").append(percentEncode(deviceId))
                append("&fp=").append(fingerprint(certDer))
                append("&tk=").append(tk)
            }
        }

        fun parse(uri: String): QrToken {
            require(uri.startsWith(SCHEME_PREFIX)) { "not a compote pairing URI" }
            val query = uri.substring(SCHEME_PREFIX.length)
            val params = query.split('&').associate { pair ->
                val i = pair.indexOf('=')
                require(i >= 0) { "malformed query segment: $pair" }
                pair.substring(0, i) to percentDecode(pair.substring(i + 1))
            }
            val version = (params["v"] ?: error("missing v")).toInt()
            require(version == VERSION) { "unsupported QR version $version" }
            val ep = params["ep"] ?: error("missing ep")
            val (host, port) = parseEndpoint(ep)
            val deviceId = params["id"] ?: error("missing id")
            val fp = params["fp"] ?: error("missing fp")
            val token = Base64.getUrlDecoder().decode(params["tk"] ?: error("missing tk"))
            return QrToken(version, host, port, deviceId, fp, token)
        }

        private fun parseEndpoint(ep: String): Pair<String, Int> {
            if (ep.startsWith("[")) {
                val close = ep.indexOf(']')
                require(close > 0 && close + 1 < ep.length && ep[close + 1] == ':') { "malformed IPv6 endpoint: $ep" }
                return ep.substring(1, close) to ep.substring(close + 2).toInt()
            }
            val colon = ep.lastIndexOf(':')
            require(colon > 0) { "malformed endpoint: $ep" }
            return ep.substring(0, colon) to ep.substring(colon + 1).toInt()
        }

        private const val UNRESERVED =
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"

        private fun percentEncode(s: String): String = buildString {
            for (b in s.toByteArray(Charsets.UTF_8)) {
                val c = b.toInt() and 0xFF
                if (c.toChar() in UNRESERVED) append(c.toChar())
                else append('%').append("%02X".format(c))
            }
        }

        private fun percentDecode(s: String): String {
            val out = java.io.ByteArrayOutputStream()
            var i = 0
            while (i < s.length) {
                val c = s[i]
                if (c == '%') {
                    require(i + 2 < s.length) { "truncated percent-encoding" }
                    out.write(s.substring(i + 1, i + 3).toInt(16))
                    i += 3
                } else {
                    out.write(c.code)
                    i++
                }
            }
            return out.toByteArray().toString(Charsets.UTF_8)
        }
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is QrToken) return false
        return version == other.version && host == other.host && port == other.port &&
            deviceId == other.deviceId && fingerprint == other.fingerprint &&
            token.contentEquals(other.token)
    }

    override fun hashCode(): Int {
        var r = version
        r = 31 * r + host.hashCode()
        r = 31 * r + port
        r = 31 * r + deviceId.hashCode()
        r = 31 * r + fingerprint.hashCode()
        r = 31 * r + token.contentHashCode()
        return r
    }
}
