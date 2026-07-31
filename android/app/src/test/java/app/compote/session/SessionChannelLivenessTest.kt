package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.transport.FrameStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.SocketTimeoutException
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * P1-2 liveness hardening: a half-open link (Wi-Fi drop, no TCP RST) must surface fast instead of
 * leaving the phone showing CONNECTED for minutes. Two mechanisms are proven here at the
 * [SessionChannel] level:
 *  - the reader treats a `SocketTimeoutException` (the finite `soTimeout` idle-deadline the session
 *    socket carries — see `PeerDial.SESSION_READ_IDLE_MS`) as a liveness DROP, firing [onDropped] once;
 *  - the channel emits a periodic keepalive `Ping` so a live-but-quiet link keeps flowing frames and
 *    NEVER false-drops while traffic is inside the window.
 * Plus the P1-1 bounded write-deadline: a write that stalls past the deadline drops instead of parking
 * the writer forever.
 */
class SessionChannelLivenessTest {

    /** An OutputStream that decodes each flushed frame so a test can inspect what was written. */
    private class DecodingOutput : OutputStream() {
        private val buf = ByteArrayOutputStream()
        val frames: MutableList<Envelope> = Collections.synchronizedList(mutableListOf())
        override fun write(b: Int) { buf.write(b) }
        override fun write(b: ByteArray, off: Int, len: Int) { buf.write(b, off, len) }
        override fun flush() {
            val frame = buf.toByteArray(); buf.reset()
            FrameStream.read(ByteArrayInputStream(frame))?.let { frames.add(it) }
        }
    }

    /**
     * REGRESSION for the soTimeout=0 (infinite-read) bug: a read that times out (the session socket's
     * finite idle-deadline elapsed with no frame) must be treated as a liveness drop — [onDropped]
     * fires exactly once — not swallowed or retried.
     */
    @Test
    fun readIdleDeadlineTimeoutDropsExactlyOnce() {
        val drops = AtomicInteger(0)
        val dropLatch = CountDownLatch(1)
        // Simulates the socket's finite soTimeout expiring on a silent half-open link.
        val timingOutInput = object : InputStream() {
            override fun read(): Int = throw SocketTimeoutException("Read timed out")
            override fun read(b: ByteArray, off: Int, len: Int): Int = throw SocketTimeoutException("Read timed out")
        }
        val channel = SessionChannel(
            input = timingOutInput,
            output = object : OutputStream() { override fun write(b: Int) {} },
            negotiated = emptySet(),
            registry = PluginRegistry(),
            peerDeviceId = "mac-1",
            onDropped = { drops.incrementAndGet(); dropLatch.countDown() },
        )
        channel.start()
        assertTrue("a read idle-deadline timeout must surface as a drop", dropLatch.await(2, TimeUnit.SECONDS))
        Thread.sleep(100)
        assertEquals("the idle-deadline drop fires exactly once", 1, drops.get())
        assertFalse("channel closed after the liveness drop", channel.isOpen)
        channel.close()
    }

    /**
     * A live-but-quiet link (reader parked, no inbound data) keeps flowing keepalive `Ping`s and never
     * false-drops: proves the phone now sends a periodic heartbeat so the PEER's idle-deadline is fed.
     */
    @Test
    fun heartbeatEmitsPeriodicPingsAndDoesNotFalseDrop() {
        val gate = CountDownLatch(1) // parks the reader (link alive, simply nothing inbound)
        val blockingInput = object : InputStream() {
            override fun read(): Int { gate.await(); return -1 }
            override fun read(b: ByteArray, off: Int, len: Int): Int { gate.await(); return -1 }
        }
        val out = DecodingOutput()
        val dropped = AtomicInteger(0)
        val channel = SessionChannel(
            input = blockingInput,
            output = out,
            negotiated = emptySet(),
            registry = PluginRegistry(),
            peerDeviceId = "mac-1",
            onClose = { gate.countDown() },
            onDropped = { dropped.incrementAndGet() },
            heartbeatIntervalMs = 60, // short cadence for the test (25 s in production)
        )
        channel.start()
        // Over ~600 ms — far past the 60 ms cadence — the channel must keep emitting pings and stay live.
        val sawPings = pollUntil(2_000) { out.frames.count { it.hasPing() } >= 3 }
        assertTrue("keepalive pings must be emitted periodically", sawPings)
        assertEquals("a live link with flowing heartbeats must NOT drop", 0, dropped.get())
        assertTrue("channel still open while heartbeats flow", channel.isOpen)
        channel.close()
    }

    /**
     * P1-1 bounded write-deadline: a socket write that stalls past [writeDeadlineMs] (a stuck half-open
     * send) must drop rather than park the writer thread forever.
     */
    @Test
    fun stalledWriteDropsOnTheWriteDeadline() {
        val stall = CountDownLatch(1)
        val stallingOut = object : OutputStream() {
            override fun write(b: Int) {}
            override fun write(b: ByteArray, off: Int, len: Int) {}
            override fun flush() {
                stall.await(5, TimeUnit.SECONDS) // block the writer as if the TCP window never opened
                throw IOException("socket closed by watchdog")
            }
        }
        val drops = AtomicInteger(0)
        val dropLatch = CountDownLatch(1)
        val gate = CountDownLatch(1)
        val blockingInput = object : InputStream() {
            override fun read(): Int { gate.await(); return -1 }
            override fun read(b: ByteArray, off: Int, len: Int): Int { gate.await(); return -1 }
        }
        val channel = SessionChannel(
            input = blockingInput,
            output = stallingOut,
            negotiated = emptySet(),
            registry = PluginRegistry(),
            peerDeviceId = "mac-1",
            onClose = { gate.countDown(); stall.countDown() }, // watchdog-close unblocks the parked write
            onDropped = { drops.incrementAndGet(); dropLatch.countDown() },
            heartbeatIntervalMs = 3_600_000, // keep the heartbeat out of the way
            writeDeadlineMs = 120, // short bound for the test (60 s in production)
        )
        channel.start()
        channel.send(batteryEnvelope(BatteryState(1, charging = false, low = false)))
        assertTrue("a write stalled past the deadline must drop", dropLatch.await(2, TimeUnit.SECONDS))
        Thread.sleep(100)
        assertEquals("the stalled-write drop fires exactly once", 1, drops.get())
        channel.close()
    }

    private fun pollUntil(timeoutMs: Long, predicate: () -> Boolean): Boolean {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (predicate()) return true
            Thread.sleep(10)
        }
        return predicate()
    }
}
