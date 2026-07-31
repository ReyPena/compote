package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.transport.FrameStream
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean

/**
 * A persistent, post-pairing control channel over a kept-open frame stream. Owns a single reader
 * thread that blocks on [FrameStream.read] and demuxes every inbound [Envelope] through the
 * [PacketRouter] / [PluginRegistry] (unknown/unowned body cases are ignored — forward compatible).
 * The app pushes outbound envelopes with [send], which NEVER performs the socket write on the caller's
 * thread: a dedicated single writer thread owns the [OutputStream] and drains a bounded FIFO queue, so
 * a call from the Android main thread can't hit `NetworkOnMainThreadException` (StrictMode) and can't
 * block on a slow/dead peer. A clean EOF or any read/write error fires [onDropped] exactly once and
 * closes the channel, so the caller can flip to paired-offline and (optionally) reconnect.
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
    private var reader: Thread? = null
    private var writer: Thread? = null

    /**
     * Bounded FIFO of outbound frames drained by the single writer thread. Bounded so a stalled peer
     * (write blocks) applies backpressure instead of growing unboundedly; overflow is treated as a
     * liveness failure (see [send]). The writer is unblocked on shutdown by interrupting its thread.
     */
    private val outbox = LinkedBlockingQueue<Envelope>(OUTBOX_CAPACITY)

    private val context = object : PluginContext {
        override val deviceId: String = peerDeviceId
        override fun send(envelope: Envelope) = this@SessionChannel.send(envelope)
    }

    /** Starts the reader and writer threads. Call once. */
    fun start() {
        val w = Thread({ runWriter() }, "session-writer-$peerDeviceId").apply { isDaemon = true }
        writer = w
        w.start()
        val r = Thread({ runReader() }, "session-reader-$peerDeviceId").apply { isDaemon = true }
        reader = r
        r.start()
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

    /**
     * Enqueue an outbound frame for the writer thread and return immediately — the blocking socket write
     * NEVER runs on the caller's thread (critical: the first post-pair send happens on the Android main
     * thread). No-op after [close]. If the bounded [outbox] is full the peer isn't draining, so this is
     * treated as a liveness failure and triggers a [drop].
     */
    fun send(envelope: Envelope) {
        if (closed.get()) return
        if (!outbox.offer(envelope)) drop() // queue full -> stalled/dead peer -> drop, never block caller
    }

    /** Single-owner writer loop: drains [outbox] and serializes frames onto [output]. */
    private fun runWriter() {
        try {
            while (!closed.get()) {
                val env = outbox.take() // blocks until a frame is queued (or interrupted on shutdown)
                FrameStream.write(output, env)
            }
        } catch (_: InterruptedException) {
            // shutdown signal — fall through to teardown
        } catch (_: Throwable) {
            drop() // a socket write failed -> liveness drop, initiated off the caller's thread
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
        runCatching { onClose() } // closes the socket → unblocks a parked reader / an in-flight write
        val self = Thread.currentThread()
        // Interrupt unblocks the writer parked on an empty outbox.take(); a closed socket already
        // unblocks (with an IOException) a write in flight. Never self-join/interrupt (drop from writer).
        writer?.takeIf { it != self }?.let { runCatching { it.interrupt(); it.join(1_000) } }
        reader?.takeIf { it != self }?.let { runCatching { it.join(1_000) } }
    }

    private companion object {
        /** Outbound queue depth; ample for control frames, small enough to surface a stalled peer fast. */
        const val OUTBOX_CAPACITY = 256
    }
}
