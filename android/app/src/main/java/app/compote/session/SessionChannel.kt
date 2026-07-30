package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.transport.FrameStream
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.atomic.AtomicBoolean

/**
 * A persistent, post-pairing control channel over a kept-open frame stream. Owns a single reader
 * thread that blocks on [FrameStream.read] and demuxes every inbound [Envelope] through the
 * [PacketRouter] / [PluginRegistry] (unknown/unowned body cases are ignored — forward compatible).
 * The app pushes outbound envelopes with [send] (serialized on the output stream). A clean EOF or any
 * read/write error fires [onDropped] exactly once and closes the channel, so the caller can flip to
 * paired-offline and (optionally) reconnect.
 *
 * Android-free (plain streams + a [close] lambda), so a socket-pair test can drive a real frame
 * exchange on the JVM. Thread-safe: [send] and [close] may be called from any thread; [onDropped] is
 * invoked at most once, never re-entrantly from within [close].
 */
class SessionChannel(
    private val input: InputStream,
    private val output: OutputStream,
    val negotiated: Set<String>,
    registry: PluginRegistry,
    private val peerDeviceId: String,
    private val onClose: () -> Unit = {},
    private val onDropped: () -> Unit = {},
) {
    private val router = PacketRouter(registry)
    private val closed = AtomicBoolean(false)
    private val droppedFired = AtomicBoolean(false)
    private val outputLock = Any()
    private var reader: Thread? = null

    private val context = object : PluginContext {
        override val deviceId: String = peerDeviceId
        override fun send(envelope: Envelope) = this@SessionChannel.send(envelope)
    }

    /** Starts the reader thread. Call once. */
    fun start() {
        val t = Thread({ runReader() }, "session-reader-$peerDeviceId").apply { isDaemon = true }
        reader = t
        t.start()
    }

    private fun runReader() {
        try {
            while (!closed.get()) {
                val env = FrameStream.read(input) ?: break // clean EOF at a frame boundary
                router.route(env, context)
            }
        } catch (_: Throwable) {
            // socket error / EOF mid-frame / interrupted read → treated as a drop below
        } finally {
            drop()
        }
    }

    /** Serialized outbound write. No-op after [close]; a write error triggers a drop. */
    fun send(envelope: Envelope) {
        if (closed.get()) return
        try {
            synchronized(outputLock) { FrameStream.write(output, envelope) }
        } catch (_: Throwable) {
            drop()
        }
    }

    /** True while the channel is live (reader running, socket open). */
    val isOpen: Boolean get() = !closed.get()

    /** Drop path: fire [onDropped] once, then tear down. Reachable from the reader or a failed send. */
    private fun drop() {
        val firstDrop = droppedFired.compareAndSet(false, true)
        closeInternal()
        if (firstDrop) runCatching { onDropped() }
    }

    /**
     * Idempotent teardown initiated by the app (Disconnect / onCleared). Does NOT fire [onDropped]
     * (an intentional disconnect is not a liveness drop). Closes the underlying stream and joins the
     * reader.
     */
    fun close() {
        droppedFired.set(true) // suppress a spurious drop from the reader unblocking on close
        closeInternal()
    }

    private fun closeInternal() {
        if (!closed.compareAndSet(false, true)) return
        runCatching { onClose() } // closes the socket → unblocks a parked reader
        reader?.takeIf { it != Thread.currentThread() }?.let { runCatching { it.join(1_000) } }
    }
}
