package app.compote.transport

import java.security.cert.X509Certificate

enum class Trust { TRUSTED, UNKNOWN, CHANGED }

/** Trust-on-first-use pinning: device_id -> the cert pinned at pair time. */
interface TrustStore {
    fun pin(deviceId: String, cert: X509Certificate)
    fun pinned(deviceId: String): X509Certificate?
    fun evaluate(deviceId: String, presented: X509Certificate): Trust
    fun unpin(deviceId: String)
}

class InMemoryTrustStore : TrustStore {
    private val pins = java.util.concurrent.ConcurrentHashMap<String, X509Certificate>()
    override fun pin(deviceId: String, cert: X509Certificate) { pins[deviceId] = cert }
    override fun pinned(deviceId: String): X509Certificate? = pins[deviceId]
    override fun evaluate(deviceId: String, presented: X509Certificate): Trust {
        val known = pins[deviceId] ?: return Trust.UNKNOWN
        return if (known.encoded.contentEquals(presented.encoded)) Trust.TRUSTED else Trust.CHANGED
    }
    override fun unpin(deviceId: String) { pins.remove(deviceId) }
}
