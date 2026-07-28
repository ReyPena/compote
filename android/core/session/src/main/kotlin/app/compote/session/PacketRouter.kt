package app.compote.session

import app.compote.protocol.gen.Envelope

/** Demuxes an inbound Envelope to the plugin that owns its body case. Unknown/unowned cases are ignored (forward-compatible). */
class PacketRouter(private val registry: PluginRegistry) {
    fun route(envelope: Envelope, context: PluginContext) {
        val plugin = registry.pluginFor(envelope.bodyCase) ?: return
        plugin.onEnvelope(envelope, context)
    }
}
