package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.PhotoLibraryRequest
import app.compote.protocol.gen.PhotoThumbnailRequest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The [PhotoPlugin] must OWN every Photo* body case (so the [PacketRouter] has a single home) and
 * forward each inbound Photo* frame verbatim to its sink (the [PhotoController]).
 */
class PhotoPluginTest {

    private val ctx = object : PluginContext {
        override val deviceId = "peer"
        override fun send(envelope: Envelope) = Unit
    }

    @Test
    fun ownsAllPhotoBodyCases() {
        val plugin = PhotoPlugin { }
        assertEquals(
            setOf(
                Envelope.BodyCase.PHOTO_LIBRARY_REQUEST,
                Envelope.BodyCase.PHOTO_LISTING,
                Envelope.BodyCase.PHOTO_THUMBNAIL_REQUEST,
                Envelope.BodyCase.PHOTO_THUMBNAIL,
                Envelope.BodyCase.PHOTO_DOWNLOAD_REQUEST,
            ),
            plugin.handledBodyCases,
        )
        // Static capability sets are empty (photos is a dynamic toggle, never a fixed advertisement).
        assertTrue(plugin.incomingCapabilities.isEmpty())
        assertTrue(plugin.outgoingCapabilities.isEmpty())
    }

    @Test
    fun forwardsInboundFramesToSink() {
        val seen = ArrayList<Envelope>()
        val plugin = PhotoPlugin { seen.add(it) }
        val lib = Envelope.newBuilder()
            .setPhotoLibraryRequest(PhotoLibraryRequest.newBuilder().setLimit(10)).build()
        val thumbs = Envelope.newBuilder()
            .setPhotoThumbnailRequest(PhotoThumbnailRequest.newBuilder().addIds("a")).build()
        plugin.onEnvelope(lib, ctx)
        plugin.onEnvelope(thumbs, ctx)
        assertEquals(listOf(lib, thumbs), seen)
    }
}
