package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.transport.FileReceiver
import app.compote.transport.FileSender
import app.compote.transport.FrameChannel
import app.compote.transport.TransferResult
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.nio.file.Files
import java.nio.file.Path
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlin.random.Random

/**
 * Drives [FileTransferController] against the REAL `:core:transport` engine ([FileSender] /
 * [FileReceiver]) standing in for the Mac peer, with fakes for the destination store + outbound pick.
 * Proves the wiring: inbound offer → receiver → (fake) Downloads + progress; decline (too big / no
 * space) → FileCancel, no save; send → correct FileOffer + streamed bytes; gating; cancel cleans temp.
 */
class FileTransferControllerTest {

    @get:Rule val tmp = TemporaryFolder()

    private val exec = Executors.newCachedThreadPool { r -> Thread(r, "test-peer").apply { isDaemon = true } }

    @After fun tearDown() { exec.shutdownNow() }

    private fun staging(): Path = tmp.newFolder().toPath()

    // ---- fakes ---------------------------------------------------------------------------------

    private class FakeStore(var free: Long = 100L * 1024 * 1024 * 1024) : FileStore {
        val published = CopyOnWriteArrayList<Triple<String, String, ByteArray>>() // name, mime, bytes
        /** The file NAME the controller published FROM (P2-3: must be a `.part` so a mid-publish crash
         *  leaves only a PartSweeper-cleanable carcass). */
        val publishedSourceNames = CopyOnWriteArrayList<String>()
        override fun publishToDownloads(source: Path, displayName: String, mime: String): String? {
            publishedSourceNames.add(source.fileName.toString())
            published.add(Triple(displayName, mime, Files.readAllBytes(source)))
            return "content://fake/${published.size}"
        }
        override fun freeSpace(): Long = free
    }

    private class FakeSource(
        override val displayName: String,
        override val mime: String,
        private val bytes: ByteArray,
    ) : FileSource {
        override val size: Long get() = bytes.size.toLong()
        override fun openStream() = bytes.inputStream()
    }

    /** A [FrameChannel] standing in for the Mac end: sends go straight into the controller; receives
     *  block on frames the controller emitted via its session sink. */
    private class PeerChannel(private val toController: (Envelope) -> Unit) : FrameChannel {
        val inbound = LinkedBlockingQueue<Envelope>()
        override fun send(env: Envelope) = toController(env)
        override fun receive(): Envelope? = inbound.take()
    }

    private fun controller(store: FileStore, s: Path, maxBytes: Long = FILE_MAX_BYTES) =
        FileTransferController(stagingDir = s, store = store, maxBytes = maxBytes)

    private fun awaitStatus(c: FileTransferController, id: String, status: FileStatus, ms: Long = 15_000) {
        val deadline = System.currentTimeMillis() + ms
        while (System.currentTimeMillis() < deadline) {
            if (c.snapshot().firstOrNull { it.id == id }?.status == status) return
            Thread.sleep(10)
        }
        throw AssertionError("transfer $id never reached $status (was ${c.snapshot().firstOrNull { it.id == id }?.status})")
    }

    // ---- 1. inbound offer → receiver → fake Downloads + progress -------------------------------

