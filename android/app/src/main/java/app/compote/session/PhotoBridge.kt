package app.compote.session

import android.content.ContentUris
import android.content.Context
import android.database.Cursor
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.util.Size
import app.compote.protocol.gen.Envelope
import java.io.ByteArrayOutputStream
import java.io.InputStream

/**
 * The process-wide seam joining the photos actors: the [app.compote.pairing.PairingViewModel] (live
 * session send + `photos` capability state) and the [PhotoPlugin] on the session reader thread (inbound
 * Photo* requests). All logic lives in the injectable, Android-free [PhotoController]; this object only
 * supplies the Android pieces — a [MediaStorePhotoSource] over the [android.content.ContentResolver] —
 * and delegates the ORIGINAL download to the shared file engine via [FileTransferBridge] (§8.7 reuse,
 * NOT a parallel path).
 *
 * Gating: the controller serves ONLY while `photos` is enabled (toggle on AND READ_MEDIA_* granted) AND
 * a session is live; a disconnect clears the session so nothing more is served. Threading: [onInboundFrame]
 * arrives on the reader thread and is handed straight to the controller, which offloads every MediaStore
 * read / thumbnail decode / reply to its own workers (off main, bounded memory).
 *
 * PRIVACY: holds no listing/thumbnail at rest; logs nothing — no name / id / EXIF ever surfaces here.
 */
public object PhotoBridge {
    @Volatile private var controller: PhotoController? = null

    /** MainActivity.onCreate: build the controller once over the app context (idempotent). Main thread. */
    public fun init(context: Context) {
        if (controller != null) return
        val ctx = context.applicationContext
        controller = PhotoController(
            source = MediaStorePhotoSource(ctx),
            // Originals REUSE the verified file engine (§8.7); the shared FileTransferController streams
            // them over the SAME session, gated by us (photos + session), not the `files` toggle.
            sendOriginal = { source -> FileTransferBridge.sendPhotoOriginal(source) },
            // Toggle photos off / revoke mid-download → cancel the in-flight transfer (cleans its temp).
            cancelTransfer = { id -> FileTransferBridge.cancel(id) },
        )
    }

    /** VM: adopt the live session sender on connect, or clear it (null) on disconnect/drop/teardown. */
    public fun setSession(send: ((Envelope) -> Unit)?) {
        controller?.setSession(send)
    }

    /** VM: the `photos` capability is enabled (toggle on AND READ_MEDIA_* granted). */
    public fun setCapabilityEnabled(enabled: Boolean) {
        controller?.setCapabilityEnabled(enabled)
    }

    /** Plugin: an inbound Photo* frame off the session reader thread → hand to the controller. */
    public fun onInboundFrame(envelope: Envelope) {
        controller?.onInboundFrame(envelope)
    }

    /** Test/reset hook. */
    internal fun reset() {
        controller?.setSession(null)
        controller = null
    }
}

/**
 * [PhotoSource] over Android scoped storage (`MediaStore`, no legacy storage perms). Enumerates images
 * + videos newest-first, loads memory-bounded thumbnails, and resolves an id to a streamable original.
 * Each `id` is the item's content URI string (images/video collection) — opaque to the Mac, never a
 * filesystem path, and self-contained so no server-side listing state is cached between requests.
 *
 * PRIVACY: no name/id/EXIF is ever logged; thumbnails are decoded downscaled (loadThumbnail / inSampleSize),
 * never a full-res bitmap into RAM.
 */
