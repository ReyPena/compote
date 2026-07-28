package app.compote.session

import app.compote.protocol.gen.Envelope

/** Registers plugins, aggregates their capabilities, and maps an inbound Envelope body case to its owning plugin. */
class PluginRegistry {
    private val plugins = ArrayList<Plugin>()
    private val byBodyCase = HashMap<Envelope.BodyCase, Plugin>()

    fun register(plugin: Plugin) {
        for (case in plugin.handledBodyCases) {
            val existing = byBodyCase[case]
            require(existing == null) { "body case $case already handled by another plugin" }
        }
        plugins.add(plugin)
        for (case in plugin.handledBodyCases) byBodyCase[case] = plugin
    }

    val incomingCapabilities: Set<String>
        get() = plugins.flatMap { it.incomingCapabilities }.toSet()

    val outgoingCapabilities: Set<String>
        get() = plugins.flatMap { it.outgoingCapabilities }.toSet()

    fun pluginFor(bodyCase: Envelope.BodyCase): Plugin? = byBodyCase[bodyCase]
}
