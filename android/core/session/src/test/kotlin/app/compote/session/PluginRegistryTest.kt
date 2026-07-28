package app.compote.session

import app.compote.protocol.gen.Envelope
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertSame
import org.junit.jupiter.api.assertThrows

private class FakePlugin(
    override val incomingCapabilities: Set<String>,
    override val outgoingCapabilities: Set<String>,
    override val handledBodyCases: Set<Envelope.BodyCase>,
) : Plugin {
    var received: Envelope? = null
    override fun onEnvelope(envelope: Envelope, context: PluginContext) { received = envelope }
}

class PluginRegistryTest {
    @Test
    fun aggregatesCapabilityUnionAcrossPlugins() {
        val reg = PluginRegistry()
        reg.register(FakePlugin(setOf("ping"), setOf("ping"), setOf(Envelope.BodyCase.PING)))
        reg.register(FakePlugin(setOf("battery"), setOf(), setOf(Envelope.BodyCase.BATTERY)))
        assertEquals(setOf("ping", "battery"), reg.incomingCapabilities)
        assertEquals(setOf("ping"), reg.outgoingCapabilities)
    }

    @Test
    fun mapsBodyCaseToOwningPlugin() {
        val reg = PluginRegistry()
        val ping = FakePlugin(setOf("ping"), setOf("ping"), setOf(Envelope.BodyCase.PING))
        reg.register(ping)
        assertSame(ping, reg.pluginFor(Envelope.BodyCase.PING))
        assertNull(reg.pluginFor(Envelope.BodyCase.BATTERY)) // unregistered
    }

    @Test
    fun rejectsTwoPluginsClaimingSameBodyCase() {
        val reg = PluginRegistry()
        reg.register(FakePlugin(setOf(), setOf(), setOf(Envelope.BodyCase.PING)))
        assertThrows<IllegalArgumentException> {
            reg.register(FakePlugin(setOf(), setOf(), setOf(Envelope.BodyCase.PING)))
        }
    }
}
