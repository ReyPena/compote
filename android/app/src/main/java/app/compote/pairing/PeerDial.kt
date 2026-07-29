package app.compote.pairing

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import app.compote.transport.Connection
import app.compote.transport.DeviceIdentity
import app.compote.transport.Established
import app.compote.transport.PairingResult
import app.compote.transport.PendingPairing
import app.compote.transport.PinningTrustManager
import app.compote.transport.QrToken
import app.compote.transport.Tls
import app.compote.transport.TrustStore
import java.io.IOException
import java.net.InetSocketAddress
import javax.net.ssl.SSLSocket

/** Result of dialing a peer: either a human SAS decision is needed, or the attempt already resolved. */
sealed interface ConnectOutcome {
    /** SAS path: the [pending] carries the real derived code; the caller drives confirm/reject. */
    data class NeedsConfirm(val pending: PendingPairing) : ConnectOutcome

    /** Already resolved before any human decision (reconnect = already TRUSTED, or identity-changed). */
    data class Resolved(val result: PairingResult) : ConnectOutcome
}

/**
 * The REAL network dialer — the production initiator path (replaces the in-process loopback dial).
 * Opens a genuine `SSLSocket` from [Tls.sslContext] (TLS 1.3, the app's persistent identity + a
 * [PinningTrustManager]) to a resolved / QR / manual-IP endpoint, then runs
 * [Connection.establishOrPair] as INITIATOR. Two shapes:
 *  - [sas]: SAS pairing — returns [ConnectOutcome.NeedsConfirm] holding the live socket's
 *    [PendingPairing]; the socket stays OPEN until the caller drives `confirm()`/`reject()`.
 *  - [qr]: QR pairing — resolves synchronously (no human step) and always closes the socket.
 *
 * Bounded I/O + cancel: the connect gets [connectTimeoutMs]; the TLS handshake + Identity exchange
 * get [handshakeTimeoutMs] as `soTimeout` (raised to `PAIRING_TIMEOUT_MS` by `establishOrPair` for the
 * pairing exchange). [cancel] closes the socket from any thread, unblocking a stalled dial/handshake
 * on the I/O thread with no hung thread and no leak. A single dialer serves ONE attempt.
 */
class PeerDial(
    private val identity: DeviceIdentity,
    private val store: TrustStore,
    private val connectTimeoutMs: Int = CONNECT_TIMEOUT_MS,
    private val handshakeTimeoutMs: Int = HANDSHAKE_TIMEOUT_MS,
) {
    @Volatile private var socket: SSLSocket? = null
    @Volatile private var cancelled = false

    private fun localIdentity(): Identity =
        Identity.newBuilder()
            .setDeviceId(identity.deviceId)
            .setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1)
            .addAllIncomingCapabilities(listOf("compote.pairing"))
            .addAllOutgoingCapabilities(listOf("compote.pairing"))
            .build()

    /** Opens + connects a TLS 1.3 socket with a bounded connect timeout, honoring [cancel]. */
    private fun connect(host: String, port: Int, expectedDeviceId: String?): SSLSocket {
        val ctx = Tls.sslContext(identity, PinningTrustManager(store, expectedDeviceId))
        val s = (ctx.socketFactory.createSocket() as SSLSocket).apply {
            enabledProtocols = arrayOf("TLSv1.3")
        }
        socket = s // publish BEFORE the blocking connect so cancel() can tear it down
        if (cancelled) { runCatching { s.close() }; throw IOException("dial cancelled") }
        s.connect(InetSocketAddress(host, port), connectTimeoutMs)
        s.soTimeout = handshakeTimeoutMs
        if (cancelled) { runCatching { s.close() }; throw IOException("dial cancelled") }
        return s
    }

    /**
     * SAS initiator. Returns [ConnectOutcome.NeedsConfirm] with the live [PendingPairing] (socket kept
     * open for the confirm/reject exchange), or [ConnectOutcome.Resolved] when the transport resolves
     * before any human decision (an already-TRUSTED reconnect, or an identity-changed peer). On a
     * thrown handshake/socket error the socket is closed and the error propagated.
     */
    fun sas(host: String, port: Int): ConnectOutcome {
        val s = connect(host, port, expectedDeviceId = null)
        return try {
            when (val est = Connection.establishOrPair(s, identity, localIdentity(), store)) {
                is Established.NeedsPairing -> ConnectOutcome.NeedsConfirm(est.pending)
                is Established.Ready -> {
                    closeQuietly(s)
                    ConnectOutcome.Resolved(PairingResult.PINNED)
                }
            }
        } catch (t: Throwable) {
            closeQuietly(s)
            throw t
        }
    }

    /**
     * QR initiator (PROTOCOL.md §5.2). Dials [token]'s endpoint and runs the token+fingerprint
     * exchange to a terminal [PairingResult]; the transport fails closed on a fingerprint mismatch
     * (no pin) so the QR path never false-pins. The socket is ALWAYS closed before returning.
     */
    fun qr(token: QrToken): PairingResult {
        val s = connect(token.host, token.port, expectedDeviceId = token.deviceId)
        return try {
            when (val est = Connection.establishOrPair(
                s, identity, localIdentity(), store,
                token = token.token, expectedFingerprint = token.fingerprint,
            )) {
                is Established.NeedsPairing -> est.pending.let { it.result ?: it.confirm() }
                is Established.Ready -> PairingResult.PINNED
            }
        } finally {
            closeQuietly(s)
        }
    }

    /** Tears the dial down from any thread: closes the socket, unblocking a stalled I/O thread. */
    fun cancel() {
        cancelled = true
        socket?.let { closeQuietly(it) }
    }

    /**
     * Closes an [SSLSocket] without hanging. A plain TLS close does a *duplex* close — it drains the
     * peer's inbound `close_notify`, blocking up to the socket's [soTimeout] (which
     * `establishOrPair` raised to the 120s pairing budget). We drop that to a short bound first so a
     * finished pair tears down promptly instead of parking the I/O thread reading a close that may
     * never come.
     */
    private fun closeQuietly(s: SSLSocket) {
        runCatching { s.soTimeout = CLOSE_TIMEOUT_MS }
        runCatching { s.close() }
    }

    companion object {
        /** Bounded connect (task §3): a dead endpoint fails fast instead of hanging the I/O thread. */
        const val CONNECT_TIMEOUT_MS: Int = 10_000

        /** Bounded TLS handshake + Identity exchange read; the pairing exchange itself uses 120s. */
        const val HANDSHAKE_TIMEOUT_MS: Int = 15_000

        /** Upper bound on a TLS duplex close's inbound `close_notify` drain (avoids a parked close). */
        const val CLOSE_TIMEOUT_MS: Int = 500
    }
}
