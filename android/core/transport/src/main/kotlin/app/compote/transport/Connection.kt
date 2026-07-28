package app.compote.transport

import app.compote.protocol.gen.Identity
import java.security.cert.X509Certificate
import javax.net.ssl.SSLSocket

data class Session(
    val peer: Identity,
    val negotiated: Set<String>,
    val trust: Trust,
)

object Connection {
    /**
     * Runs the post-TLS handshake over an established mutual-TLS socket and evaluates trust.
     * Ensures the TLS handshake has completed (so the peer cert is available), exchanges Identity,
     * then evaluates the presented leaf cert against the trust store under the peer's device_id.
     */
    fun establish(socket: SSLSocket, localIdentity: Identity, trustStore: TrustStore): Session {
        socket.startHandshake()
        val peer = Handshake.exchange(socket.inputStream, socket.outputStream, localIdentity)
        val presented = socket.session.peerCertificates.first() as X509Certificate
        val trust = trustStore.evaluate(peer.deviceId, presented)
        val negotiated = Handshake.negotiate(localIdentity, peer)
        return Session(peer, negotiated, trust)
    }
}
