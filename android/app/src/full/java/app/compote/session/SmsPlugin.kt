package app.compote.session

import app.compote.protocol.gen.Envelope

/**
 * The phone's MESSAGES / SMS feature module (PROTOCOL.md §8.9), present in the `full` (sideload) flavor
 * ONLY. It OWNS the Sms* body cases (Envelope 38-44) so the [app.compote.session.PacketRouter] has a
 * single, defined home for each (forward-compatible), and forwards every inbound Sms* frame verbatim to
 * [onFrame] — the [SmsController], which acts on the Mac-initiated requests (conversations/thread/send)
 * and gates itself on `messages` + a live session.
 *
 * The phone is the PRODUCER of `SmsConversationList` / `SmsThread` / `SmsSendResult` / `SmsIncoming` (it
 * sends them; the Mac receives), so those inbound cases are no-ops in the controller — present here only
 * to satisfy the router's single-owner contract.
 *
 * Declares no STATIC capabilities: `messages` is a dynamic toggle (toggle on AND READ_SMS/RECEIVE_SMS
 * granted) advertised via `CapabilityUpdate` / the handshake identity — never a fixed advertisement,
 * never a trust input. The controller enforces the capability gate before acting.
 *
 * PRIVACY: never logs — only the router demux happens here; no body / address / snippet surfaces.
 */
public class SmsPlugin(private val onFrame: (Envelope) -> Unit) : Plugin {
    override val incomingCapabilities: Set<String> = emptySet()
    override val outgoingCapabilities: Set<String> = emptySet()
    override val handledBodyCases: Set<Envelope.BodyCase> = SMS_BODY_CASES

    override fun onEnvelope(envelope: Envelope, context: PluginContext) {
        onFrame(envelope)
    }
}