    @Test
    fun inboundOfferIsReceivedPublishedAndReportsProgress() {
        val staging = staging()
        val store = FakeStore()
        val maxBytesSeen = AtomicLong(0)
        val c = FileTransferController(staging, store, onUpdate = { list ->
            list.forEach { info ->
                if (info.direction == FileDirection.INCOMING && info.status == FileStatus.ACTIVE) {
                    maxBytesSeen.updateAndGet { m -> maxOf(m, info.bytes) }
                }
            }
        })
        val sink = CopyOnWriteArrayList<Envelope>()
        val peer = PeerChannel { env -> c.onInboundFrame(env) }
        c.setCapabilityEnabled(true)
        c.setSession { env -> sink.add(env); peer.inbound.put(env) }

        val payload = Random(1).nextBytes(1_500_000) // >1 chunk + >throttle step → intermediate progress
        val src = staging.resolve("in.src"); Files.write(src, payload)

        exec.submit { FileSender.send(peer, src, transferId = "rx1", name = "report.pdf", mime = "application/pdf") }

        awaitStatus(c, "rx1", FileStatus.COMPLETED)
        assertEquals(1, store.published.size)
        val (name, mime, bytes) = store.published[0]
        assertEquals("report.pdf", name)
        assertEquals("application/pdf", mime)
        assertTrue("published bytes must equal source", bytes.contentEquals(payload))
        assertTrue("intermediate progress must have been reported", maxBytesSeen.get() > 0)
        assertEquals(payload.size.toLong(), c.snapshot().first { it.id == "rx1" }.total)
        assertNull(firstPart(staging)) // temp part + staged copy cleaned up
    }

    // ---- 2. decline: offer too big / no space → FileCancel, nothing saved ----------------------

    @Test
    fun oversizeOfferIsDeclinedWithCancelAndNothingSaved() {
        val staging = staging()
        val store = FakeStore(free = 100L * 1024 * 1024 * 1024)
        val c = controller(store, staging, maxBytes = 64 * 1024) // cap below the offered size
        val sink = CopyOnWriteArrayList<Envelope>()
        val peer = PeerChannel { env -> c.onInboundFrame(env) }
        c.setCapabilityEnabled(true)
        c.setSession { env -> sink.add(env); peer.inbound.put(env) }

        val src = staging.resolve("big.src"); Files.write(src, Random(2).nextBytes(256 * 1024))
        val send = exec.submit<TransferResult> { FileSender.send(peer, src, transferId = "rx2", name = "big.bin") }

        assertTrue(send.get(15, TimeUnit.SECONDS) is TransferResult.Cancelled)
        awaitStatus(c, "rx2", FileStatus.CANCELLED)
        assertTrue("must have emitted a FileCancel", sink.any { it.hasFileCancel() })
        assertEquals("nothing may be saved on decline", 0, store.published.size)
        assertNull(firstPart(staging))
    }

    @Test
    fun noFreeSpaceOfferIsDeclined() {
        val staging = staging()
        val store = FakeStore(free = 1024) // no room
        val c = controller(store, staging)
        val peer = PeerChannel { env -> c.onInboundFrame(env) }
        c.setCapabilityEnabled(true)
        c.setSession { env -> peer.inbound.put(env) }

        val src = staging.resolve("m.src"); Files.write(src, Random(3).nextBytes(200 * 1024))
        val send = exec.submit<TransferResult> { FileSender.send(peer, src, transferId = "rx3", name = "m.bin") }
        assertTrue(send.get(15, TimeUnit.SECONDS) is TransferResult.Cancelled)
        assertEquals(0, store.published.size)
    }

    // ---- 3. send: correct FileOffer + streamed bytes -------------------------------------------

    @Test
    fun sendFileBuildsCorrectOfferAndStreamsToPeer() {
        val staging = staging()
        val store = FakeStore()
        val c = controller(store, staging)
        val firstFrame = LinkedBlockingQueue<Envelope>()
        val destDir = Files.createDirectories(staging.resolve("macdest"))
        val macTemp = Files.createDirectories(staging.resolve("mactemp"))

        val peer = PeerChannel { env -> c.onInboundFrame(env) } // Mac→phone (FileAccept)
        c.setCapabilityEnabled(true)
        c.setSession { env -> firstFrame.offer(env); peer.inbound.put(env) } // phone→Mac frames

        val recv = exec.submit<TransferResult> { FileReceiver.receive(peer, destDir, macTemp) }

        val payload = Random(4).nextBytes(400_000)
        val id = c.sendFile(FakeSource("notes.txt", "text/plain", payload))
        assertNotNull(id)

        val offer = firstFrame.poll(15, TimeUnit.SECONDS)!!
        assertTrue(offer.hasFileOffer())
        assertEquals("notes.txt", offer.fileOffer.name)
        assertEquals(payload.size.toLong(), offer.fileOffer.size)
        assertEquals("text/plain", offer.fileOffer.mime)

        assertTrue(recv.get(15, TimeUnit.SECONDS) is TransferResult.Completed)
        awaitStatus(c, id!!, FileStatus.COMPLETED)
        assertTrue(Files.readAllBytes(destDir.resolve("notes.txt")).contentEquals(payload))
        assertNull("staged temp must be deleted after send", firstPart(staging))
    }

