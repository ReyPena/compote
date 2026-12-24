package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.FileChunk
import app.compote.transport.FrameStream
import com.google.protobuf.ByteString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

/** A plugin that records the last inbound `Battery` envelope it was routed. */
private class CaptureBatteryPlugin : Plugin {
    val received = AtomicReference<Envelope?>(null)
    val latch = CountDownLatch(1)
    override val incomingCapabilities = setOf(Capabilities.BATTERY)
    override val outgoingCapabilities = emptySet<String>()
    override val handledBodyCases = setOf(Envelope.BodyCase.BATTERY)
    override fun onEnvelope(envelope: Envelope, context: PluginContext) {
        received.set(envelope); latch.countDown()
    }
}

/**
 * Round-trips real frames over a persistent [SessionChannel] on a loopback socket pair — the same
 * kept-open control channel a post-pairing session uses. Proves battery frames flow + route, that an
 * app-side [send] reaches the peer, and that a socket drop surfaces as [onDropped] while an app-side
 * [close] does NOT (an intentional disconnect is not a liveness drop).
 */
class SessionChannelTest {
    private fun socketPair(): Pair<Socket, Socket> {
        val server = ServerSocket(0)
        val client = Socket("127.0.0.1", server.localPort)
        val accepted = server.accept()
        server.close()
        return client to accepted
    }

    @Test
    fun inboundBatteryFrameIsRoutedToPlugin() {
        val (client, accepted) = socketPair()
        val plugin = CaptureBatteryPlugin()
        val registry = PluginRegistry().apply { register(plugin) }
        val channel = SessionChannel(
            input = accepted.getInputStream(),
            output = accepted.getOutputStream(),
            negotiated = setOf(Capabilities.BATTERY),
            registry = registry,
            peerDeviceId = "mac-1",
        )
        channel.start()
        try {
            FrameStream.write(client.getOutputStream(), batteryEnvelope(BatteryState(42, charging = true, low = false)))
            assertTrue("battery frame must be routed", plugin.latch.await(5, TimeUnit.SECONDS))
            assertEquals(42, plugin.received.get()!!.battery.level)
        } finally {
            channel.close(); client.close(); accepted.close()
        }
    }

    @Test
    fun appSendReachesThePeer() {
        val (client, accepted) = socketPair()
        val channel = SessionChannel(
            input = client.getInputStream(),
            output = client.getOutputStream(),
            negotiated = setOf(Capabilities.BATTERY),
            registry = PluginRegistry(),
            peerDeviceId = "mac-1",
        )
        channel.start()
        try {
            channel.send(batteryEnvelope(BatteryState(88, charging = false, low = true)))
            val got = FrameStream.read(accepted.getInputStream())
            assertNotNull(got)
            assertEquals(88, got!!.battery.level)
            assertTrue(got.battery.low)
        } finally {
            channel.close(); client.close(); accepted.close()
        }
    }

    @Test
    fun peerCloseFiresOnDropped() {
        val (client, accepted) = socketPair()
        val dropped = CountDownLatch(1)
        val channel = SessionChannel(
            input = accepted.getInputStream(),
            output = accepted.getOutputStream(),
            negotiated = emptySet(),
            registry = PluginRegistry(),
            peerDeviceId = "mac-1",
            onDropped = { dropped.countDown() },
        )
        channel.start()
        client.close() // peer vanishes -> reader hits EOF
        assertTrue("a dropped socket must surface as onDropped", dropped.await(5, TimeUnit.SECONDS))
        assertFalse(channel.isOpen)
        accepted.close()
    }

    @Test
    fun intentionalCloseDoesNotFireOnDropped() {
        val (client, accepted) = socketPair()
        val dropped = AtomicReference(false)
        val channel = SessionChannel(
            input = accepted.getInputStream(),
            output = accepted.getOutputStream(),
            negotiated = emptySet(),
            registry = PluginRegistry(),
            peerDeviceId = "mac-1",
            onClose = { runCatching { accepted.close() } },
            onDropped = { dropped.set(true) },
        )
        channel.start()
        channel.close()
        Thread.sleep(200) // let the reader unwind
        assertFalse("a user close must not look like a liveness drop", dropped.get())
        assertFalse(channel.isOpen)
        client.close()
    }

