package app.compote.session

import app.compote.protocol.gen.Envelope
import java.io.InputStream
import java.nio.file.Path

/**
 * Pure, Android-free model + seams for the phone's file-transfer feature (PROTOCOL.md §8.7). The
 * blocking cross-language transfer engine lives in `:core:transport`
 * ([app.compote.transport.FileSender] / [app.compote.transport.FileReceiver]); everything here is the
 * app-side wiring around it — a controller ([FileTransferController]) drives the engine over a
 * [QueueFrameChannel] fed by the [FilePlugin], stages an outbound pick, and publishes a completed
 * receive to the user's Downloads via the [FileStore] seam.
 *
 * PRIVACY: transfer models carry only ids / display names / byte counts — never file contents. The
 * controller/bridge log at most a transfer id + size, never a path or content.
 */

/**
 * Hard cap on a single transfer (either direction). An offer larger than this is declined.
 * SHARED cross-device ceiling — MUST equal the macOS agent's cap (see Swift FileTransferModel); 4 GiB.
 */
public const val FILE_MAX_BYTES: Long = 4L * 1024 * 1024 * 1024 // 4 GiB

/** Headroom kept free at the staging (cache) location on top of the offered size before accepting. */
public const val FILE_FREE_SPACE_MARGIN: Long = 32L * 1024 * 1024 // 32 MiB

/** Which way a transfer flows relative to the phone. */
public enum class FileDirection { INCOMING, OUTGOING }

/** Terminal-or-live status of a transfer, mirrored to the UI. */
public enum class FileStatus { ACTIVE, COMPLETED, CANCELLED, FAILED }

/**
 * An immutable snapshot of one transfer for the UI. [id] is the wire `transfer_id`; [bytes]/[total]
 * drive the progress bar; [status] gates the cancel affordance (only [FileStatus.ACTIVE] is cancelable).
 */
public data class FileTransferInfo(
    val id: String,
    val name: String,
    val direction: FileDirection,
    val bytes: Long,
    val total: Long,
    val status: FileStatus,
)

/**
 * The narrow seam over the destination store (Android `MediaStore`/Downloads) so the controller is
 * JVM-testable with a fake. [publishToDownloads] copies a fully-received, verified temp file into the
 * user's Downloads under [displayName] (scoped storage; collisions resolved by the store) and returns
 * a non-null id/uri on success. [freeSpace] is the usable bytes at the staging location, for the
 * pre-accept space check.
 */
public interface FileStore {
    public fun publishToDownloads(source: Path, displayName: String, mime: String): String?

    public fun freeSpace(): Long
}

/**
 * The narrow seam over an outbound pick (an Android content URI) so the controller is JVM-testable
 * with a fake. The controller streams [openStream] into a temp file (never buffering the whole file in
 * memory) before handing that path to the engine — so a `content://` URI with no real filesystem path
 * can still be offered + streamed. [size] < 0 means unknown (rejected: the offer needs a real size).
 */
public interface FileSource {
    public val displayName: String
    public val mime: String
    public val size: Long

    public fun openStream(): InputStream
}

/**
 * Whether an inbound offer of [size] bytes may be accepted: within [maxBytes] AND the staging location
 * has room for TWO copies plus [FILE_FREE_SPACE_MARGIN]. Two copies because the received file lands in
 * cache (the staging `.part`) AND is then COPIED into Downloads during publish — both coexist at peak
 * (P2-9). Pure so the size-cap / free-space decline is testable without a device. A negative/absurd
 * size fails closed; [maxBytes] is checked first so `2 * size` can never overflow.
 */
public fun fileOfferAcceptable(size: Long, freeSpace: Long, maxBytes: Long = FILE_MAX_BYTES): Boolean {
    if (size < 0 || size > maxBytes) return false
    return freeSpace >= 2 * size + FILE_FREE_SPACE_MARGIN
}

/**
 * Whether an OUTBOUND send of [size] bytes may be staged: within [maxBytes] AND the staging (cache)
 * location has room for a SINGLE staged copy plus [FILE_FREE_SPACE_MARGIN]. Only one copy — the staged
 * temp is streamed straight to the peer and deleted, never republished locally (P2-2). Pure/testable;
 * a negative/absurd size fails closed.
 */
public fun outboundStageAcceptable(size: Long, freeSpace: Long, maxBytes: Long = FILE_MAX_BYTES): Boolean {
    if (size < 0 || size > maxBytes) return false
    return freeSpace >= size + FILE_FREE_SPACE_MARGIN
}

/** The wire `transfer_id` carried by any File* body case, or "" for a non-file / unset envelope. */
public fun transferIdOf(env: Envelope): String = when {
    env.hasFileOffer() -> env.fileOffer.transferId
    env.hasFileAccept() -> env.fileAccept.transferId
    env.hasFileChunk() -> env.fileChunk.transferId
    env.hasFileComplete() -> env.fileComplete.transferId
    env.hasFileCancel() -> env.fileCancel.transferId
    else -> ""
}

/** The Envelope body cases the [FilePlugin] owns (PROTOCOL.md §8.7, Envelope fields 28-32). */
public val FILE_BODY_CASES: Set<Envelope.BodyCase> = setOf(
    Envelope.BodyCase.FILE_OFFER,
    Envelope.BodyCase.FILE_ACCEPT,
    Envelope.BodyCase.FILE_CHUNK,
    Envelope.BodyCase.FILE_COMPLETE,
    Envelope.BodyCase.FILE_CANCEL,
)
