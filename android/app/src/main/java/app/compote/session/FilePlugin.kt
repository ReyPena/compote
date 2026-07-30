package app.compote.session

import app.compote.protocol.gen.Envelope

/**
 * The phone's file-transfer feature module. It OWNS the File* body cases (Envelope 28-32) so the
 * [PacketRouter] has a single, defined home for each (forward-compatible). File transfer is
 * BIDIRECTIONAL: every inbound File* frame — a Mac-initiated `FileOffer`, or an `FileAccept`/
 * `FileChunk`/`FileComplete`/`FileCancel` for a transfer in flight in either direction — is forwarded
 * to [onFrame], which the [FileTransferController] demuxes by `transfer_id`. The OUTBOUND direction is
 * driven by the controller's [FileTransferController.sendFile], not the router.
 *
 * Declares no STATIC capabilities: `files` is a dynamic toggle advertised via `CapabilityUpdate` / the
 * handshake identity (matching [NotificationPlugin] / [ClipboardPlugin]), never a fixed plugin
 * advertisement and never a trust input. The controller itself enforces the capability gate before
 * acting on an inbound offer.
 *
 * PRIVACY: never logs file contents, paths, or names — only the router demux happens here.
 */
public class FilePlugin(private val onFrame: (Envelope) -> Unit) : Plugin {
    override val incomingCapabilities: Set<String> = emptySet()
    override val outgoingCapabilities: Set<String> = emptySet()
    override val handledBodyCases: Set<Envelope.BodyCase> = FILE_BODY_CASES

    override fun onEnvelope(envelope: Envelope, context: PluginContext) {
        onFrame(envelope)
    }
}
