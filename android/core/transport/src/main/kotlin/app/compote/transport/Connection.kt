package app.compote.transport

import app.compote.protocol.gen.Identity
import java.security.cert.X509Certificate
import javax.net.ssl.SSLSocket

data class Session(
    val peer: Identity,
    val negotiated: Set<String>,
    val trust: Trust,
)

/**
 * Result of the pairing-aware post-TLS handshake ([Connection.establishOrPair]).
 * A pinned, matching peer is [Ready] (the existing reconnect path); an unpinned (or
 * identity-changed) peer is [NeedsPairing], carrying a [PendingPairing] for the caller to drive.
 */
sealed interface Established {
    data class Ready(val session: Session) : Established
    data class NeedsPairing(val peer: Identity, val negotiated: Set<String>, val pending: PendingPairing) :
        Established
}

object Connection {
    /**
     * Runs the post-TLS handshake over an established mutual-TLS socket and evaluates trust.
     * Ensures the TLS handshake has completed (so the peer cert is available), exchanges Identity,
     * then evaluates the presented leaf cert against the trust store under the peer's device_id.
     *
     * For incoming connections the returned Session may carry `trust == CHANGED` or `UNKNOWN`.
     * The caller MUST drop the connection when `trust == CHANGED`, and MUST NOT act on an
     * `UNKNOWN` peer until it has been paired/pinned. `establish` deliberately does not reject
     * these itself.
     */
    fun establish(socket: SSLSocket, localIdentity: Identity, trustStore: TrustStore): Session {
        socket.startHandshake()
        val peer = Handshake.exchange(socket.inputStream, socket.outputStream, localIdentity)
        val presented = socket.session.peerCertificates.first() as X509Certificate
        val trust = trustStore.evaluate(peer.deviceId, presented)
        val negotiated = Handshake.negotiate(localIdentity, peer)
        return Session(peer, negotiated, trust)
    }

    /**
     * Pairing-aware establishment (PROTOCOL.md §5–§6). Completes the TLS handshake, exchanges
     * `Identity`, and evaluates the presented leaf cert under the peer's `device_id`:
     * - **pinned & DER matches** → [Established.Ready] (existing reconnect path, no pairing).
     * - **unpinned** or **pinned & DER differs** → [Established.NeedsPairing]; the caller drives
     *   `pending.confirm()` / `pending.reject()`. The dialer (TLS client) is the pairing initiator,
     *   the accepter is the responder. An identity-changed responder rejects with `IDENTITY_CHANGED`.
     *
     * `token` + `expectedFingerprint` (QR path, initiator side — the scanned token and `fp`;
     * the fingerprint is verified against the presented leaf before any auto-pin),
     * `tokenPolicy` (QR displayed, responder side) and
     * `rateLimiter` are forwarded to [Pairing]. `PAIRING_TIMEOUT` is applied as the socket read
     * timeout for the duration of the attempt.
     */
    fun establishOrPair(
        socket: SSLSocket,
        localDevice: DeviceIdentity,
        localIdentity: Identity,
        trustStore: TrustStore,
        token: ByteArray? = null,
        expectedFingerprint: String? = null,
        tokenPolicy: TokenPolicy? = null,
        rateLimiter: RateLimiter? = null,
    ): Established {
        socket.startHandshake()
        val peer = Handshake.exchange(socket.inputStream, socket.outputStream, localIdentity)
        val presented = socket.session.peerCertificates.first() as X509Certificate
        val negotiated = Handshake.negotiate(localIdentity, peer)
        val trust = trustStore.evaluate(peer.deviceId, presented)
        if (trust == Trust.TRUSTED) {
            return Established.Ready(Session(peer, negotiated, trust))
        }
        val peerLeafDer = presented.encoded
        socket.soTimeout = Pairing.PAIRING_TIMEOUT_MS.toInt()
        val pending = if (socket.useClientMode) {
            Pairing.initiator(
                socket.inputStream, socket.outputStream, localDevice, peerLeafDer, peer.deviceId,
                trustStore, token = token, expectedFingerprint = expectedFingerprint,
            )
        } else {
            Pairing.responder(
                socket.inputStream, socket.outputStream, localDevice, peerLeafDer, peer.deviceId,
                trustStore, tokenPolicy = tokenPolicy, rateLimiter = rateLimiter,
            )
        }
        return Established.NeedsPairing(peer, negotiated, pending)
    }
}
