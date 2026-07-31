package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.PhotoLibraryRequest
import app.compote.protocol.gen.PhotoThumbnailRequest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executor
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Bound the photo serve pool (P2-1): a flooding peer must not spawn unbounded threads. A small FIXED
 * pool caps concurrent library/thumbnail/download reads; a BOUNDED queue caps pending ones (excess is
 * dropped — the peer simply gets no reply and can retry). Reads still run OFF the reader thread.
 */
internal const val PHOTO_SERVE_THREADS: Int = 3
internal const val PHOTO_SERVE_QUEUE_CAPACITY: Int = 64

private val photoServeThreadSeq = AtomicInteger(0)

/** The bounded default serve pool (fixed size + bounded queue). Exposed for tests to assert bounds. */
internal fun defaultPhotoServeExecutor(): ThreadPoolExecutor =
    ThreadPoolExecutor(
        PHOTO_SERVE_THREADS,
        PHOTO_SERVE_THREADS,
        60L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue(PHOTO_SERVE_QUEUE_CAPACITY),
    ) { r -> Thread(r, "photo-serve-${photoServeThreadSeq.incrementAndGet()}").apply { isDaemon = true } }
        .apply { allowCoreThreadTimeOut(true) }

/**
 * The Android-free core of the phone's PHOTOS feature (PROTOCOL.md §8.8): it answers the Mac's
 * library/thumbnail/download requests off a [PhotoSource] seam, gated on the `photos` capability + a
 * live session. It NEVER reads the socket — the [PhotoPlugin] hands inbound Photo* frames in via
 * [onInboundFrame]; every reply and every library/thumbnail read is offloaded to [executor] (off the
 * reader thread + off main).
 *
 * - `PhotoLibraryRequest` -> a paged, newest-first `PhotoListing` (metadata only, NO pixels). The limit
 *   is clamped and the opaque cursor + `before_ms` drive stable, bounded paging.
 * - `PhotoThumbnailRequest` -> one downscaled `PhotoThumbnail` per id, within the size budget (an
 *   over-budget or missing id is skipped, never sent — no frame blowup / OOM). The batch is capped.
 * - `PhotoDownloadRequest` -> resolve the id to a [FileSource] and hand it to [sendOriginal], which
 *   REUSES the verified file engine (§8.7). No parallel transfer path.
 *
 * GATING: nothing is served unless `photos` is enabled AND a session is live. Turning the capability
 * off or dropping the session cancels any in-flight ORIGINAL download: [sendOriginal] returns the file
 * engine's transfer id, which is tracked and passed to [cancelTransfer] on disable so a mid-flight
 * photo transfer is aborted (temp part cleaned) — not left streaming after the user revoked photos.
 * PRIVACY: logs nothing — no name/id/EXIF.
 */
public class PhotoController(
    private val source: PhotoSource,
    private val sendOriginal: (FileSource) -> String?,
    private val cancelTransfer: (String) -> Unit = {},
    private val executor: Executor = defaultPhotoServeExecutor(),
    private val maxThumbnailEdge: Int = PHOTO_THUMBNAIL_MAX_EDGE,
    private val maxThumbnailBytes: Int = PHOTO_THUMBNAIL_MAX_BYTES,
) {
    @Volatile private var enabled: Boolean = false
    @Volatile private var sink: ((Envelope) -> Unit)? = null

    /** Ids of ORIGINAL downloads handed to the file engine that may still be in flight (a completed
     *  transfer's id is a harmless no-op when cancelled). Cleared on disable / disconnect. */
    private val outstanding = ConcurrentHashMap.newKeySet<String>()

    /** The `photos` capability is enabled (toggle on AND READ_MEDIA_* granted). Turning it OFF stops
     *  all serving AND cancels any in-flight original download (the FileSender only polls its own cancel,
     *  so the photos gate must abort it explicitly). */
    public fun setCapabilityEnabled(on: Boolean) {
        enabled = on
        if (!on) cancelOutstanding()
    }

    /** Adopt the live session's send on connect, or clear it (null) on disconnect/drop/teardown. A
     *  disconnect already poisons the file engine's transfers, so just drop the tracked ids. */
    public fun setSession(send: ((Envelope) -> Unit)?) {
        sink = send
        if (send == null) outstanding.clear()
    }

    private fun cancelOutstanding() {
        val ids = outstanding.toList()
        outstanding.clear()
        ids.forEach { id -> runCatching { cancelTransfer(id) } }
    }

    /** True iff the phone may serve now (capability enabled AND a live session). */
    public val isActive: Boolean get() = enabled && sink != null

    /** Route one inbound Photo* frame. Phone-produced cases (PhotoListing/PhotoThumbnail) are no-ops. */
    public fun onInboundFrame(env: Envelope) {
        when {
            env.hasPhotoLibraryRequest() -> handleLibrary(env.photoLibraryRequest)
            env.hasPhotoThumbnailRequest() -> handleThumbnails(env.photoThumbnailRequest)
            env.hasPhotoDownloadRequest() -> handleDownload(env.photoDownloadRequest.id)
            else -> Unit
        }
    }

    private fun handleLibrary(req: PhotoLibraryRequest) {
        if (!isActive) return // gated: no reply when photos off / disconnected
        val limit = clampPhotoLimit(req.limit)
        val after = decodePhotoCursor(req.cursor)
        val beforeMs = req.beforeMs
        runCatching { // P2-1: a saturated bounded pool drops the request rather than throwing on the reader
            executor.execute {
                val send = sink ?: return@execute
                if (!enabled) return@execute
                val rows = runCatching { source.page(PhotoQuery(limit, beforeMs, after)) }.getOrElse { emptyList() }
                val items = rows.map { photoItemOf(it) }
                send(photoListingEnvelope(items, nextPhotoCursor(rows, limit)))
            }
        }
    }

    private fun handleThumbnails(req: PhotoThumbnailRequest) {
        if (!isActive) return
        val ids = req.idsList.filter { it.isNotEmpty() }.distinct().take(PHOTO_THUMBNAIL_BATCH_MAX)
        if (ids.isEmpty()) return
        runCatching { // P2-1: drop the batch if the bounded pool is saturated (never throw on the reader)
            executor.execute {
                for (id in ids) {
                    if (!enabled) break // re-check per item so a live toggle-off stops the batch
                    val send = sink ?: break
                    val data = runCatching { source.thumbnail(id, maxThumbnailEdge, maxThumbnailBytes) }.getOrNull()
                        ?: continue // missing / unreadable id -> skip
                    // Budget guard: never blow the frame budget with an over-cap "thumbnail".
                    if (data.jpeg.isEmpty() || data.jpeg.size > maxThumbnailBytes) continue
                    send(photoThumbnailEnvelope(id, data))
                }
            }
        }
    }

    private fun handleDownload(id: String) {
        if (!isActive || id.isEmpty()) return
        runCatching { // P2-1: drop the request if the bounded pool is saturated (never throw on the reader)
            executor.execute {
                if (!isActive) return@execute
                val src = runCatching { source.original(id) }.getOrNull() ?: return@execute
                val transferId = sendOriginal(src) ?: return@execute
                // Track it so a photos toggle-off cancels it. If the toggle raced ahead of this line
                // (disable saw an empty set), abort right here so the transfer can't slip through.
                outstanding.add(transferId)
                if (!enabled) {
                    outstanding.remove(transferId)
                    runCatching { cancelTransfer(transferId) }
                }
            }
        }
    }
}
