package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.PhotoLibraryRequest
import app.compote.protocol.gen.PhotoThumbnailRequest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.Path
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Drives [PhotoController] against a fake [PhotoSource] (an in-memory MediaStore stand-in): a
 * PhotoLibraryRequest pages newest-first with an advancing cursor + before_ms; a PhotoThumbnailRequest
 * yields downscaled JPEGs WITHIN the budget (over-budget + missing ids skipped); a PhotoDownloadRequest
 * streams the original by REUSING the real file engine; and everything is gated on photos+session.
 */
class PhotoControllerTest {

    @get:Rule val tmp = TemporaryFolder()

    private val sink = LinkedBlockingQueue<Envelope>()

    @After fun tearDown() = sink.clear()

    // ---- fakes ---------------------------------------------------------------------------------

    private class FakeSource(
        override val displayName: String,
        override val mime: String,
        private val bytes: ByteArray,
    ) : FileSource {
        override val size: Long get() = bytes.size.toLong()
        override fun openStream(): InputStream = bytes.inputStream()
    }

    /** In-memory library implementing the newest-first (takenAtMs desc, id desc) paging contract. */
    private class FakeLibrary(
        val rows: List<PhotoRow>,
        val thumbs: Map<String, PhotoThumbnailData> = emptyMap(),
        val originals: Map<String, FileSource> = emptyMap(),
    ) : PhotoSource {
        override fun page(query: PhotoQuery): List<PhotoRow> =
            rows.sortedWith(compareByDescending<PhotoRow> { it.takenAtMs }.thenByDescending { it.id })
                .filter { query.beforeMs == 0L || it.takenAtMs < query.beforeMs }
                .filter { c ->
                    val a = query.after ?: return@filter true
                    c.takenAtMs < a.takenAtMs || (c.takenAtMs == a.takenAtMs && c.id < a.id)
                }
                .take(query.limit)

        override fun thumbnail(id: String, maxEdge: Int, maxBytes: Int): PhotoThumbnailData? = thumbs[id]
        override fun original(id: String): FileSource? = originals[id]
    }

    private fun controller(
        source: PhotoSource,
        sendOriginal: (FileSource) -> String? = { null },
    ): PhotoController = PhotoController(source = source, sendOriginal = sendOriginal).apply {
        setCapabilityEnabled(true)
        setSession { env -> sink.put(env) }
    }

    private fun awaitFrame(ms: Long = 5_000, pred: (Envelope) -> Boolean): Envelope {
        val deadline = System.currentTimeMillis() + ms
        while (System.currentTimeMillis() < deadline) {
            val e = sink.poll(50, TimeUnit.MILLISECONDS) ?: continue
            if (pred(e)) return e
        }
        throw AssertionError("expected frame never arrived")
    }

    private fun libReq(limit: Int, cursor: String = "", beforeMs: Long = 0L): Envelope =
        Envelope.newBuilder().setPhotoLibraryRequest(
            PhotoLibraryRequest.newBuilder().setLimit(limit).setCursor(cursor).setBeforeMs(beforeMs),
        ).build()

    private fun img(id: String, takenAtMs: Long) =
        PhotoRow(id, "IMG_$id.jpg", takenAtMs, 1000, "image/jpeg", 4000, 3000, false, 0)

    // ---- 1. library: newest-first, cursor advances, before_ms honored --------------------------

    @Test
    fun libraryRequestPagesNewestFirstWithAdvancingCursor() {
        val lib = FakeLibrary(listOf(img("a", 10), img("b", 20), img("c", 30), img("d", 40), img("e", 50)))
        val c = controller(lib)

        c.onInboundFrame(libReq(limit = 2))
        val page1 = awaitFrame { it.hasPhotoListing() }.photoListing
        assertEquals(listOf("e", "d"), page1.itemsList.map { it.id }) // newest-first
        assertTrue("a full page must carry a next_cursor", page1.nextCursor.isNotEmpty())

        c.onInboundFrame(libReq(limit = 2, cursor = page1.nextCursor))
        val page2 = awaitFrame { it.hasPhotoListing() }.photoListing
        assertEquals(listOf("c", "b"), page2.itemsList.map { it.id })
        assertTrue(page2.nextCursor.isNotEmpty())

        c.onInboundFrame(libReq(limit = 2, cursor = page2.nextCursor))
        val page3 = awaitFrame { it.hasPhotoListing() }.photoListing
        assertEquals(listOf("a"), page3.itemsList.map { it.id }) // last, under-filled
        assertEquals("no more pages => empty cursor", "", page3.nextCursor)
    }

