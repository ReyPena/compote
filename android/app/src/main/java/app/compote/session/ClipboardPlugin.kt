package app.compote.session

import app.compote.protocol.gen.Envelope

/**
 * The phone's clipboard feature module. It OWNS the `Clipboard` body case so the [PacketRouter] has a
 * single, defined home for it (forward-compatible). Clipboard is BIDIRECTIONAL: an inbound Mac
 * `Clipboard` is forwarded to [onInbound] (which applies it best-effort via the [ClipboardBridge]);
 * the OUTBOUND direction is driven by the bridge's clip listener + the manual action, not the router.
 *
 * Declares no STATIC capabilities: `clipboard` is a dynamic toggle advertised via `CapabilityUpdate` /
 * the handshake identity (matching [NotificationPlugin] / [CapabilityRequestPlugin]), never a fixed
 * plugin advertisement and never a trust input.
 *
 * PRIVACY: never logs the clipboard text.
 */
public class ClipboardPlugin(private val onInbound: (Envelope) -> Unit) : Plugin {
    override val incomingCapabilities: Set<String> = emptySet()
    override val outgoingCapabilities: Set<String> = emptySet()
    override val handledBodyCases: Set<Envelope.BodyCase> = setOf(Envelope.BodyCase.CLIPBOARD)

    override fun onEnvelope(envelope: Envelope, context: PluginContext) {
        if (envelope.hasClipboard()) onInbound(envelope)
    }
}
