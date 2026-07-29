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
 * In-process loopback pairing harness — the "no-Mac strategy" from the plan. Reuses the
 * [app.compote.TransportSelfTest] mutual-TLS-over-127.0.0.1 pattern, but drives the pairing-aware
 * [Connection.establishOrPair] on both ends with EMPTY trust stores (genuine first-contact TOFU).
 *
 * The app is the real INITIATOR (dialer / TLS client); a second [DeviceIdentity] plays the Mac as
 * the RESPONDER (accepter) on a background thread and auto-confirms — it is the stand-in for the
 * human on the Mac. Because the protocol is commit-then-reveal, the responder's
 * `establishOrPair` blocks reading the initiator's reveal until the user taps Confirm on the phone,
 * so the initiator confirms FIRST and the responder confirms SECOND, exactly as the real flow.
 *
 * The SAS surfaced to the UI is therefore the REAL derived code, and [responderSas] lets a test
 * assert both sides derived the identical string.
 */
class LoopbackPairing(val macName: String = "MacBook Pro") {
    private val initiator = DeviceIdentity.generate(deviceId = "compote-phone")
    private val responder = DeviceIdentity.generate(deviceId = "loopback-mac")
    private val initiatorStore = InMemoryTrustStore()
    private val responderStore = InMemoryTrustStore()

    private var serverSocket: SSLServerSocket? = null
    @Volatile private var initiatorSocket: SSLSocket? = null
    @Volatile private var acceptedSocket: SSLSocket? = null
    @Volatile private var responderThread: Thread? = null
    private var port: Int = 0
    private val closed = AtomicBoolean(false)

    /** The responder's (Mac's) independently-derived SAS; completes once the initiator has revealed. */
    val responderSas: CompletableFuture<String> = CompletableFuture()

    /** The responder's final pairing result (auto-confirmed). */
    val responderResult: CompletableFuture<PairingResult> = CompletableFuture()

    /** True once the initiator has pinned the responder (its store holds the peer cert). */
    val initiatorPinned: Boolean
        get() = initiatorStore.pinned(responder.deviceId) != null

    private fun identity(d: DeviceIdentity): Identity =
        Identity.newBuilder()
            .setDeviceId(d.deviceId)
            .setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1)
            .addAllIncomingCapabilities(listOf("compote.pairing"))
            .addAllOutgoingCapabilities(listOf("compote.pairing"))
            .build()

    /**
     * Binds the responder's TLS server socket on loopback and starts the accept/pair/auto-confirm
     * loop on a background thread. Returns immediately; safe to call before [connectInitiator].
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
                val accepted = (ss.accept() as SSLSocket).apply { enabledProtocols = arrayOf("TLSv1.3") }
                acceptedSocket = accepted // stored so close() can tear it down on every path
                when (val est = Connection.establishOrPair(accepted, responder, identity(responder), responderStore)) {
                    is Established.NeedsPairing -> {
                        // Available only after the initiator revealed (i.e. the phone confirmed).
                        responderSas.complete(est.pending.sasCode ?: "")
                        // Stand-in for the human on the Mac: confirm second.
                        responderResult.complete(est.pending.confirm())
                    }
                    is Established.Ready -> responderResult.complete(PairingResult.PINNED)
                }
            } catch (t: Throwable) {
                if (!responderSas.isDone) responderSas.completeExceptionally(t)
                responderResult.completeExceptionally(t)
            }
        }
    }

    /**
     * Dials the responder and runs the initiator half of the handshake up to the human decision.
     * MUST run off the main thread (real socket I/O). Returns the [PendingPairing] whose `sasCode`
     * is the real derived SAS for the UI; the caller drives `confirm()`/`reject()`.
     */
    fun connectInitiator(): PendingPairing {
        val ctx = Tls.sslContext(initiator, PinningTrustManager(initiatorStore, responder.deviceId))
        val socket = (ctx.socketFactory.createSocket("127.0.0.1", port) as SSLSocket).apply {
            enabledProtocols = arrayOf("TLSv1.3")
        }
        initiatorSocket = socket
        val est = Connection.establishOrPair(socket, initiator, identity(initiator), initiatorStore)
        return (est as Established.NeedsPairing).pending
    }

    /**
     * Idempotent teardown. Closes the initiator socket, the accepted responder socket, and the
     * server socket (closing the server unblocks a pending `accept()`; closing the accepted socket
     * unblocks the responder's `establishOrPair` read), then joins the responder thread with a
     * bounded timeout so threads/sockets don't accumulate across cancel/retry cycles.
     */
    fun close() {
        if (!closed.compareAndSet(false, true)) return
        runCatching { initiatorSocket?.close() }
        runCatching { acceptedSocket?.close() }
        runCatching { serverSocket?.close() }
        responderThread?.let { t -> runCatching { t.join(2000) } }
        responderThread = null
    }
}