    /**
     * P2-6: `close()` must NOT block the caller thread on the reader join — it runs on the Android main
     * thread (via `ConnectionCoordinator.connected/disconnect`). Here the reader is parked in a `read()`
     * that ignores the (no-op) socket close, so an in-line `reader.join(1_000)` would stall the caller
     * for ~1s; close() must return promptly instead (the join runs off-caller).
     */
    @Test
    fun closeDoesNotBlockTheCallerThreadOnAStuckReader() {
        val stuckInput = object : InputStream() {
            override fun read(): Int {
                Thread.sleep(10_000); return -1
            }
        }
        val channel = SessionChannel(
            input = stuckInput,
            output = ByteArrayOutputStream(),
            negotiated = emptySet(),
            registry = PluginRegistry(),
            peerDeviceId = "mac-1",
            onClose = {}, // does NOT unblock the stuck reader — models a wedged socket
        )
        channel.start()
        Thread.sleep(50) // let the reader park inside read()
        val startNs = System.nanoTime()
        channel.close()
        val elapsedMs = (System.nanoTime() - startNs) / 1_000_000
        assertTrue("close() must not block the caller on the reader join (was ${elapsedMs}ms)", elapsedMs < 500)
        assertFalse("close() marks the channel closed synchronously", channel.isOpen)
    }

    @Test
    fun unknownBodyCaseIsIgnored() {
        val (client, accepted) = socketPair()
        // Registry with NO plugin for PING -> routing must not throw.
        val channel = SessionChannel(
            input = accepted.getInputStream(),
            output = accepted.getOutputStream(),
            negotiated = emptySet(),
            registry = PluginRegistry(),
            peerDeviceId = "mac-1",
        )
        channel.start()
        try {
            val ping = Envelope.newBuilder().setProtocolVersion(1)
                .setPing(app.compote.protocol.gen.Ping.newBuilder()).build()
            FrameStream.write(client.getOutputStream(), ping)
            Thread.sleep(200)
            assertTrue("channel survives an unowned body case", channel.isOpen)
            assertNull(null) // sanity
        } finally {
            channel.close(); client.close(); accepted.close()
        }
    }

    // ---- File chunks: a fast disk must wait for a slow network, not overflow the outbox ---------

    private fun chunk(offset: Long): Envelope = Envelope.newBuilder().setProtocolVersion(1)
        .setFileChunk(
            FileChunk.newBuilder().setTransferId("t").setOffset(offset)
                .setData(ByteString.copyFrom(ByteArray(CHUNK))),
        ).build()

    private fun fileChannel(socket: Socket, dropped: AtomicBoolean) = SessionChannel(
        input = socket.getInputStream(),
        output = socket.getOutputStream(),
        negotiated = emptySet(),
        registry = PluginRegistry(),
        peerDeviceId = "mac-1",
        onClose = { runCatching { socket.close() } },
        onDropped = { dropped.set(true) },
    )

    @Test
    fun largeFileToASlowPeerDoesNotDropTheSession() {
        val (client, accepted) = socketPair()
        val dropped = AtomicBoolean(false)
        val channel = fileChannel(client, dropped)
        channel.start()
        val total = 600
        val sender = Thread {
            runCatching { for (i in 0 until total) channel.sendFileFrame(chunk(i * CHUNK.toLong())) }
        }.apply { isDaemon = true; start() }
        try {
            Thread.sleep(500) // the peer reads nothing yet; the sender must wait instead of overflowing
            assertFalse("a slow peer is not a dead peer", dropped.get())
            for (i in 0 until total) {
                assertEquals(i * CHUNK.toLong(), FrameStream.read(accepted.getInputStream())!!.fileChunk.offset)
            }
            assertTrue(channel.isOpen)
        } finally {
            channel.close(); sender.join(2_000); client.close(); accepted.close()
        }
    }

    @Test
    fun closeWakesAFileSenderWaitingForRoom() {
        val (client, accepted) = socketPair()
        val dropped = AtomicBoolean(false)
        val channel = fileChannel(client, dropped)
        channel.start()
        val failures = CountDownLatch(2)
        repeat(2) {
            Thread {
                try {
                    while (true) channel.sendFileFrame(chunk(0))
                } catch (_: IOException) {
                    failures.countDown()
                }
            }.apply { isDaemon = true; start() }
        }
        Thread.sleep(500) // both senders are parked by now: nobody reads the other end
        channel.close()
        assertTrue("every waiting sender must fail, not hang", failures.await(5, TimeUnit.SECONDS))
        client.close(); accepted.close()
    }

    private companion object {
        const val CHUNK = 64 * 1024
    }
}