    // ---- 4. gating -----------------------------------------------------------------------------

    @Test
    fun sendFileIsGatedOffWhenDisabledOrDisconnected() {
        val c = controller(FakeStore(), staging())
        val src = FakeSource("x.bin", "application/octet-stream", ByteArray(10))
        c.setCapabilityEnabled(true) // enabled but disconnected
        assertNull(c.sendFile(src))
        c.setSession { } // connected but capability off
        c.setCapabilityEnabled(false)
        assertNull(c.sendFile(src))
    }

    @Test
    fun inboundOfferWhileDisabledIsDeclinedAndStartsNoReceive() {
        val staging = staging()
        val store = FakeStore()
        val c = controller(store, staging)
        val sink = CopyOnWriteArrayList<Envelope>()
        c.setSession { env -> sink.add(env) }
        c.setCapabilityEnabled(false)

        c.onInboundFrame(offerEnv("rxOff", "f.bin", 10))
        Thread.sleep(100)
        assertTrue("must decline with a FileCancel", sink.any { it.hasFileCancel() })
        assertTrue("no transfer may be registered while disabled", c.snapshot().none { it.id == "rxOff" })
        assertEquals(0, store.published.size)
    }

    // ---- 5. cancel cleans up the temp part -----------------------------------------------------

    @Test
    fun cancelOfInFlightReceiveDeletesTempPart() {
        val staging = staging()
        val store = FakeStore()
        val c = controller(store, staging)
        val peer = PeerChannel { env -> c.onInboundFrame(env) }
        c.setCapabilityEnabled(true)
        c.setSession { env -> peer.inbound.put(env) }

        val payload = Random(5).nextBytes(256 * 1024)
        exec.submit {
            peer.send(offerEnv("rxC", "hold.bin", payload.size.toLong()))
            val accept = peer.receive()!!
            assertTrue(accept.hasFileAccept())
            peer.send(chunkEnv("rxC", 0, payload, 64 * 1024))
            Thread.sleep(10_000) // park — never send FileComplete
        }
        val deadline = System.currentTimeMillis() + 5_000
        while (firstPart(staging) == null && System.currentTimeMillis() < deadline) Thread.sleep(10)
        assertNotNull("a temp part should exist mid-transfer", firstPart(staging))

        c.cancel("rxC")
        awaitStatus(c, "rxC", FileStatus.CANCELLED)
        assertNull("cancel must delete the temp part", firstPart(staging))
        assertEquals(0, store.published.size)
    }

    @Test
    fun disablingCapabilityMidTransferCancelsAndCleansTemp() {
        val staging = staging()
        val store = FakeStore()
        val c = controller(store, staging)
        val peer = PeerChannel { env -> c.onInboundFrame(env) }
        c.setCapabilityEnabled(true)
        c.setSession { env -> peer.inbound.put(env) }

        val payload = Random(6).nextBytes(256 * 1024)
        exec.submit {
            peer.send(offerEnv("rxD", "hold.bin", payload.size.toLong()))
            val accept = peer.receive()!!
            assertTrue(accept.hasFileAccept())
            peer.send(chunkEnv("rxD", 0, payload, 64 * 1024))
            Thread.sleep(10_000) // park — never send FileComplete
        }
        val deadline = System.currentTimeMillis() + 5_000
        while (firstPart(staging) == null && System.currentTimeMillis() < deadline) Thread.sleep(10)
        assertNotNull("a temp part should exist mid-transfer", firstPart(staging))

        c.setCapabilityEnabled(false)
        awaitStatus(c, "rxD", FileStatus.CANCELLED)
        assertNull("disabling the capability must delete the temp part", firstPart(staging))
        assertEquals("nothing may be published when disabled mid-transfer", 0, store.published.size)
    }

