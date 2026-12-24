package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger

/** The hand-off between the session reader and one transfer: bounded, and it never strands a thread. */
class QueueFrameChannelTest {
    private fun frame(n: Int): Envelope =
        Envelope.newBuilder().setProtocolVersion(n).setPing(Ping.getDefaultInstance()).build()

    /** Pushes [n] frames from a second thread, the way the session reader does. */
    private fun push(channel: QueueFrameChannel, n: Int, pushed: AtomicInteger) =
        Thread { for (i in 1..n) { channel.enqueue(frame(i)); pushed.set(i) } }.apply { isDaemon = true; start() }

    @Test
    fun aFastPeerWaitsForASlowDiskInsteadOfFillingMemory() {
        val channel = QueueFrameChannel { }
        val pushed = AtomicInteger()
        val reader = push(channel, 1_000, pushed)
        reader.join(300)
        assertTrue("frames must not pile up without a limit (was ${pushed.get()})", pushed.get() < 100)
        for (i in 1..1_000) assertEquals(i, channel.receive()!!.protocolVersion)
        reader.join(2_000)
        assertFalse(reader.isAlive)
    }

    @Test
    fun poisonReleasesABlockedReaderAndStillDeliversQueuedFrames() {
        val channel = QueueFrameChannel { }
        val reader = push(channel, 1_000, AtomicInteger())
        reader.join(300)
        channel.poison()
        reader.join(2_000)
        assertFalse("the session reader must not stay parked on a finished transfer", reader.isAlive)
        assertEquals("frames that arrived before the drop still count", 1, channel.receive()!!.protocolVersion)
        var drained = 1
        while (channel.receive() != null) drained++
        assertTrue(drained < 100)
        assertNull(channel.receive())
    }

    @Test
    fun aTransferThatNeverReadsGivesUpWithoutHoldingTheReader() {
        val channel = QueueFrameChannel(stallTimeoutMs = 100) { }
        val reader = push(channel, 1_000, AtomicInteger())
        reader.join(5_000)
        assertFalse("one stuck transfer must not stop the whole session", reader.isAlive)
    }

    @Test
    fun localCancelOvertakesQueuedFramesAndNeverBlocks() {
        val channel = QueueFrameChannel { }
        val reader = push(channel, 1_000, AtomicInteger())
        reader.join(300)
        channel.cancelWith(frame(-1))
        assertEquals(-1, channel.receive()!!.protocolVersion)
        reader.join(2_000)
        assertFalse(reader.isAlive)
    }
}
