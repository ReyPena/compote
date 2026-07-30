package app.compote.session

import app.compote.protocol.gen.Envelope

/**
 * The phone's battery feature module. It is a PRODUCER: it advertises the [Capabilities.BATTERY]
 * capability OUTGOING (the phone sends `Battery` reports; the Mac receives them) and owns the
 * `Battery` body case so the router has a defined home for it. The phone does not act on inbound
 * battery frames (it has no reason to receive its peer's battery here), so [onEnvelope] is a no-op —
 * present only to satisfy the router's single-owner contract and stay forward-compatible.
 */
object BatteryPlugin : Plugin {
    override val incomingCapabilities: Set<String> = emptySet()
    override val outgoingCapabilities: Set<String> = setOf(Capabilities.BATTERY)
    override val handledBodyCases: Set<Envelope.BodyCase> = setOf(Envelope.BodyCase.BATTERY)
    override fun onEnvelope(envelope: Envelope, context: PluginContext) = Unit
}
