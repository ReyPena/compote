package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.FileChunk
import app.compote.protocol.gen.FileOffer
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The [FilePlugin] must OWN every File* body case (so the [PacketRouter] has a single home) and forward
 * each inbound File* frame verbatim to its sink (the [FileTransferController]).
 */
class FilePluginTest {

    private val ctx = object : PluginContext {
        override val deviceId = "peer"
        override fun send(envelope: Envelope) = Unit
    }

    @Test
    fun ownsAllFileBodyCases() {
        val plugin = FilePlugin { }
        assertEquals(
            setOf(
                Envelope.BodyCase.FILE_OFFER,
                Envelope.BodyCase.FILE_ACCEPT,
                Envelope.BodyCase.FILE_CHUNK,
                Envelope.BodyCase.FILE_COMPLETE,
                Envelope.BodyCase.FILE_CANCEL,
            ),
            plugin.handledBodyCases,
        )
        // Static capability sets are empty (files is a dynamic toggle, never a fixed advertisement).
        assertTrue(plugin.incomingCapabilities.isEmpty())
        assertTrue(plugin.outgoingCapabilities.isEmpty())
    }

    @Test
    fun forwardsInboundFramesToSink() {
        val seen = ArrayList<Envelope>()
        val plugin = FilePlugin { seen.add(it) }
        val offer = Envelope.newBuilder()
            .setFileOffer(FileOffer.newBuilder().setTransferId("t").setName("f").setSize(1)).build()
        val chunk = Envelope.newBuilder()
            .setFileChunk(FileChunk.newBuilder().setTransferId("t").setOffset(0)).build()
        plugin.onEnvelope(offer, ctx)
        plugin.onEnvelope(chunk, ctx)
        assertEquals(listOf(offer, chunk), seen)
    }

    @Test
    fun transferIdOfReadsEveryFileCase() {
        assertEquals("a", transferIdOf(Envelope.newBuilder().setFileOffer(FileOffer.newBuilder().setTransferId("a")).build()))
        assertEquals("b", transferIdOf(Envelope.newBuilder().setFileChunk(FileChunk.newBuilder().setTransferId("b")).build()))
        assertEquals("", transferIdOf(Envelope.newBuilder().build()))
    }
}
