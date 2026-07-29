package app.compote

import app.compote.protocol.FrameCodec
import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Ping
import app.compote.session.ConnectionState
import app.compote.session.DeviceRoster
import app.compote.session.PacketRouter
import app.compote.session.Plugin
import app.compote.session.PluginContext
import app.compote.session.PluginRegistry

data class SelfTestResult(val passed: Boolean, val lines: List<String>)

/** Exercises the real protocol codec + session router + device roster in-process (no network/crypto). */
object SelfTest {
    fun run(): SelfTestResult {
        val lines = mutableListOf<String>()
        var ok = true

        // 1. Protocol codec round-trip (:core:protocol FrameCodec + protobuf)
        val env = Envelope.newBuilder()
            .setProtocolVersion(1)
            .setPing(Ping.newBuilder().setMessage("hello").build())
            .build()
        val decoded = FrameCodec.decode(FrameCodec.encode(env))
        val codecOk = decoded.ping.message == "hello"
        ok = ok && codecOk
        lines += "codec round-trip: ${if (codecOk) "OK" else "FAIL"}"

        // 2. Session routing (:core:session PacketRouter -> Plugin by body case)
        var routed: String? = null
        val plugin = object : Plugin {
            override val incomingCapabilities = setOf("compote.ping")
            override val outgoingCapabilities = setOf("compote.ping")
            override val handledBodyCases = setOf(Envelope.BodyCase.PING)
            override fun onEnvelope(envelope: Envelope, context: PluginContext) {
                routed = envelope.ping.message
            }
        }
        val registry = PluginRegistry().apply { register(plugin) }
        val ctx = object : PluginContext {
            override val deviceId = "self"
            override fun send(envelope: Envelope) {}
        }
        PacketRouter(registry).route(env, ctx)
        val routeOk = routed == "hello"
        ok = ok && routeOk
        lines += "session routing: ${if (routeOk) "OK" else "FAIL"}"
        lines += "capabilities: ${registry.incomingCapabilities}"

        // 3. Device roster + state machine (:core:session)
        val roster = DeviceRoster()
        roster.upsert("peer-1", displayName = "Test Peer")
        roster.updateState("peer-1", ConnectionState.PAIRING)
        val device = roster.updateState("peer-1", ConnectionState.CONNECTED)
        val rosterOk = device.state == ConnectionState.CONNECTED
        ok = ok && rosterOk
        lines += "roster state: ${device.state} (${if (rosterOk) "OK" else "FAIL"})"

        return SelfTestResult(ok, lines)
    }
}
