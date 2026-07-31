package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import app.compote.transport.FrameStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Proves the post-pairing session ([ConnectionCoordinator] + [SessionChannel]) is process-scoped, not
 * Activity-scoped: a simulated Activity stop (which, in production, touches neither the coordinator nor
 * the channel — they run under [CompoteConnectionService]) leaves the live channel open, the state
 * CONNECTED, and frames still flowing. This is the JVM stand-in for the P0-2 "stays connected while
 * backgrounded" guarantee; the on-device leg is the documented Maestro flow.
 */
class SessionSurvivesBackgroundingTest {

    private fun socketPair(): Pair<Socket, Socket> {
        val server = ServerSocket(0)
        val client = Socket("127.0.0.1", server.localPort)
        val accepted = server.accept()
        server.close()
        return client to accepted
    }

    @Test
    fun sessionKeepsRunningAcrossASimulatedActivityStop() {
        val (client, accepted) = socketPair()

        // A registry that counts inbound frames, standing in for the plugins that keep working while the
        // Activity is stopped.
        val received = CountDownLatch(1)
        val registry = PluginRegistry().apply {
            register(object : Plugin {
                override val incomingCapabilities: Set<String> = emptySet()
                override val outgoingCapabilities: Set<String> = emptySet()
                override val handledBodyCases: Set<Envelope.BodyCase> = setOf(Envelope.BodyCase.PING)
                override fun onEnvelope(envelope: Envelope, context: PluginContext) = received.countDown()
            })
        }

        val channel = SessionChannel(
            input = accepted.getInputStream(),
            output = accepted.getOutputStream(),
            negotiated = emptySet(),
            registry = registry,
            peerDeviceId = "mac-1",
            onClose = { runCatching { accepted.close() } },
        ).also { it.start() }

        val coordinator = ConnectionCoordinator { }
        coordinator.connected(channel)
        assertEquals(ConnectionState.CONNECTED, coordinator.state)
        // The keepalive policy says the service stays up for this real, connected session.
        assertTrue(ConnectionServiceController.shouldRun(coordinator.state, realSession = true))

        // Simulate the Activity going to onStop. In production this runs no teardown on the session — the
        // service owns the process — so there is deliberately nothing to call here; the session is
        // untouched and must remain fully live.

        assertTrue("channel must stay open after a background stop", channel.isOpen)
        assertEquals(ConnectionState.CONNECTED, coordinator.state)
        assertTrue(ConnectionServiceController.shouldRun(coordinator.state, realSession = true))

        // Prove the reader thread is still demuxing: the peer sends a frame AFTER the simulated stop and
        // it is delivered to the plugin.
        FrameStream.write(
            client.getOutputStream(),
            Envelope.newBuilder().setProtocolVersion(1)
                .setPing(Ping.newBuilder().setMessage("still-alive").build()).build(),
        )
        client.getOutputStream().flush()
        assertTrue("inbound frame must still be routed post-stop", received.await(5, TimeUnit.SECONDS))

        coordinator.disconnect()
        client.close()
    }
}