    // ---- P2-1: a flood of offers stays within the bounded worker pool --------------------------

    @Test
    fun floodOfInboundOffersStaysWithinTheBoundedPool() {
        val staging = staging()
        val store = FakeStore()
        val pool = defaultFileTransferExecutor()
        val c = FileTransferController(stagingDir = staging, store = store, executor = pool)
        c.setCapabilityEnabled(true)
        // Swallow FileAccepts and never feed chunks, so every accepted receive parks on its channel —
        // holding a worker (and, WITHOUT the fix's fixed pool, forcing a NEW thread per offer).
        c.setSession { }

        val flood = FILE_TRANSFER_THREADS + FILE_TRANSFER_QUEUE_CAPACITY + 32
        repeat(flood) { i -> c.onInboundFrame(offerEnv("flood$i", "f$i.bin", 4096)) }

        // The pool never grows past its fixed size, whatever the peer throws at it.
        assertEquals(FILE_TRANSFER_THREADS, pool.maximumPoolSize)
        assertTrue(
            "running threads must stay bounded (was ${pool.largestPoolSize})",
            pool.largestPoolSize <= FILE_TRANSFER_THREADS,
        )
        // Excess beyond pool + bounded queue is rejected → the controller declines it cleanly (FAILED),
        // rather than fanning out into new threads / temp files.
        val declined = c.snapshot().count { it.status == FileStatus.FAILED }
        assertEquals(flood - FILE_TRANSFER_THREADS - FILE_TRANSFER_QUEUE_CAPACITY, declined)
        pool.shutdownNow()
    }

    // ---- P2-2: outbound send prechecks free space (no partial copy on decline) -----------------

    @Test
    fun sendIsDeclinedWhenStagingLacksFreeSpaceLeavingNoPartialCopy() {
        val staging = staging()
        val store = FakeStore(free = 1024) // far below size + margin
        val c = controller(store, staging)
        c.setCapabilityEnabled(true)
        c.setSession { }

        val id = c.sendFile(FakeSource("big.mp4", "video/mp4", Random(12).nextBytes(200 * 1024)))

        assertNull("send must be declined up front when staging lacks free space", id)
        assertNull("no partial staged copy may be written on decline", firstPart(staging))
        assertTrue("no transfer row may be registered on decline", c.snapshot().isEmpty())
    }

    // ---- P2-3: publish reads from a .part so a mid-publish crash leaves no plaintext orphan -----

    @Test
    fun receivedFileIsPublishedFromAPartAndCacheLeavesNoPlaintext() {
        val staging = staging()
        val store = FakeStore()
        val c = FileTransferController(staging, store)
        val peer = PeerChannel { env -> c.onInboundFrame(env) }
        c.setCapabilityEnabled(true)
        c.setSession { env -> peer.inbound.put(env) }

        val payload = Random(11).nextBytes(300_000)
        val src = staging.resolve("p23.src"); Files.write(src, payload)
        exec.submit { FileSender.send(peer, src, transferId = "rx23", name = "report.pdf", mime = "application/pdf") }

        awaitStatus(c, "rx23", FileStatus.COMPLETED)
        assertEquals(1, store.published.size)
        // Published to Downloads under the CLEAN name (never a .part) ...
        assertEquals("report.pdf", store.published[0].first)
        // ... yet the file the controller published FROM was a `.part`, so a crash right after publish
        // (before the delete) would orphan only a PartSweeper-cleanable carcass — never plaintext.
        assertTrue(
            "publish must read from a .part (was ${store.publishedSourceNames})",
            store.publishedSourceNames.isNotEmpty() && store.publishedSourceNames.all { it.endsWith(".part") },
        )
        // Happy path: the cache holds no plaintext copy and no leftover .part (only the test's own src).
        assertNull("no .part may remain in cache after publish", firstPart(staging))
        assertTrue(
            "no plaintext published file may remain in cache",
            Files.list(staging).use { s -> s.noneMatch { it.fileName.toString() == "report.pdf" } },
        )
    }

