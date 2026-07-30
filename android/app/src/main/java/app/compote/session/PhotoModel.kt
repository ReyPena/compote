package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.PhotoItem
import app.compote.protocol.gen.PhotoListing
import app.compote.protocol.gen.PhotoThumbnail
import com.google.protobuf.ByteString
import java.nio.charset.StandardCharsets
import java.util.Base64

/**
 * Pure, Android-free model + seams for the phone's PHOTOS feature (browse + thumbnails + download;
 * PROTOCOL.md §8.8). The Mac drives everything: it pages the phone's library, requests thumbnails for
 * the visible cells, and pulls an original — which REUSES the verified file engine (§8.7), never a
 * parallel transfer path. Everything here is JVM-testable with a fake [PhotoSource]; the Android
 * MediaStore/thumbnail/ContentResolver wiring lives in [PhotoBridge].
 *
 * PRIVACY: the library listing + thumbnails are SENSITIVE. They ride ONLY the encrypted session while
 * `photos` is enabled; nothing here caches them at rest and nothing logs a name / id / EXIF. Models
 * carry only the opaque MediaStore-derived handles the Mac needs to request a thumbnail or a download.
 */

/** Thumbnail budget (§8.8): long edge and JPEG payload ceiling so a grid of cells fits the frame budget. */
public const val PHOTO_THUMBNAIL_MAX_EDGE: Int = 256
public const val PHOTO_THUMBNAIL_MAX_BYTES: Int = 32 * 1024 // ~32 KB — never a full-res image

/** Paging bounds: the phone clamps an over-large / unset `limit` so a page can't be abused to exfiltrate. */
public const val PHOTO_PAGE_DEFAULT: Int = 60
public const val PHOTO_PAGE_MAX: Int = 200

/** Cap on the ids honored in a single [app.compote.protocol.gen.PhotoThumbnailRequest] batch (throttle). */
public const val PHOTO_THUMBNAIL_BATCH_MAX: Int = 96

/**
 * One MediaStore row mapped to the fields the Mac needs — the JVM-testable shape a [PhotoSource]
 * returns. [id] is an opaque phone-local handle (a MediaStore id/URI), NEVER a filesystem path.
 */
public data class PhotoRow(
    val id: String,
    val name: String,
    val takenAtMs: Long,
    val size: Long,
    val mime: String,
    val width: Int,
    val height: Int,
    val isVideo: Boolean,
    val durationMs: Long,
)

/** A downscaled JPEG thumbnail produced within the [PHOTO_THUMBNAIL_MAX_BYTES] budget. */
public class PhotoThumbnailData(
    public val jpeg: ByteArray,
    public val width: Int,
    public val height: Int,
)

/**
 * The opaque paging continuation: the (takenAtMs, id) of the last item of a page. The next page returns
 * items strictly OLDER than this (takenAtMs desc, id desc tiebreak), so paging is stable across ties.
 */
public data class PhotoCursor(val takenAtMs: Long, val id: String)

/** A resolved query for one page: at most [limit], taken strictly before [beforeMs] (0 => no bound),
 *  strictly older than [after] (null => first page). Newest-first. */
public data class PhotoQuery(val limit: Int, val beforeMs: Long, val after: PhotoCursor?)

/**
 * The narrow seam over the Android photo library so the [PhotoController] is JVM-testable with a fake.
 * All calls run off the caller's thread (the controller offloads them). Implementations MUST NOT log a
 * name/id/EXIF and MUST bound memory (thumbnails use `loadThumbnail`/inSampleSize, never a full decode).
 */
public interface PhotoSource {
    /** A page of rows, newest-first, honoring [PhotoQuery.beforeMs] + [PhotoQuery.after]. */
    public fun page(query: PhotoQuery): List<PhotoRow>

    /** A downscaled JPEG for [id] within [maxEdge] px long edge + [maxBytes], or null if id is unknown. */
    public fun thumbnail(id: String, maxEdge: Int, maxBytes: Int): PhotoThumbnailData?

    /** Resolve [id] to a [FileSource] for the original download, or null if id is unknown. */
    public fun original(id: String): FileSource?
}

/** The Envelope body cases the [PhotoPlugin] OWNS (PROTOCOL.md §8.8, Envelope fields 33-37). */
public val PHOTO_BODY_CASES: Set<Envelope.BodyCase> = setOf(
    Envelope.BodyCase.PHOTO_LIBRARY_REQUEST,
    Envelope.BodyCase.PHOTO_LISTING,
    Envelope.BodyCase.PHOTO_THUMBNAIL_REQUEST,
    Envelope.BodyCase.PHOTO_THUMBNAIL,
    Envelope.BodyCase.PHOTO_DOWNLOAD_REQUEST,
)

