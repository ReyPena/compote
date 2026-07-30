package app.compote.session

import app.compote.protocol.gen.ContactRequest
import app.compote.protocol.gen.ContactsRequest
import app.compote.protocol.gen.Envelope
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The [ContactsPlugin] must OWN every Contact* body case (so the [PacketRouter] has a single home) and
 * forward each inbound Contact* frame verbatim to its sink (the [ContactsController]).
 */
class ContactsPluginTest {

    private val ctx = object : PluginContext {
        override val deviceId = "peer"
        override fun send(envelope: Envelope) = Unit
    }

    @Test
    fun ownsAllContactBodyCases() {
        val plugin = ContactsPlugin { }
        assertEquals(
            setOf(
                Envelope.BodyCase.CONTACTS_REQUEST,
                Envelope.BodyCase.CONTACTS_LIST,
                Envelope.BodyCase.CONTACT_REQUEST,
                Envelope.BodyCase.CONTACT_DETAIL,
            ),
            plugin.handledBodyCases,
        )
        // Static capability sets are empty (contacts is a dynamic toggle, never a fixed advertisement).
        assertTrue(plugin.incomingCapabilities.isEmpty())
        assertTrue(plugin.outgoingCapabilities.isEmpty())
    }

    @Test
    fun forwardsInboundFramesToSink() {
        val seen = ArrayList<Envelope>()
        val plugin = ContactsPlugin { seen.add(it) }
        val list = Envelope.newBuilder()
            .setContactsRequest(ContactsRequest.newBuilder().setLimit(10).setQuery("a")).build()
        val detail = Envelope.newBuilder()
            .setContactRequest(ContactRequest.newBuilder().setId("42")).build()
        plugin.onEnvelope(list, ctx)
        plugin.onEnvelope(detail, ctx)
        assertEquals(listOf(list, detail), seen)
    }
}
