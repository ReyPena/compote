package app.compote.session

import app.compote.protocol.gen.Envelope

/** The narrow seam a plugin uses to identify the peer and send a reply. Implemented by the transport wiring. */
interface PluginContext {
    val deviceId: String
    fun send(envelope: Envelope)
}

/** A feature module (sms, notifications, battery, …). Declares its capabilities and the Envelope body cases it owns. */
interface Plugin {
    val incomingCapabilities: Set<String>
    val outgoingCapabilities: Set<String>
    val handledBodyCases: Set<Envelope.BodyCase>
    fun onEnvelope(envelope: Envelope, context: PluginContext)
}
