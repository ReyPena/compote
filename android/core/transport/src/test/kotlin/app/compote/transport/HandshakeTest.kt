package app.compote.transport

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import java.io.PipedInputStream
import java.io.PipedOutputStream
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

class HandshakeTest {
    private fun identity(id: String, incoming: List<String>, outgoing: List<String>) =
        Identity.newBuilder().setDeviceId(id).setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1).addAllIncomingCapabilities(incoming)
            .addAllOutgoingCapabilities(outgoing).build()

    @Test
    fun exchangesIdentitiesOverPipes() {
        // two connected pipe pairs simulate a duplex socket
        val aToB = PipedOutputStream(); val bReadsA = PipedInputStream(aToB)
        val bToA = PipedOutputStream(); val aReadsB = PipedInputStream(bToA)
        val alice = identity("alice", listOf("compote.ping"), listOf("compote.ping"))
        val bob = identity("bob", listOf("compote.ping"), listOf("compote.ping"))

        val bPeer = CompletableFuture<Identity>()
        thread { bPeer.complete(Handshake.exchange(bReadsA, bToA, bob)) }
        val aPeer = Handshake.exchange(aReadsB, aToB, alice)

        assertEquals("bob", aPeer.deviceId)
        assertEquals("alice", bPeer.get(5, TimeUnit.SECONDS).deviceId)
    }

    @Test
    fun negotiatesBidirectionalCapabilities() {
        val local = identity("l", incoming = listOf("sms", "clipboard"), outgoing = listOf("battery"))
        val peer = identity("p", incoming = listOf("battery"), outgoing = listOf("sms"))
        // local can send battery (peer receives it); local can receive sms (peer sends it)
        assertEquals(setOf("battery", "sms"), Handshake.negotiate(local, peer))
    }
}
