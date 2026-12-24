package app.compote.pairing

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import app.compote.transport.Connection
import app.compote.transport.DeviceIdentity
import app.compote.transport.Established
import app.compote.transport.InMemoryTrustStore
import app.compote.transport.PairingResult
import app.compote.transport.PendingPairing
import app.compote.transport.PinningTrustManager
import app.compote.transport.QrToken
import app.compote.transport.QrTokenPolicy
import app.compote.transport.Tls
import java.security.SecureRandom
import java.util.concurrent.CompletableFuture
import java.util.concurrent.atomic.AtomicBoolean
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import kotlin.concurrent.thread

/**
 * Selectable outcome for the loopback responder — the DEBUG affordance that makes every failure /
 * recovery path (Task 2) reachable on-device without a real Mac. The production/happy path is
 * always [PIN]; the others are only ever selected from the developer "pairing scenarios" route.
 *
 * - [PIN]              — responder auto-confirms → both sides `PINNED` (the happy path).
 * - [REJECT]           — responder rejects after the phone confirms → `REJECTED_BY_PEER` → FR.
 * - [TIMEOUT]          — responder accepts then parks (never handshakes) so the initiator stalls;
 *                        the ViewModel's watchdog fires → F1. No socket read completes.
 * - [IDENTITY_CHANGED] — a stale cert is pre-pinned under the responder's device_id, then a fresh
 *                        cert is presented → the initiator's pinning TLS layer rejects → F3.
 * - [NO_PEER]          — handled entirely by the ViewModel (no responder is ever started) so
 *                        discovery stays empty → the troubleshooter (T).
 * - [QR_PIN]           — QR happy path: the responder runs a [QrTokenPolicy] that accepts the
 *                        injected one-time token, and the injected `fp` matches the presented leaf →
 *                        the initiator auto-pins with NO digit compare → A7.
 * - [QR_FINGERPRINT_MISMATCH] — QR mismatch: the injected `fp` is a DIFFERENT cert's fingerprint, so
 *                        the initiator fails closed (`FINGERPRINT_MISMATCH`) before sending anything;
 *                        no pin is written on either side → FR.
 */
enum class LoopbackOutcome { PIN, REJECT, TIMEOUT, IDENTITY_CHANGED, NO_PEER, QR_PIN, QR_FINGERPRINT_MISMATCH }

// ConnectOutcome now lives in PeerDial.kt (shared by the real dialer and this loopback harness).

/**
 * In-process loopback pairing harness — the "no-Mac strategy" from the plan. Reuses the
 * [app.compote.TransportSelfTest] mutual-TLS-over-127.0.0.1 pattern, but drives the pairing-aware
 * [Connection.establishOrPair] on both ends. The app is the real INITIATOR (dialer / TLS client); a
 * second [DeviceIdentity] plays the Mac as the RESPONDER on a background thread.
 *
 * [outcome] selects how the responder behaves so each failure/recovery screen is reachable. The
 * initiator's [initiatorStore] is injectable + observable so a caller can (a) pre-pin a stale
 * identity for [LoopbackOutcome.IDENTITY_CHANGED] and (b) verify that F3 "Forget & pair again"
 * actually removes the pin and that a subsequent pair re-pins the fresh cert.
 *
 * Teardown ([close]) is idempotent and joins the responder thread on EVERY outcome path (including
 * the parked TIMEOUT thread, which it interrupts), so no socket/thread accumulates across
 * cancel / retry / scenario-switch cycles.
 */
