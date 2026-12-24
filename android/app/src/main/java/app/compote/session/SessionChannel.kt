package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import app.compote.transport.FrameStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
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
 * Liveness (P1-2): the channel sends a keepalive `Ping` every [heartbeatIntervalMs] (25 s), matching
 * the Mac's heartbeat so BOTH ends see a frame at least that often. Paired with the finite read
 * `soTimeout` the caller sets on the session socket (see `PeerDial.SESSION_READ_IDLE_MS`, 60 s), a
 * half-open link — a Wi-Fi drop with no TCP RST — surfaces as a `SocketTimeoutException` on the reader
 * within the idle-deadline (→ [onDropped]) instead of the read blocking forever. A blocking socket
 * write is bounded by a [writeDeadlineMs] watchdog: a write that stalls past the deadline (a stuck
 * half-open send) closes the socket → drop, so the writer never parks indefinitely.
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
    private val heartbeatIntervalMs: Long = HEARTBEAT_INTERVAL_MS,
    private val writeDeadlineMs: Long = WRITE_DEADLINE_MS,
) {
    private val router = PacketRouter(registry)
    private val closed = AtomicBoolean(false)
    private val droppedFired = AtomicBoolean(false)
    private var reader: Thread? = null
    private var writer: Thread? = null

    /**
     * Single-thread scheduler for the periodic keepalive [Ping] and the per-write deadline watchdog.
     * Daemon so it never keeps the process alive; shut down in [closeInternal].
     */
    private val scheduler: ScheduledExecutorService =
        Executors.newSingleThreadScheduledExecutor { r ->
            Thread(r, "session-hb-$peerDeviceId").apply { isDaemon = true }
        }

    /**
     * Bounded FIFO of outbound frames drained by the single writer thread. Bounded so a stalled peer
     * (write blocks) applies backpressure instead of growing unboundedly; overflow is treated as a
     * liveness failure (see [send]). The writer is unblocked on shutdown by interrupting its thread.
     */
    private val outbox = LinkedBlockingQueue<Envelope>(OUTBOX_CAPACITY)

    /** Room for file chunks in [outbox]: taken by [sendFileFrame], given back once a chunk is written. */
    private val chunkSlots = Semaphore(MAX_QUEUED_CHUNKS)

    private val context = object : PluginContext {
        override val deviceId: String = peerDeviceId
        override fun send(envelope: Envelope) = this@SessionChannel.send(envelope)
    }

    /** Starts the reader and writer threads and the keepalive heartbeat. Call once. */
    fun start() {
        val w = Thread({ runWriter() }, "session-writer-$peerDeviceId").apply { isDaemon = true }
        writer = w
        w.start()
        val r = Thread({ runReader() }, "session-reader-$peerDeviceId").apply { isDaemon = true }
        reader = r
        r.start()
        startHeartbeat()
    }

    /**
     * Enqueues a keepalive [Ping] every [heartbeatIntervalMs] so the peer sees a frame at least that
     * often (matching the Mac's 25 s heartbeat). This is what keeps a live-but-idle link from tripping
     * the peer's read idle-deadline, and turns a dead peer into a prompt write failure (→ drop). No-op
     * once [closed]; enqueue only (never blocks the scheduler on the socket).
     */
    private fun startHeartbeat() {
        val ping = Envelope.newBuilder().setProtocolVersion(1).setPing(Ping.newBuilder()).build()
        runCatching {
            scheduler.scheduleWithFixedDelay(
                { if (!closed.get()) send(ping) },
                heartbeatIntervalMs, heartbeatIntervalMs, TimeUnit.MILLISECONDS,
            )
        }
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

    /**
     * [send] for the file engine. A disk is faster than Wi-Fi, so a `FileChunk` WAITS here until the
     * writer has room for it; without that a large file overflows [outbox] and a healthy session is
     * dropped as stalled. Only chunks wait (they come from a transfer worker thread); every other frame
     * returns at once and keeps its place in the same FIFO. Throws once the channel is closed, so an
     * unsent file is never reported as sent; a late `FileCancel` is just dropped.
     */
    fun sendFileFrame(envelope: Envelope) {
        val chunk = envelope.hasFileChunk()
        if (chunk) chunkSlots.acquire()
        if (closed.get()) {
            if (chunk) chunkSlots.release() // pass the wake-up from closeInternal() on to the next waiter
            if (envelope.hasFileCancel()) return
            throw IOException("session closed")
        }
        send(envelope)
    }

    /**
     * Single-owner writer loop: drains [outbox] and serializes frames onto [output]. Each blocking
     * socket write is guarded by a [writeDeadlineMs] watchdog (P1-1): a write that stalls past the
     * deadline — a stuck half-open send whose TCP window never opens — triggers a [drop], which closes
     * the socket and unblocks the parked write with an IOException. Without this a write could park the
     * writer thread indefinitely, masking a dead link.
     */
    private fun runWriter() {
        try {
            while (!closed.get()) {
                val env = outbox.take() // blocks until a frame is queued (or interrupted on shutdown)
                val guard = runCatching {
                    scheduler.schedule({ drop() }, writeDeadlineMs, TimeUnit.MILLISECONDS)
                }.getOrNull()
                try {
                    FrameStream.write(output, env)
                } finally {
                    guard?.cancel(false)
                    if (env.hasFileChunk()) chunkSlots.release()
                }
            }
        } catch (_: InterruptedException) {
            // shutdown signal — fall through to teardown
        } catch (_: Throwable) {
            drop() // a socket write failed (incl. a watchdog-closed socket) -> liveness drop, off-caller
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
        runCatching { scheduler.shutdownNow() } // stop the heartbeat + any armed write watchdog
        chunkSlots.release() // wake a sendFileFrame() waiting for room; it sees closed and gives up
        runCatching { onClose() } // closes the socket → unblocks a parked reader / an in-flight write
        val self = Thread.currentThread()
        // Interrupt unblocks the writer parked on an empty outbox.take(); a closed socket already
        // unblocks (with an IOException) a write in flight. Never self-join/interrupt (drop from writer).
        val w = writer?.takeIf { it != self }
        val r = reader?.takeIf { it != self }
        runCatching { w?.interrupt() }
        // P2-6: the reader/writer join must NEVER run on the caller thread — close() is called on the
        // Android main thread (ConnectionCoordinator.connected/disconnect). A wedged socket could make
        // the join take up to a second, janking the UI. The cheap teardown above (mark closed, stop the
        // heartbeat, close the socket, interrupt the writer) is synchronous, so the channel is closed the
        // instant close() returns; only the best-effort join is offloaded to a short-lived daemon.
        if (w == null && r == null) return
        Thread({
            runCatching { w?.join(JOIN_TIMEOUT_MS) }
            runCatching { r?.join(JOIN_TIMEOUT_MS) }
        }, "session-close-$peerDeviceId").apply { isDaemon = true }.start()
    }

    private companion object {
        /** Outbound queue depth; ample for control frames, small enough to surface a stalled peer fast. */
        const val OUTBOX_CAPACITY = 256

        /** File chunks (~64 KiB each) queued at once: about 2 MiB, leaving the rest of the outbox free. */
        const val MAX_QUEUED_CHUNKS = 32

        /** Keepalive `Ping` cadence (P1-2), matching the Mac's 25 s heartbeat in both directions. */
        const val HEARTBEAT_INTERVAL_MS = 25_000L

        /** Bounded blocking-write deadline (P1-1): a socket write stalled past this ⇒ liveness drop. */
        const val WRITE_DEADLINE_MS = 60_000L

        /** Per-thread join budget during teardown (P2-6), off the caller thread. */
        const val JOIN_TIMEOUT_MS = 1_000L
    }
}
