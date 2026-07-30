package app.compote.session

import app.compote.protocol.gen.Envelope

/**
 * Handles the inbound `CapabilityRequest` (Mac→phone, PROTOCOL.md §8.4). Owns the
 * [Envelope.BodyCase.CAPABILITY_REQUEST] body case so the [PacketRouter] has a defined single-owner
 * home for it, and forwards the requested capability id to [onRequest] — which brings the app forward
 * and surfaces THAT capability's OS permission prompt. It NEVER auto-enables (the user must still
 * grant); the authoritative result is whatever the phone reports back in its next `CapabilityUpdate`.
 *
 * Declares no static capabilities: the phone's live enabled set is dynamic (driven by the toggles +
 * granted state via `CapabilityUpdate`), not a fixed handshake advertisement. Never a trust input.
 */
class CapabilityRequestPlugin(private val onRequest: (String) -> Unit) : Plugin {
    override val incomingCapabilities: Set<String> = emptySet()
    override val outgoingCapabilities: Set<String> = emptySet()
    override val handledBodyCases: Set<Envelope.BodyCase> = setOf(Envelope.BodyCase.CAPABILITY_REQUEST)

    override fun onEnvelope(envelope: Envelope, context: PluginContext) {
        if (envelope.hasCapabilityRequest()) {
            onRequest(envelope.capabilityRequest.capability)
        }
    }
}