class LoopbackPairing(
    val macName: String = "MacBook Pro",
    private val outcome: LoopbackOutcome = LoopbackOutcome.PIN,
    val initiatorStore: InMemoryTrustStore = InMemoryTrustStore(),
) {
    private val initiator = DeviceIdentity.generate(deviceId = "compote-phone")
    private val responder = DeviceIdentity.generate(deviceId = "loopback-mac")
    private val responderStore = InMemoryTrustStore()

    private val qrPath = outcome == LoopbackOutcome.QR_PIN || outcome == LoopbackOutcome.QR_FINGERPRINT_MISMATCH

    /** The injected one-time QR token; the responder's [QrTokenPolicy] accepts exactly this token. */
    private val qrToken: ByteArray = ByteArray(QrToken.TOKEN_LEN).also { SecureRandom().nextBytes(it) }

    /**
     * The cert DER whose SHA-256 the QR `fp` encodes. On [LoopbackOutcome.QR_PIN] it is the
     * responder's real leaf (fp matches the presented cert → pins). On
     * [LoopbackOutcome.QR_FINGERPRINT_MISMATCH] it is a DIFFERENT throwaway leaf (fp will NOT match
     * the presented cert → the initiator fails closed with `FINGERPRINT_MISMATCH`).
     */
    private val qrFpCertDer: ByteArray =
        if (outcome == LoopbackOutcome.QR_FINGERPRINT_MISMATCH) {
            DeviceIdentity.generate(deviceId = "impostor").certificate.encoded
        } else {
            responder.certificate.encoded
        }

    /** The responder's device_id — the key the initiator pins/unpins under. */
    val peerDeviceId: String get() = responder.deviceId

    /** The bound loopback port (valid after [startResponder]); lets the REAL [PeerDial] dial it. */
    val boundPort: Int get() = port

    /** The responder's leaf cert DER — for building a QR `fp` a [PeerDial.qr] can verify. */
    val responderCertDer: ByteArray get() = responder.certificate.encoded

    private var serverSocket: SSLServerSocket? = null
    @Volatile private var initiatorSocket: SSLSocket? = null
    @Volatile private var acceptedSocket: SSLSocket? = null
    @Volatile private var responderThread: Thread? = null
    private var port: Int = 0
    private val closed = AtomicBoolean(false)

    /** The responder's (Mac's) independently-derived SAS; completes once the initiator has revealed. */
    val responderSas: CompletableFuture<String> = CompletableFuture()

    /** The responder's final pairing result (auto-confirmed / auto-rejected per [outcome]). */
    val responderResult: CompletableFuture<PairingResult> = CompletableFuture()

    /** True once the initiator has pinned the responder (its store holds a cert for the peer id). */
    val initiatorPinned: Boolean
        get() = initiatorStore.pinned(responder.deviceId) != null

    init {
        // IDENTITY_CHANGED fixture: the phone "paired with this Mac before" — a DIFFERENT leaf is
        // pinned under the same device_id, so the fresh cert the responder presents evaluates CHANGED.
        if (outcome == LoopbackOutcome.IDENTITY_CHANGED) {
            val stale = DeviceIdentity.generate(deviceId = responder.deviceId).certificate
            initiatorStore.pin(responder.deviceId, stale)
        }
    }

    private fun identity(d: DeviceIdentity): Identity =
        Identity.newBuilder()
            .setDeviceId(d.deviceId)
            .setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1)
            .addAllIncomingCapabilities(listOf("compote.pairing"))
            .addAllOutgoingCapabilities(listOf("compote.pairing"))
            .build()

    /**
     * Binds the responder's TLS server socket on loopback and starts the accept/pair loop on a
     * background thread. Returns immediately; safe to call before [connectInitiator]. Never called
     * for [LoopbackOutcome.NO_PEER] (that path keeps discovery empty from the ViewModel).
     */
    fun startResponder() {
        val ctx = Tls.sslContext(responder, PinningTrustManager(responderStore, expectedDeviceId = null))
        val ss = (ctx.serverSocketFactory.createServerSocket(0) as SSLServerSocket).apply {
            needClientAuth = true
            enabledProtocols = arrayOf("TLSv1.3")
            soTimeout = 120_000
        }
        serverSocket = ss
        port = ss.localPort
        responderThread = thread(name = "loopback-responder", isDaemon = true) {
            try {
                val accepted = (ss.accept() as SSLSocket)
                acceptedSocket = accepted // stored so close() can tear it down on every path
                if (outcome == LoopbackOutcome.TIMEOUT) {
                    // Park without handshaking: the initiator's startHandshake stalls, and the
                    // ViewModel's pairing watchdog fires F1. close() interrupts this sleep.
                    runCatching { Thread.sleep(Long.MAX_VALUE) }
                    return@thread
                }
                accepted.enabledProtocols = arrayOf("TLSv1.3")
                // QR modes: the responder validates the scanned one-time token via its TokenPolicy.
                val policy = if (qrPath) QrTokenPolicy(qrToken, Long.MAX_VALUE) else null
                when (
                    val est = Connection.establishOrPair(
                        accepted, responder, identity(responder), responderStore, tokenPolicy = policy,
                    )
                ) {
                    is Established.NeedsPairing -> {
                        // Available only after the initiator revealed (i.e. the phone confirmed).
                        responderSas.complete(est.pending.sasCode ?: "")
                        // Stand-in for the human on the Mac: confirm second, or reject on demand.
                        val res = if (outcome == LoopbackOutcome.REJECT) {
                            est.pending.reject()
                        } else {
                            est.pending.confirm()
                        }
                        responderResult.complete(res)
                    }
                    is Established.Ready -> responderResult.complete(PairingResult.PINNED)
                }
            } catch (t: Throwable) {
                if (!responderSas.isDone) responderSas.completeExceptionally(t)
                if (!responderResult.isDone) responderResult.completeExceptionally(t)
            }
        }
    }

    /**
     * Builds the `compote://pair?...` URI a real Mac would render, from the running responder's
     * identity + the bound loopback endpoint + the injected one-time token. [startResponder] MUST
     * have been called first (the port is only known after the bind). This is the payload the dev
     * inject feeds — unchanged — to the SAME `QrToken.parse` → dial path a real camera scan uses;
     * only the camera bitmap decode is bypassed. The `fp` is derived from [qrFpCertDer], so the
     * mismatch mode encodes a fingerprint that will NOT match the presented leaf.
     */
    fun qrUri(): String =
        QrToken.build(host = "127.0.0.1", port = port, deviceId = responder.deviceId, certDer = qrFpCertDer, token = qrToken)

    /**
     * Dials the responder and runs the initiator half of the handshake up to the human decision.
     * MUST run off the main thread (real socket I/O). Returns [ConnectOutcome.NeedsConfirm] with the
     * [PendingPairing] whose `sasCode` is the real derived SAS, or [ConnectOutcome.Resolved] when the
     * attempt resolves before any human decision (identity-changed → rejected at the pinning TLS
     * layer, surfaced as [PairingResult.IDENTITY_CHANGED] rather than a raw TLS error).
     */
    fun connectInitiator(): ConnectOutcome {
        val ctx = Tls.sslContext(initiator, PinningTrustManager(initiatorStore, responder.deviceId))
        val socket = (ctx.socketFactory.createSocket("127.0.0.1", port) as SSLSocket).apply {
            enabledProtocols = arrayOf("TLSv1.3")
        }
        initiatorSocket = socket
        return try {
            val est = Connection.establishOrPair(socket, initiator, identity(initiator), initiatorStore)
            ConnectOutcome.NeedsConfirm((est as Established.NeedsPairing).pending)
        } catch (t: Throwable) {
            // A pre-existing pin under this device_id + a failed handshake == the pinned identity
            // changed (the TLS PinningTrustManager rejected the fresh leaf). Surface it as the
            // domain outcome, never a raw TLS error (design §5.3/§7.1). Otherwise re-throw.
            if (initiatorStore.pinned(responder.deviceId) != null) {
                runCatching { socket.close() }
                ConnectOutcome.Resolved(PairingResult.IDENTITY_CHANGED)
            } else {
                throw t
            }
        }
    }

    /**
     * Idempotent teardown. Interrupts the responder thread (unblocks the parked TIMEOUT sleep),
     * closes the initiator socket, the accepted responder socket, and the server socket (closing
     * the server unblocks a pending `accept()`; closing the accepted socket unblocks the responder's
     * `establishOrPair` read), then joins the responder thread with a bounded timeout so
     * threads/sockets don't accumulate across cancel/retry/scenario cycles.
     */
    fun close() {
        if (!closed.compareAndSet(false, true)) return
        responderThread?.interrupt()
        closeQuietly(initiatorSocket)
        closeQuietly(acceptedSocket)
        runCatching { serverSocket?.close() }
        responderThread?.let { t -> runCatching { t.join(2000) } }
        responderThread = null
    }

    /** A TLS close waits for the peer's `close_notify` up to `soTimeout` (120 s here): bound it first. */
    private fun closeQuietly(socket: SSLSocket?) {
        runCatching { socket?.soTimeout = PeerDial.CLOSE_TIMEOUT_MS }
        runCatching { socket?.close() }
    }
}