public class MediaStorePhotoSource(
    private val context: Context,
    /**
     * Whether VIDEO may be enumerated right now — defaults to the live [CapabilityGrants.videoMediaGranted]
     * read so the query is scoped to the ACTUALLY-granted media types. Injectable for tests. Images are
     * always in scope (photos requires READ_MEDIA_IMAGES); video is added ONLY when this holds, so a
     * partial / images-only grant never queries video (never trips a scoped-storage SecurityException).
     */
    private val videoGranted: () -> Boolean = { CapabilityGrants.videoMediaGranted(context) },
) : PhotoSource {

    private val imagesUri: Uri = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
    private val videoUri: Uri = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
    private val filesUri: Uri = MediaStore.Files.getContentUri("external")

    override fun page(query: PhotoQuery): List<PhotoRow> {
        val resolver = context.contentResolver
        val projection = arrayOf(
            MediaStore.Files.FileColumns._ID,
            MediaStore.Files.FileColumns.DISPLAY_NAME,
            MediaStore.Files.FileColumns.DATE_TAKEN,
            MediaStore.Files.FileColumns.DATE_ADDED,
            MediaStore.Files.FileColumns.SIZE,
            MediaStore.Files.FileColumns.MIME_TYPE,
            MediaStore.Files.FileColumns.WIDTH,
            MediaStore.Files.FileColumns.HEIGHT,
            MediaStore.Files.FileColumns.DURATION,
            MediaStore.Files.FileColumns.MEDIA_TYPE,
        )
        // Canonical newest-first sort key: capture time if known, else the add time (both in ms). The
        // SAME expression backs the sort, the reported taken_at_ms, and the opaque paging cursor, so a
        // 0 capture time counts as unknown here exactly as it does for the rows below.
        val sortKey =
            "COALESCE(NULLIF(${MediaStore.Files.FileColumns.DATE_TAKEN}, 0), ${MediaStore.Files.FileColumns.DATE_ADDED}*1000)"
        // Scope the query to the media types the user ACTUALLY granted (defense-in-depth over the
        // capability gate): images always; video only when READ_MEDIA_VIDEO is held.
        val where = StringBuilder(mediaTypeSelection(includeVideo = videoGranted()))
        val args = ArrayList<String>()
        if (query.beforeMs > 0L) {
            where.append(" AND $sortKey < ?"); args.add(query.beforeMs.toString())
        }
        query.after?.let { a ->
            where.append(" AND ($sortKey < ? OR ($sortKey = ? AND ${MediaStore.Files.FileColumns._ID} < ?))")
            args.add(a.takenAtMs.toString()); args.add(a.takenAtMs.toString()); args.add(afterId(a.id))
        }
        val sortOrder = "$sortKey DESC, ${MediaStore.Files.FileColumns._ID} DESC"

        val rows = ArrayList<PhotoRow>(query.limit)
        resolver.query(filesUri, projection, where.toString(), args.toTypedArray(), sortOrder)?.use { c ->
            val idI = c.getColumnIndexOrThrow(MediaStore.Files.FileColumns._ID)
            val nameI = c.getColumnIndex(MediaStore.Files.FileColumns.DISPLAY_NAME)
            val takenI = c.getColumnIndex(MediaStore.Files.FileColumns.DATE_TAKEN)
            val addedI = c.getColumnIndex(MediaStore.Files.FileColumns.DATE_ADDED)
            val sizeI = c.getColumnIndex(MediaStore.Files.FileColumns.SIZE)
            val mimeI = c.getColumnIndex(MediaStore.Files.FileColumns.MIME_TYPE)
            val wI = c.getColumnIndex(MediaStore.Files.FileColumns.WIDTH)
            val hI = c.getColumnIndex(MediaStore.Files.FileColumns.HEIGHT)
            val durI = c.getColumnIndex(MediaStore.Files.FileColumns.DURATION)
            val typeI = c.getColumnIndexOrThrow(MediaStore.Files.FileColumns.MEDIA_TYPE)
            while (c.moveToNext() && rows.size < query.limit) {
                val id = c.getLong(idI)
                val isVideo = c.getInt(typeI) == MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO
                val uri = ContentUris.withAppendedId(if (isVideo) videoUri else imagesUri, id)
                val takenAt = longOrZero(c, takenI).takeIf { it > 0 } ?: (longOrZero(c, addedI) * 1000)
                rows.add(
                    PhotoRow(
                        id = uri.toString(),
                        name = stringOrEmpty(c, nameI),
                        takenAtMs = takenAt,
                        size = longOrZero(c, sizeI),
                        mime = stringOrEmpty(c, mimeI),
                        width = intOrZero(c, wI),
                        height = intOrZero(c, hI),
                        isVideo = isVideo,
                        durationMs = longOrZero(c, durI),
                    ),
                )
            }
        }
        return rows
    }

    /**
     * The URI behind an [id] the Mac sent back, or null unless it is exactly one that [page] hands out.
     * Opening it as is would let a hostile paired Mac read any provider we can (contacts, for example)
     * with that capability switched off.
     */
    private fun itemUri(id: String): Uri? {
        val rowId = id.substringAfterLast('/').toLongOrNull() ?: return null
        return listOf(imagesUri, videoUri)
            .map { ContentUris.withAppendedId(it, rowId) }
            .firstOrNull { it.toString() == id }
    }

    override fun thumbnail(id: String, maxEdge: Int, maxBytes: Int): PhotoThumbnailData? {
        val uri = itemUri(id) ?: return null
        val bitmap = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                context.contentResolver.loadThumbnail(uri, Size(maxEdge, maxEdge), null)
            } else {
                legacyThumbnail(uri, maxEdge)
            }
        }.getOrNull() ?: return null
        return try {
            encodeWithinBudget(bitmap, maxEdge, maxBytes)
        } finally {
            bitmap.recycle()
        }
    }

    override fun original(id: String): FileSource? {
        val uri = itemUri(id) ?: return null
        val resolver = context.contentResolver
        var name = uri.lastPathSegment ?: "photo"
        var sz = -1L
        runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val ni = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (ni >= 0 && !c.isNull(ni)) name = c.getString(ni)
                    val si = c.getColumnIndex(OpenableColumns.SIZE)
                    if (si >= 0 && !c.isNull(si)) sz = c.getLong(si)
                }
            }
        }
        // A resolvable content URI with no readable size is not offerable (the engine needs a real size).
        if (sz < 0) return null
        val mime = resolver.getType(uri) ?: ""
        val fixedName = name
        val fixedSize = sz
        return object : FileSource {
            override val displayName: String = fixedName
            override val mime: String = mime
            override val size: Long = fixedSize
            override fun openStream(): InputStream =
                resolver.openInputStream(uri) ?: throw java.io.IOException("cannot open original")
        }
    }

    /** Downscale to [maxEdge] (never up) then JPEG-compress, dropping quality until within [maxBytes]. */
    private fun encodeWithinBudget(src: Bitmap, maxEdge: Int, maxBytes: Int): PhotoThumbnailData? {
        val (tw, th) = thumbnailTargetSize(src.width, src.height, maxEdge)
        val scaled = if (tw != src.width || th != src.height) {
            Bitmap.createScaledBitmap(src, maxOf(1, tw), maxOf(1, th), true)
        } else {
            src
        }
        try {
            var quality = 80
            var bytes: ByteArray
            do {
                val out = ByteArrayOutputStream(maxBytes)
                scaled.compress(Bitmap.CompressFormat.JPEG, quality, out)
                bytes = out.toByteArray()
                if (bytes.size <= maxBytes) return PhotoThumbnailData(bytes, scaled.width, scaled.height)
                quality -= 15
            } while (quality >= 30)
            // Best effort still over budget: return null (the controller drops it) rather than blow the frame.
            return null
        } finally {
            if (scaled !== src) scaled.recycle()
        }
    }

    /** API 26-28 (no loadThumbnail): decode the ORIGINAL with an inSampleSize so RAM stays bounded. */
    private fun legacyThumbnail(uri: Uri, maxEdge: Int): Bitmap? {
        val resolver = context.contentResolver
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        val sample = thumbnailSampleSize(bounds.outWidth, bounds.outHeight, maxEdge)
        val opts = BitmapFactory.Options().apply { inSampleSize = sample }
        return resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, opts) }
    }

    /** The numeric id from an item content URI (its last path segment), or "0" if unparseable. */
    private fun afterId(id: String): String =
        runCatching { Uri.parse(id).lastPathSegment }.getOrNull()?.toLongOrNull()?.toString() ?: "0"

    private fun longOrZero(c: Cursor, i: Int): Long = if (i >= 0 && !c.isNull(i)) c.getLong(i) else 0L
    private fun intOrZero(c: Cursor, i: Int): Int = if (i >= 0 && !c.isNull(i)) c.getInt(i) else 0
    private fun stringOrEmpty(c: Cursor, i: Int): String = if (i >= 0 && !c.isNull(i)) c.getString(i) else ""
}

/**
 * The MediaStore `MEDIA_TYPE` predicate for a photo-library page, scoped to the granted media types:
 * images are always in scope; the video type is added ONLY when [includeVideo] (READ_MEDIA_VIDEO held).
 * Pure (only inlined MediaStore int/String constants) so the scope-limiting is JVM-testable without a
 * device — an images-only grant must NEVER emit the video type into the query.
 */
public fun mediaTypeSelection(includeVideo: Boolean): String {
    val col = MediaStore.Files.FileColumns.MEDIA_TYPE
    val image = "$col=${MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE}"
    return if (includeVideo) {
        "($image OR $col=${MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO})"
    } else {
        "($image)"
    }
}
