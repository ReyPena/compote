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
    private val localIdentity: Identity = defaultLocalIdentity(identity.deviceId),
    private val connectTimeoutMs: Int = CONNECT_TIMEOUT_MS,
    private val handshakeTimeoutMs: Int = HANDSHAKE_TIMEOUT_MS,
) {
    @Volatile private var socket: SSLSocket? = null
    @Volatile private var cancelled = false

    /** True once [detachSocket] handed the live socket to a session; keeps [cancel] from closing it. */
    @Volatile private var detached = false

    /** Capabilities negotiated at the handshake (usable in at least one direction); null until dialed. */
    @Volatile var negotiated: Set<String>? = null
        private set

    /** The peer's exchanged [Identity] (display name / maker / model); null until dialed. */
    @Volatile var peerIdentity: Identity? = null
        private set

    private fun localIdentity(): Identity = localIdentity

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
     * before any human decision (an already-TRUSTED reconnect: the socket stays open for the session,
     * so take it with [detachSocket] or close it with [cancel]). On a thrown handshake/socket error the socket is closed and the error propagated.
     */
    fun sas(host: String, port: Int): ConnectOutcome {
        val s = connect(host, port, expectedDeviceId = null)
        return try {
            when (val est = Connection.establishOrPair(s, identity, localIdentity(), store)) {
                is Established.NeedsPairing -> {
                    negotiated = est.negotiated
                    peerIdentity = est.peer
                    ConnectOutcome.NeedsConfirm(est.pending)
                }
                is Established.Ready -> {
                    negotiated = est.session.negotiated
                    peerIdentity = est.session.peer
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
    fun qr(token: QrToken, keepOpen: Boolean = false): PairingResult {
        val s = connect(token.host, token.port, expectedDeviceId = token.deviceId)
        var pinned = false
        return try {
            val result = when (val est = Connection.establishOrPair(
                s, identity, localIdentity(), store,
                token = token.token, expectedFingerprint = token.fingerprint,
            )) {
                is Established.NeedsPairing -> {
                    negotiated = est.negotiated
                    peerIdentity = est.peer
                    est.pending.let { it.result ?: it.confirm() }
                }
                is Established.Ready -> {
                    negotiated = est.session.negotiated
                    peerIdentity = est.session.peer
                    PairingResult.PINNED
                }
            }
            pinned = result == PairingResult.PINNED
            result
        } finally {
            // On a session-bound QR pair the socket is KEPT OPEN for the caller to [detachSocket].
            if (!(keepOpen && pinned)) closeQuietly(s)
        }
    }

    /**
     * Hands the still-open, post-pairing socket to a persistent session. The dialer relinquishes
     * ownership (so a later [cancel]/close won't tear the session's socket down) and returns it, or
     * null if no live socket is available.
     *
     * Sets a FINITE read [SESSION_READ_IDLE_MS] `soTimeout` (P1-2 liveness), NOT 0/infinite: with a
     * 25 s keepalive in each direction the session sees a frame well inside this window, so a normal
     * quiet gap never trips it — but a half-open drop (Wi-Fi gone, no TCP RST) surfaces the dead link
     * as a `SocketTimeoutException` on the reader within the idle-deadline (→ drop → paired-offline +
     * reconnect) instead of the read blocking for minutes.
     */
    fun detachSocket(): SSLSocket? {
        val s = socket ?: return null
        detached = true
        runCatching { s.soTimeout = SESSION_READ_IDLE_MS } // finite read idle-deadline for liveness
        return s
    }

    /**
     * Liveness reconnect (task §5). Re-dials an ALREADY-PINNED peer and, iff the transport evaluates
     * it TRUSTED (no re-pairing, no false pin), hands back the kept-open socket for a fresh session.
     * An [Established.NeedsPairing] outcome (unknown / changed identity) is closed and null returned —
     * a reconnect NEVER silently re-pairs. Bounded by the connect + handshake timeouts.
     */
    fun reconnect(host: String, port: Int, expectedDeviceId: String): SSLSocket? {
        val s = connect(host, port, expectedDeviceId = expectedDeviceId)
        return try {
            when (val est = Connection.establishOrPair(s, identity, localIdentity(), store)) {
                is Established.Ready -> {
                    negotiated = est.session.negotiated
                    peerIdentity = est.session.peer
                    detached = true
                    runCatching { s.soTimeout = SESSION_READ_IDLE_MS } // finite read idle-deadline (P1-2)
                    s
                }
                is Established.NeedsPairing -> { closeQuietly(s); null }
            }
        } catch (t: Throwable) {
            closeQuietly(s)
            null
        }
    }

    /** Tears the dial down from any thread: closes the socket, unblocking a stalled I/O thread. */
    fun cancel() {
        cancelled = true
        if (!detached) socket?.let { closeQuietly(it) }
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
        /** Minimal fallback [Identity] (pairing-only caps) used when the caller passes none — keeps
         *  the transport tests that construct a bare [PeerDial] working; production passes a populated
         *  Identity (name / maker / model / battery cap) via the constructor. */
        fun defaultLocalIdentity(deviceId: String): Identity =
            Identity.newBuilder()
                .setDeviceId(deviceId)
                .setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
                .setProtocolVersion(1)
                .addAllIncomingCapabilities(listOf("compote.pairing"))
                .addAllOutgoingCapabilities(listOf("compote.pairing"))
                .build()

        /** Bounded connect (task §3): a dead endpoint fails fast instead of hanging the I/O thread. */
        const val CONNECT_TIMEOUT_MS: Int = 10_000

        /** Bounded TLS handshake + Identity exchange read; the pairing exchange itself uses 120s. */
        const val HANDSHAKE_TIMEOUT_MS: Int = 15_000

        /** Upper bound on a TLS duplex close's inbound `close_notify` drain (avoids a parked close). */
        const val CLOSE_TIMEOUT_MS: Int = 500

        /**
         * Read idle-deadline (P1-2) for the persistent session socket: ~2.4× the 25 s keepalive, so a
         * live-but-quiet link never false-trips, but a half-open drop surfaces (as a
         * `SocketTimeoutException` on the reader) within ≤60 s instead of blocking for minutes.
         */
        const val SESSION_READ_IDLE_MS: Int = 60_000
    }
}
