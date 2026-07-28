package app.compote.transport

import java.net.Socket
import java.security.KeyStore
import java.security.cert.CertificateException
import java.security.cert.X509Certificate
import javax.net.ssl.KeyManagerFactory
import javax.net.ssl.SSLContext
import javax.net.ssl.SSLEngine
import javax.net.ssl.X509ExtendedTrustManager
import javax.net.ssl.X509TrustManager

object Tls {
    private val EMPTY = CharArray(0)

    fun sslContext(identity: DeviceIdentity, trustManager: X509TrustManager): SSLContext {
        val ks = KeyStore.getInstance("PKCS12")
        ks.load(null, null)
        ks.setKeyEntry("self", identity.keyPair.private, EMPTY, arrayOf(identity.certificate))
        val kmf = KeyManagerFactory.getInstance(KeyManagerFactory.getDefaultAlgorithm())
        kmf.init(ks, EMPTY)
        return SSLContext.getInstance("TLSv1.3").apply {
            init(kmf.keyManagers, arrayOf(trustManager), null)
        }
    }
}

/**
 * TOFU pinning trust manager.
 * - expectedDeviceId != null (outgoing, target known): reject a CHANGED cert during the handshake;
 *   TRUSTED and UNKNOWN both proceed (UNKNOWN means unpaired — pairing pins later).
 * - expectedDeviceId == null (incoming): accept any well-formed peer cert; the app layer evaluates
 *   trust after the Identity exchange (see Connection).
 */
class PinningTrustManager(
    private val trustStore: TrustStore,
    private val expectedDeviceId: String?,
) : X509ExtendedTrustManager() {

    private fun check(chain: Array<out X509Certificate>) {
        if (chain.isEmpty()) throw CertificateException("empty cert chain")
        val leaf = chain[0]
        val id = expectedDeviceId ?: return
        if (trustStore.evaluate(id, leaf) == Trust.CHANGED) {
            throw CertificateException("pinned certificate changed for device $id")
        }
    }

    override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String) = check(chain)
    override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String) = check(chain)
    override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String, socket: Socket?) = check(chain)
    override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String, socket: Socket?) = check(chain)
    override fun checkClientTrusted(chain: Array<out X509Certificate>, authType: String, engine: SSLEngine?) = check(chain)
    override fun checkServerTrusted(chain: Array<out X509Certificate>, authType: String, engine: SSLEngine?) = check(chain)
    override fun getAcceptedIssuers(): Array<X509Certificate> = emptyArray()
}