/** Clamp a requested page size to `[1, PHOTO_PAGE_MAX]`, defaulting an unset/absurd value. Pure. */
public fun clampPhotoLimit(requested: Int): Int = when {
    requested <= 0 -> PHOTO_PAGE_DEFAULT
    requested > PHOTO_PAGE_MAX -> PHOTO_PAGE_MAX
    else -> requested
}

/** Map a [PhotoRow] to the wire [PhotoItem]. Pure. */
public fun photoItemOf(row: PhotoRow): PhotoItem =
    PhotoItem.newBuilder()
        .setId(row.id)
        .setName(row.name)
        .setTakenAtMs(row.takenAtMs)
        .setSize(row.size)
        .setMime(row.mime)
        .setWidth(row.width)
        .setHeight(row.height)
        .setIsVideo(row.isVideo)
        .setDurationMs(row.durationMs)
        .build()

/** Encode a [PhotoCursor] to an opaque wire string (base64 of `takenAtMs\nid`). Pure. */
public fun encodePhotoCursor(cursor: PhotoCursor): String {
    val raw = "${cursor.takenAtMs}\n${cursor.id}".toByteArray(StandardCharsets.UTF_8)
    return Base64.getUrlEncoder().withoutPadding().encodeToString(raw)
}

/** Decode an opaque cursor produced by [encodePhotoCursor]; null on empty/malformed (=> first page). */
public fun decodePhotoCursor(encoded: String): PhotoCursor? {
    if (encoded.isEmpty()) return null
    return runCatching {
        val raw = String(Base64.getUrlDecoder().decode(encoded), StandardCharsets.UTF_8)
        val nl = raw.indexOf('\n')
        if (nl < 0) return null
        PhotoCursor(raw.substring(0, nl).toLong(), raw.substring(nl + 1))
    }.getOrNull()
}

/**
 * The `next_cursor` for a page: empty when the page under-filled [limit] (end of library), else the
 * last row's cursor so the Mac can ask for the following page. Pure.
 */
public fun nextPhotoCursor(rows: List<PhotoRow>, limit: Int): String =
    if (rows.size < limit || rows.isEmpty()) "" else encodePhotoCursor(PhotoCursor(rows.last().takenAtMs, rows.last().id))

/**
 * The decode factor for a thumbnail: the largest power-of-two `inSampleSize` that keeps the DOWNSCALED
 * long edge >= [maxEdge] (so BitmapFactory decodes a small bitmap — never the full-res image into RAM).
 * Pure so the memory-bounding math is testable without a device. Returns 1 for a small/degenerate image.
 */
public fun thumbnailSampleSize(width: Int, height: Int, maxEdge: Int): Int {
    val longEdge = maxOf(width, height)
    if (longEdge <= 0 || maxEdge <= 0) return 1
    var sample = 1
    while (longEdge / (sample * 2) >= maxEdge) sample *= 2
    return sample
}

/**
 * The target pixel dimensions for a thumbnail whose long edge is capped at [maxEdge], preserving aspect
 * ratio. Never upscales (a smaller source is returned as-is). Pure.
 */
public fun thumbnailTargetSize(width: Int, height: Int, maxEdge: Int): Pair<Int, Int> {
    if (width <= 0 || height <= 0) return width to height
    val longEdge = maxOf(width, height)
    if (longEdge <= maxEdge) return width to height
    val scale = maxEdge.toDouble() / longEdge
    val w = maxOf(1, Math.round(width * scale).toInt())
    val h = maxOf(1, Math.round(height * scale).toInt())
    return w to h
}

/** Build the [PhotoListing] reply Envelope for a page. Pure. */
public fun photoListingEnvelope(items: List<PhotoItem>, nextCursor: String): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setPhotoListing(PhotoListing.newBuilder().addAllItems(items).setNextCursor(nextCursor))
        .build()

/** Build the [PhotoThumbnail] reply Envelope for one id. Pure. */
public fun photoThumbnailEnvelope(id: String, data: PhotoThumbnailData): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setPhotoThumbnail(
            PhotoThumbnail.newBuilder()
                .setId(id)
                .setJpeg(ByteString.copyFrom(data.jpeg))
                .setWidth(data.width)
                .setHeight(data.height),
        )
        .build()
