package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.assertDoesNotThrow

private class RecordingPlugin(case: Envelope.BodyCase) : Plugin {
    override val incomingCapabilities = emptySet<String>()
    override val outgoingCapabilities = emptySet<String>()
    override val handledBodyCases = setOf(case)
    var received: Envelope? = null
    var ctxDeviceId: String? = null
    override fun onEnvelope(envelope: Envelope, context: PluginContext) {
        received = envelope; ctxDeviceId = context.deviceId
    }
}

private class FakeContext(override val deviceId: String) : PluginContext {
    override fun send(envelope: Envelope) {}
}

class PacketRouterTest {
    private fun pingEnv(msg: String) = Envelope.newBuilder()
        .setProtocolVersion(1).setPing(Ping.newBuilder().setMessage(msg).build()).build()

    @Test
    fun routesToOwningPlugin() {
        val reg = PluginRegistry()
        val ping = RecordingPlugin(Envelope.BodyCase.PING)
        reg.register(ping)
        PacketRouter(reg).route(pingEnv("hi"), FakeContext("dev-1"))
        assertEquals("hi", ping.received!!.ping.message)
        assertEquals("dev-1", ping.ctxDeviceId)
    }

    @Test
    fun ignoresUnregisteredBodyCaseWithoutThrowing() {
        val reg = PluginRegistry() // no plugins
        val ping = RecordingPlugin(Envelope.BodyCase.BATTERY)
        reg.register(ping)
        // route a PING envelope — no PING plugin registered
        assertDoesNotThrow { PacketRouter(reg).route(pingEnv("x"), FakeContext("d")) }
        assertNull(ping.received) // battery plugin not invoked for a ping
    }

    @Test
    fun ignoresEmptyBody() {
        val reg = PluginRegistry()
        val env = Envelope.newBuilder().setProtocolVersion(1).build() // BODY_NOT_SET
        assertDoesNotThrow { PacketRouter(reg).route(env, FakeContext("d")) }
    }
}
