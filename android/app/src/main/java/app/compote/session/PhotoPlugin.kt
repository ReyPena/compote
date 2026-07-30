package app.compote.session

import app.compote.protocol.gen.Envelope

/**
 * The phone's PHOTOS feature module (PROTOCOL.md §8.8). It OWNS the Photo* body cases (Envelope 33-37)
 * so the [app.compote.session.PacketRouter] has a single, defined home for each (forward-compatible),
 * and forwards every inbound Photo* frame verbatim to [onFrame] — the [PhotoController], which acts on
 * the Mac-initiated requests (library/thumbnail/download) and gates itself on `photos` + a live session.
 *
 * The phone is the PRODUCER of `PhotoListing` / `PhotoThumbnail` (it sends them; the Mac receives), so
 * those inbound cases are no-ops in the controller — present here only to satisfy the router's
 * single-owner contract. Full-resolution originals ride the file engine (§8.7), owned by [FilePlugin];
 * this plugin never touches File* frames.
 *
 * Declares no STATIC capabilities: `photos` is a dynamic toggle (toggle on AND READ_MEDIA_* granted)
 * advertised via `CapabilityUpdate` / the handshake identity — never a fixed advertisement, never a
 * trust input. The controller enforces the capability gate before acting.
 *
 * PRIVACY: never logs — only the router demux happens here; no name / id / EXIF surfaces.
 */
public class PhotoPlugin(private val onFrame: (Envelope) -> Unit) : Plugin {
    override val incomingCapabilities: Set<String> = emptySet()
    override val outgoingCapabilities: Set<String> = emptySet()
    override val handledBodyCases: Set<Envelope.BodyCase> = PHOTO_BODY_CASES

    override fun onEnvelope(envelope: Envelope, context: PluginContext) {
        onFrame(envelope)
    }
}