    // ---- Peer cancels while we are streaming ----------------------------------------------------

    @Test
    fun peerCancelMidSendStopsTheStreamAndReportsCancelled() {
        val c = controller(FakeStore(), staging())
        val chunks = AtomicLong(0)
        c.setCapabilityEnabled(true)
        c.setSession { env ->
            when {
                env.hasFileOffer() -> c.onInboundFrame(acceptEnv(env.fileOffer.transferId))
                env.hasFileChunk() -> if (chunks.incrementAndGet() == 2L) {
                    c.onInboundFrame(cancelEnv(env.fileChunk.transferId))
                }
            }
        }

        val id = c.sendFile(FakeSource("big.bin", "application/octet-stream", ByteArray(2_000_000)))!!

        awaitStatus(c, id, FileStatus.CANCELLED)
        assertEquals("nothing more may be streamed after the peer cancelled", 2L, chunks.get())
    }

    /** The protocol moves one file at a time, so files shared together are offered one after another. */
    @Test
    fun filesSentTogetherAreOfferedOneAtATime() {
        val c = controller(FakeStore(), staging())
        val offered = LinkedBlockingQueue<String>()
        c.setCapabilityEnabled(true)
        c.setSession { env -> if (env.hasFileOffer()) offered.put(env.fileOffer.transferId) }

        val ids = List(3) { c.sendFile(FakeSource("f$it.bin", "application/octet-stream", ByteArray(10)))!! }

        assertEquals(ids[0], offered.poll(15, TimeUnit.SECONDS))
        assertNull("the next file must wait for the first", offered.poll(300, TimeUnit.MILLISECONDS))
        c.cancel(ids[1]) // cancelled while waiting: it must never be offered
        c.onInboundFrame(acceptEnv(ids[0]))
        assertEquals(ids[2], offered.poll(15, TimeUnit.SECONDS))
        c.onInboundFrame(acceptEnv(ids[2]))

        awaitStatus(c, ids[0], FileStatus.COMPLETED)
        awaitStatus(c, ids[1], FileStatus.CANCELLED)
        awaitStatus(c, ids[2], FileStatus.COMPLETED)
    }

    // ---- helpers -------------------------------------------------------------------------------

    private fun firstPart(dir: Path): Path? =
        if (!Files.exists(dir)) null
        else Files.list(dir).use { s -> s.filter { it.toString().endsWith(".part") }.findFirst().orElse(null) }

    private fun offerEnv(id: String, name: String, size: Long): Envelope =
        Envelope.newBuilder().setProtocolVersion(1)
            .setFileOffer(
                app.compote.protocol.gen.FileOffer.newBuilder().setTransferId(id).setName(name).setSize(size)
                    .setSha256(com.google.protobuf.ByteString.copyFrom(ByteArray(32))),
            ).build()

    private fun acceptEnv(id: String): Envelope =
        Envelope.newBuilder().setProtocolVersion(1)
            .setFileAccept(app.compote.protocol.gen.FileAccept.newBuilder().setTransferId(id)).build()

    private fun cancelEnv(id: String): Envelope =
        Envelope.newBuilder().setProtocolVersion(1)
            .setFileCancel(app.compote.protocol.gen.FileCancel.newBuilder().setTransferId(id)).build()

    private fun chunkEnv(id: String, offset: Long, buf: ByteArray, len: Int): Envelope =
        Envelope.newBuilder().setProtocolVersion(1)
            .setFileChunk(
                app.compote.protocol.gen.FileChunk.newBuilder().setTransferId(id).setOffset(offset)
                    .setData(com.google.protobuf.ByteString.copyFrom(buf, 0, minOf(len, buf.size))),
            ).build()
}
