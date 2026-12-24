package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.transport.FrameChannel
import java.io.IOException
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * Bridges the BLOCKING transfer engine ([app.compote.transport.FileSender] /
 * [app.compote.transport.FileReceiver], which drive a [FrameChannel] with a blocking `receive()`) onto
 * the shared, non-blocking [SessionChannel]: the session's single reader thread owns the socket and
 * demuxes every inbound frame through the [PacketRouter], so the engine can NOT read the socket
 * itself. Instead the [FilePlugin] routes each inbound File* frame here via [enqueue], and an engine
 * thread parked in [receive] wakes with it. Outbound [send] goes straight out the session's writer.
 *
 * [poison] unblocks a parked [receive] (returns null → the engine treats it as a clean drop / EOF) and
 * makes [send] throw (→ the sender's `catch (IOException)` returns Interrupted) — used on disconnect or
 * teardown so no engine thread hangs on a dead session.
 *
 * The queue is bounded: when the peer sends faster than we can store, [enqueue] blocks the session
 * reader, so TCP slows the peer down instead of the frames piling up in memory.
 */
internal class QueueFrameChannel(
    private val stallTimeoutMs: Long = STALL_TIMEOUT_MS,
    private val out: (Envelope) -> Unit,
) : FrameChannel {
    private val lock = ReentrantLock()
    private val changed = lock.newCondition()
    private val queue = ArrayDeque<Envelope>()
    private var closed = false
    private var cancel: Envelope? = null

    override fun send(env: Envelope) {
        if (lock.withLock { closed }) throw IOException("file channel closed")
        out(env)
    }

    /** Blocks for the next routed frame; null once [poison] has run (clean drop, at a frame boundary). */
    override fun receive(): Envelope? = lock.withLock {
        while (true) {
            cancel?.let { return it }
            queue.removeFirstOrNull()?.let { changed.signalAll(); return it }
            if (closed) return null
            changed.await()
        }
        @Suppress("UNREACHABLE_CODE") // the loop only ends by returning; withLock still wants a value
        null
    }

    /**
     * Hand a routed inbound frame to the engine thread, waiting for room (no-op after [poison]). If the
     * engine takes nothing for [stallTimeoutMs] only this transfer is given up: the thread waiting here
     * is the session reader, and every other feature needs it.
     */
    fun enqueue(env: Envelope): Unit = lock.withLock {
        var left = TimeUnit.MILLISECONDS.toNanos(stallTimeoutMs)
        while (queue.size >= CAPACITY && !closed && cancel == null) {
            if (left <= 0) return poison()
            left = changed.awaitNanos(left)
        }
        if (closed || cancel != null) return
        queue.addLast(env)
        changed.signalAll()
    }

    /** A local cancel: [env] is the next thing [receive] returns, ahead of queued frames. Never blocks. */
    fun cancelWith(env: Envelope): Unit = lock.withLock {
        cancel = env
        changed.signalAll()
    }

    /** Idempotently unblock [receive] with EOF and fail future [send]s (disconnect / teardown / cancel). */
    fun poison(): Unit = lock.withLock {
        closed = true
        changed.signalAll()
    }

    private companion object {
        /** Frames held per transfer: about 2 MiB of ~64 KiB chunks. */
        const val CAPACITY = 32

        const val STALL_TIMEOUT_MS = 30_000L
    }
}