    @Test
    fun libraryRequestHonorsBeforeMs() {
        val lib = FakeLibrary(listOf(img("a", 10), img("b", 20), img("c", 30), img("d", 40)))
        val c = controller(lib)
        c.onInboundFrame(libReq(limit = 10, beforeMs = 30)) // strictly before 30 => 20, 10
        val page = awaitFrame { it.hasPhotoListing() }.photoListing
        assertEquals(listOf("b", "a"), page.itemsList.map { it.id })
    }

    // ---- 2. thumbnails: within budget; over-budget + missing skipped ---------------------------

    @Test
    fun thumbnailRequestSendsInBudgetSkipsOverBudgetAndMissing() {
        val ok = PhotoThumbnailData(ByteArray(4_000) { 1 }, 256, 192)
        val tooBig = PhotoThumbnailData(ByteArray(PHOTO_THUMBNAIL_MAX_BYTES + 1) { 2 }, 256, 192)
        val lib = FakeLibrary(rows = emptyList(), thumbs = mapOf("ok" to ok, "big" to tooBig))
        val c = controller(lib)

        c.onInboundFrame(
            Envelope.newBuilder().setPhotoThumbnailRequest(
                PhotoThumbnailRequest.newBuilder().addIds("ok").addIds("big").addIds("missing"),
            ).build(),
        )

        val t = awaitFrame { it.hasPhotoThumbnail() }.photoThumbnail
        assertEquals("ok", t.id)
        assertEquals(256, t.width)
        assertTrue("payload must be within the budget", t.jpeg.size() <= PHOTO_THUMBNAIL_MAX_BYTES)

        // No further thumbnail for "big" (over budget) or "missing" (unknown id).
        Thread.sleep(200)
        assertTrue(sink.none { it.hasPhotoThumbnail() && it.photoThumbnail.id != "ok" })
    }

    // ---- 3. download: correct FileOffer via the REAL file engine -------------------------------

    @Test
    fun downloadRequestStreamsOriginalViaFileEngine() {
        val staging: Path = tmp.newFolder().toPath()
        val fileController = FileTransferController(stagingDir = staging, store = NoopStore())
        fileController.setSession { env -> sink.put(env) } // the file engine emits onto the same sink
        val payload = ByteArray(50_000) { (it and 0x7f).toByte() }
        val lib = FakeLibrary(
            rows = emptyList(),
            originals = mapOf("p1" to FakeSource("IMG_p1.jpg", "image/jpeg", payload)),
        )
        val c = controller(lib, sendOriginal = { src -> fileController.sendResolved(src) })

        c.onInboundFrame(
            Envelope.newBuilder().setPhotoDownloadRequest(
                app.compote.protocol.gen.PhotoDownloadRequest.newBuilder().setId("p1"),
            ).build(),
        )

        val offer = awaitFrame { it.hasFileOffer() }.fileOffer
        assertEquals("IMG_p1.jpg", offer.name)
        assertEquals(payload.size.toLong(), offer.size)
        assertEquals("image/jpeg", offer.mime)
        assertEquals("sha256 must be set (verified engine)", 32, offer.sha256.size())
    }

    @Test
    fun downloadRequestForUnknownIdSendsNothing() {
        val fileController = FileTransferController(stagingDir = tmp.newFolder().toPath(), store = NoopStore())
        fileController.setSession { env -> sink.put(env) }
        val c = controller(FakeLibrary(emptyList()), sendOriginal = { fileController.sendResolved(it) })
        c.onInboundFrame(
            Envelope.newBuilder().setPhotoDownloadRequest(
                app.compote.protocol.gen.PhotoDownloadRequest.newBuilder().setId("nope"),
            ).build(),
        )
        Thread.sleep(200)
        assertNull("no frame for an unknown id", sink.poll())
    }

    // ---- 4. gating -----------------------------------------------------------------------------

    @Test
    fun servesNothingWhenCapabilityOff() {
        val lib = FakeLibrary(listOf(img("a", 10)))
        val c = PhotoController(lib, sendOriginal = { null }).apply { setSession { sink.put(it) } }
        c.setCapabilityEnabled(false)
        c.onInboundFrame(libReq(limit = 5))
        c.onInboundFrame(
            Envelope.newBuilder().setPhotoThumbnailRequest(PhotoThumbnailRequest.newBuilder().addIds("a")).build(),
        )
        Thread.sleep(200)
        assertNull("nothing may be served while photos is off", sink.poll())
        assertFalse(c.isActive)
    }

    @Test
    fun servesNothingWhenDisconnected() {
        val lib = FakeLibrary(listOf(img("a", 10)))
        val c = PhotoController(lib, sendOriginal = { null }).apply { setCapabilityEnabled(true) }
        c.setSession(null) // no live session
        c.onInboundFrame(libReq(limit = 5))
        Thread.sleep(200)
        assertNull("nothing may be served while disconnected", sink.poll())
        assertFalse(c.isActive)
    }

