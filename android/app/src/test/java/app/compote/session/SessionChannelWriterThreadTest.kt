package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.transport.FrameStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.Collections
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

/**
 * Regression + integration coverage for the writer-thread fix: socket writes must NEVER happen on the
 * caller's thread (on a real device the first post-pair send runs on the Android main thread and a
 * blocking write there throws NetworkOnMainThreadException under StrictMode, collapsing the session).
 *
 * These tests use a fake [OutputStream] that records the thread each write executes on. Against the old
 * (synchronous) code path [writeRunsOffTheCallerThread] FAILS because the write ran on the caller.
 */
class SessionChannelWriterThreadTest {
    /** An OutputStream that records which thread performed each write and can be armed to fail. */
    private class RecordingOutput : OutputStream() {
        val writeThreads: MutableList<Thread> = Collections.synchronizedList(mutableListOf())
        val writeLatch = CountDownLatch(1)
        @Volatile var failFrom: Int = Int.MAX_VALUE // fail the Nth flush (0-based frame index)
        private val frameIndex = AtomicInteger(0)

        override fun write(b: Int) { /* body bytes — thread recorded on flush */ }
        override fun write(b: ByteArray, off: Int, len: Int) { /* body bytes */ }

        override fun flush() {
            // A frame is exactly one write(...) + one flush() (see FrameStream.write), so flush marks a
            // complete frame. Record the executing thread here.
            writeThreads.add(Thread.currentThread())
            writeLatch.countDown()
            val idx = frameIndex.getAndIncrement()
            if (idx >= failFrom) throw IOException("simulated mid-stream write failure at frame $idx")
        }
    }

    /** An input that blocks the reader in read() until [release] — so the channel stays live for sends. */
    private class BlockingInput : InputStream() {
        val gate = CountDownLatch(1)
        fun release() = gate.countDown()
        override fun read(): Int { gate.await(); return -1 }
        override fun read(b: ByteArray, off: Int, len: Int): Int { gate.await(); return -1 }
    }

    private fun channel(out: OutputStream, onDropped: () -> Unit = {}): SessionChannel {
        val input = BlockingInput()
        return SessionChannel(
            input = input,
            output = out,
            negotiated = emptySet(),
            registry = PluginRegistry(),
            peerDeviceId = "mac-1",
            onClose = { input.release() }, // let the parked reader see EOF and exit on teardown
            onDropped = onDropped,
        )
    }

    private fun env(level: Int): Envelope = batteryEnvelope(BatteryState(level, charging = false, low = false))

    /**
     * REGRESSION: drive [SessionChannel.send] from a known caller thread and assert the actual socket
     * write executed on a DIFFERENT (writer) thread. Fails on the pre-fix synchronous path.
     */
    @Test
    fun writeRunsOffTheCallerThread() {
        val out = RecordingOutput()
        val ch = channel(out)
        ch.start()
        val callerThread = AtomicReference<Thread>()
        val t = Thread({
            callerThread.set(Thread.currentThread())
            ch.send(env(1))
        }, "test-caller")
        t.start()
        t.join(2_000)

        assertTrue("the frame must be written", out.writeLatch.await(2, TimeUnit.SECONDS))
        val writer = out.writeThreads.first()
        assertNotEquals("socket write must NOT run on the caller's thread", callerThread.get(), writer)
        assertTrue(
            "write must run on the dedicated session writer thread, was ${writer.name}",
            writer.name.startsWith("session-writer"),
        )
        ch.close()
    }

    /** send() must return to the caller without blocking on the socket write. */
    @Test
    fun sendDoesNotBlockTheCaller() {
        val gate = CountDownLatch(1)
        val out = object : OutputStream() {
            override fun write(b: Int) {}
            override fun write(b: ByteArray, off: Int, len: Int) {}
            override fun flush() { gate.await() } // writer thread parks here, caller must not
        }
        val ch = channel(out)
        ch.start()
        val returned = CountDownLatch(1)
        Thread({ ch.send(env(1)); returned.countDown() }, "test-caller").start()
        assertTrue("send() must return without waiting on the blocking write", returned.await(2, TimeUnit.SECONDS))
        gate.countDown()
        ch.close()
    }

    /** Many concurrent sends → every frame written on the single writer thread, order preserved. */
    @Test
    fun concurrentSendsPreserveOrderOnOneWriter() {
        val n = 100 // battery level clamps at 100, so keep levels 0..99 unique to prove strict FIFO order
        val done = CountDownLatch(n)
        // Capture each written frame by decoding it back on the writer thread; a plugin-free channel.
        val decoded = Collections.synchronizedList(mutableListOf<Int>())
        val writerThreads = Collections.synchronizedSet(mutableSetOf<Thread>())
        val decodingOut = object : OutputStream() {
            private val buf = java.io.ByteArrayOutputStream()
            override fun write(b: Int) { buf.write(b) }
            override fun write(b: ByteArray, off: Int, len: Int) { buf.write(b, off, len) }
            override fun flush() {
                writerThreads.add(Thread.currentThread())
                val frame = buf.toByteArray(); buf.reset()
                val bytes = ByteArrayInputStream(frame)
                val env = FrameStream.read(bytes)!!
                decoded.add(env.battery.level)
                done.countDown()
            }
        }
        val ch = channel(decodingOut)
        ch.start()
        // Fan out the enqueues across many concurrent caller threads (released together to maximize
        // contention on send()), each owning a disjoint contiguous block of levels. A single serial
        // writer must (a) write every frame exactly once and (b) preserve each caller's relative order.
        val threads = 10
        val per = n / threads
        val blocks = CountDownLatch(1)
        (0 until threads).map { k ->
            Thread({
                blocks.await() // release all callers together to maximize contention on send()
                for (i in k * per until (k + 1) * per) ch.send(env(i))
            }, "caller-$k")
        }.also { list ->
            list.forEach { it.start() }
            blocks.countDown()
            list.forEach { it.join(5_000) }
        }
        assertTrue("all frames must be written", done.await(5, TimeUnit.SECONDS))
        assertEquals("exactly one writer thread owns the stream", 1, writerThreads.size)
        assertTrue(
            "the single owner must be the dedicated session writer thread",
            writerThreads.first().name.startsWith("session-writer"),
        )
        // Every frame is written exactly once; per-block order is preserved on the single serial writer.
        assertEquals("all frames written exactly once", (0 until n).toSet(), decoded.toSet())
        assertEquals("no frame written twice", n, decoded.size)
        for (k in 0 until threads) {
            val block = decoded.filter { it / per == k }
            assertEquals("caller-$k frames must keep enqueue order on the writer", (k * per until (k + 1) * per).toList(), block)
        }
        ch.close()
    }

    /** A mid-stream write error triggers exactly one drop/teardown, fired from the writer thread. */
    @Test
    fun midStreamWriteErrorDropsExactlyOnce() {
        val out = RecordingOutput().apply { failFrom = 2 } // frames 0,1 succeed, frame 2 fails
        val drops = AtomicInteger(0)
        val dropLatch = CountDownLatch(1)
        val ch = channel(out) { drops.incrementAndGet(); dropLatch.countDown() }
        ch.start()
        repeat(5) { i -> ch.send(env(i)) }
        assertTrue("a write failure must surface as a drop", dropLatch.await(2, TimeUnit.SECONDS))
        Thread.sleep(100)
        assertEquals("a mid-stream write error must drop exactly once", 1, drops.get())
        assertTrue("channel must be closed after a write failure", !ch.isOpen)
        ch.close()
    }
}
