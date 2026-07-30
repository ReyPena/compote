package app.compote.session

import app.compote.protocol.gen.Envelope

/**
 * The phone's CONTACTS feature module (PROTOCOL.md §8.10). It OWNS the Contact* body cases (Envelope
 * 45-48) so the [app.compote.session.PacketRouter] has a single, defined home for each (forward-
 * compatible), and forwards every inbound Contact* frame verbatim to [onFrame] — the [ContactsController],
 * which acts on the Mac-initiated requests (browse/search/detail) and gates itself on `contacts` + a
 * live session. READ-ONLY: no write path exists and no CONTACTS write permission is ever requested.
 *
 * The phone is the PRODUCER of `ContactsList` / `ContactDetail` (it sends them; the Mac receives), so
 * those inbound cases are no-ops in the controller — present here only to satisfy the router's
 * single-owner contract.
 *
 * Declares no STATIC capabilities: `contacts` is a dynamic toggle (toggle on AND READ_CONTACTS granted)
 * advertised via `CapabilityUpdate` / the handshake identity — never a fixed advertisement, never a
 * trust input. The controller enforces the capability gate before acting.
 *
 * PRIVACY: never logs — only the router demux happens here; no name / number / email / org surfaces.
 */
public class ContactsPlugin(private val onFrame: (Envelope) -> Unit) : Plugin {
    override val incomingCapabilities: Set<String> = emptySet()
    override val outgoingCapabilities: Set<String> = emptySet()
    override val handledBodyCases: Set<Envelope.BodyCase> = CONTACTS_BODY_CASES

    override fun onEnvelope(envelope: Envelope, context: PluginContext) {
        onFrame(envelope)
    }
}