    // ---- 5. photos toggled off mid-original-download cancels the in-flight transfer + cleans temp ---

    @Test
    fun disablingPhotosCancelsInFlightOriginalDownloadAndCleansTemp() {
        val staging: Path = tmp.newFolder().toPath()
        // A real file engine over the same sink; no peer sends FileAccept, so the sender parks after the
        // offer with a staged temp part — i.e. the original download is genuinely in flight.
        val fileController = FileTransferController(stagingDir = staging, store = NoopStore())
        fileController.setSession { env -> sink.put(env) }
        val payload = ByteArray(256 * 1024) { (it and 0x7f).toByte() }
        val lib = FakeLibrary(
            rows = emptyList(),
            originals = mapOf("p1" to FakeSource("IMG_p1.jpg", "image/jpeg", payload)),
        )
        val c = PhotoController(
            source = lib,
            sendOriginal = { src -> fileController.sendResolved(src) },
            cancelTransfer = { id -> fileController.cancel(id) },
        ).apply { setCapabilityEnabled(true); setSession { /* live session */ } }

        c.onInboundFrame(
            Envelope.newBuilder().setPhotoDownloadRequest(
                app.compote.protocol.gen.PhotoDownloadRequest.newBuilder().setId("p1"),
            ).build(),
        )

        // In flight: the offer was emitted and a staged temp part exists.
        awaitFrame { it.hasFileOffer() }
        val d1 = System.currentTimeMillis() + 5_000
        while (firstPart(staging) == null && System.currentTimeMillis() < d1) Thread.sleep(10)
        assertNotNull("a staged temp part should exist mid-download", firstPart(staging))

        // Photos toggled off mid-transfer → the outstanding original transfer must be cancelled.
        c.setCapabilityEnabled(false)

        val d2 = System.currentTimeMillis() + 5_000
        while (fileController.snapshot().firstOrNull()?.status != FileStatus.CANCELLED &&
            System.currentTimeMillis() < d2
        ) {
            Thread.sleep(10)
        }
        assertEquals(
            "toggling photos off must cancel the in-flight original download",
            FileStatus.CANCELLED,
            fileController.snapshot().firstOrNull()?.status,
        )
        assertNull("the cancelled transfer's staged temp part must be cleaned up", firstPart(staging))
    }

    // ---- 6. P2-1: a flood of requests stays within the bounded serve pool ----------------------

    @Test
    fun floodOfLibraryRequestsStaysWithinTheBoundedServePool() {
        val pool = defaultPhotoServeExecutor()
        val started = AtomicInteger(0)
        val block = CountDownLatch(1)
        val blocking = object : PhotoSource {
            override fun page(query: PhotoQuery): List<PhotoRow> {
                started.incrementAndGet()
                block.await() // park the worker, holding the thread
                return emptyList()
            }
            override fun thumbnail(id: String, maxEdge: Int, maxBytes: Int): PhotoThumbnailData? = null
            override fun original(id: String): FileSource? = null
        }
        val c = PhotoController(source = blocking, sendOriginal = { null }, executor = pool).apply {
            setCapabilityEnabled(true)
            setSession { sink.put(it) }
        }

        val flood = PHOTO_SERVE_THREADS + PHOTO_SERVE_QUEUE_CAPACITY + 32
        repeat(flood) { c.onInboundFrame(libReq(limit = 5)) }

        // The serve pool never grows past its fixed size — a flooding peer can't exhaust threads.
        assertEquals(PHOTO_SERVE_THREADS, pool.maximumPoolSize)
        assertTrue(
            "serve threads must stay bounded (was ${pool.largestPoolSize})",
            pool.largestPoolSize <= PHOTO_SERVE_THREADS,
        )
        // Only a pool-sized set of workers ever entered a provider read concurrently; the rest queue or
        // are dropped — never spawn new threads.
        Thread.sleep(300)
        assertTrue(
            "concurrent provider reads must stay bounded (was ${started.get()})",
            started.get() <= PHOTO_SERVE_THREADS,
        )
        block.countDown()
        pool.shutdownNow()
    }

    private fun firstPart(dir: Path): Path? =
        if (!Files.exists(dir)) {
            null
        } else {
            Files.list(dir).use { s -> s.filter { it.toString().endsWith(".part") }.findFirst().orElse(null) }
        }

    /** A [FileStore] that never publishes (the receive side is the Mac in these tests). */
    private class NoopStore : FileStore {
        override fun publishToDownloads(source: Path, displayName: String, mime: String): String? = null
        override fun freeSpace(): Long = Long.MAX_VALUE
    }

    private fun <T> LinkedBlockingQueue<T>.none(pred: (T) -> Boolean): Boolean {
        return CopyOnWriteArrayList(this.toList()).none(pred)
    }
}
