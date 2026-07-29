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
import app.compote.transport.Tls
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
 */
enum class LoopbackOutcome { PIN, REJECT, TIMEOUT, IDENTITY_CHANGED, NO_PEER }

/** Result of dialing the loopback responder: either a human decision is needed, or it resolved. */
sealed interface ConnectOutcome {
    /** SAS path: the [pending] carries the real derived code; the caller drives confirm/reject. */
    data class NeedsConfirm(val pending: PendingPairing) : ConnectOutcome

    /** Already resolved before any human decision (e.g. identity-changed rejected at TLS). */
    data class Resolved(val result: PairingResult) : ConnectOutcome
}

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

    /** The responder's device_id — the key the initiator pins/unpins under. */
    val peerDeviceId: String get() = responder.deviceId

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
                when (val est = Connection.establishOrPair(accepted, responder, identity(responder), responderStore)) {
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
        runCatching { initiatorSocket?.close() }
        runCatching { acceptedSocket?.close() }
        runCatching { serverSocket?.close() }
        responderThread?.let { t -> runCatching { t.join(2000) } }
        responderThread = null
    }
}
