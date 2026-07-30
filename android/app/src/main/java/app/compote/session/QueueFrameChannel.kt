package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.transport.FrameChannel
import java.io.IOException
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.atomic.AtomicBoolean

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
 */
internal class QueueFrameChannel(private val out: (Envelope) -> Unit) : FrameChannel {
    private val queue = LinkedBlockingQueue<Any>()
    private val closed = AtomicBoolean(false)

    override fun send(env: Envelope) {
        if (closed.get()) throw IOException("file channel closed")
        out(env)
    }

    /** Blocks for the next routed frame; null once [poison] has run (clean drop, at a frame boundary). */
    override fun receive(): Envelope? {
        val item = queue.take()
        return if (item === Poison) null else item as Envelope
    }

    /** Hand a routed inbound frame to the parked engine thread (no-op after [poison]). */
    fun enqueue(env: Envelope) {
        if (!closed.get()) queue.put(env)
    }

    /** Idempotently unblock [receive] with EOF and fail future [send]s (disconnect / teardown / cancel). */
    fun poison() {
        if (closed.compareAndSet(false, true)) queue.put(Poison)
    }

    private object Poison
}
