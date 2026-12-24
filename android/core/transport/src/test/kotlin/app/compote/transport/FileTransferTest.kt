package app.compote.transport

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.FileAccept
import app.compote.protocol.gen.FileChunk
import app.compote.protocol.gen.FileComplete
import app.compote.protocol.gen.FileOffer
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertFalse
import org.junit.jupiter.api.Assertions.assertInstanceOf
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.io.TempDir
import java.io.PipedInputStream
import java.io.PipedOutputStream
import java.nio.file.Files
import java.nio.file.Path
import java.security.MessageDigest
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.random.Random

class FileTransferTest {

    // ---- Name sanitization (SECURITY, §8.7) ----------------------------------------------------

    @Test
    fun sanitizeStripsUnixPathTraversal() {
        assertEquals("passwd", FileName.sanitize("../../../etc/passwd"))
        assertEquals("x", FileName.sanitize("../../x"))
        assertEquals("secret.txt", FileName.sanitize("/absolute/path/secret.txt"))
    }

    @Test
    fun sanitizeStripsWindowsPathTraversal() {
        assertEquals("sam", FileName.sanitize("..\\..\\windows\\system32\\sam"))
        assertEquals("f.txt", FileName.sanitize("C:\\Users\\x\\f.txt"))
    }

    @Test
    fun sanitizeNeutralizesDotAndControlNames() {
        assertEquals("file", FileName.sanitize(".."))
        assertEquals("file", FileName.sanitize("."))
        assertEquals("file", FileName.sanitize(""))
        assertEquals("file", FileName.sanitize("/"))
        // embedded NUL and control chars are stripped
        assertEquals("evilsh", FileName.sanitize("evil\u0000sh"))
        assertEquals("keeps name", FileName.sanitize("keeps name"))
    }

    @Test
    fun sanitizeCapsOverlongNamePreservingExtension() {
        val longStem = "a".repeat(500)
        val result = FileName.sanitize("$longStem.txt")
        assertTrue(result.length <= 200, "sanitized name must be bounded, was ${result.length}")
        assertTrue(result.endsWith(".txt"), "extension must be preserved: $result")
        // room for the ".<sha16>.part" suffix must remain under NAME_MAX (255).
        assertTrue(result.length + ".0123456789abcdef.part".length <= 255)

        // No-extension over-long name is still bounded.
        val noExt = FileName.sanitize("b".repeat(400))
        assertTrue(noExt.length <= 200, "no-ext name must be bounded, was ${noExt.length}")
    }

    @Test
    fun sanitizeCapsMultiByteNamesByEncodedLength() {
        // NAME_MAX counts UTF-8 BYTES: 120 CJK chars are 360 bytes, which no filesystem accepts.
        for (raw in listOf("\u5199".repeat(120) + ".jpg", "\uD83D\uDE00".repeat(80) + ".jpg", "\u5199".repeat(120))) {
            val result = FileName.sanitize(raw)
            val onDisk = "$result.0123456789abcdef.part".toByteArray(Charsets.UTF_8)
            assertTrue(onDisk.size <= 255, "part name must fit NAME_MAX, was ${onDisk.size}")
            assertEquals(raw.endsWith(".jpg"), result.endsWith(".jpg"))
            // A cut in the middle of a surrogate pair would not survive an encode/decode round trip.
            assertEquals(result, String(result.toByteArray(Charsets.UTF_8), Charsets.UTF_8))
        }
    }

    // ---- Source shrinks after the offer: never report a truncated send as complete -------------

    @Test
    fun sourceTruncatedAfterOfferFailsAndCancels(@TempDir tmp: Path) {
        val src = tmp.resolve("src.bin")
        Files.write(src, Random(21).nextBytes(200 * 1024))
        val sent = ArrayList<Envelope>()
        val channel = object : FrameChannel {
            override fun send(env: Envelope) { sent.add(env) }
            override fun receive(): Envelope {
                Files.write(src, ByteArray(70 * 1024)) // shrinks between the offer and the stream
                return Envelope.newBuilder().setFileAccept(FileAccept.newBuilder().setTransferId("t")).build()
            }
        }

        val result = FileSender.send(channel, src, transferId = "t")

        assertInstanceOf(TransferResult.Failed::class.java, result)
        assertTrue(sent.last().hasFileCancel(), "the peer must be told to drop its part")
        assertFalse(sent.any { it.hasFileComplete() })
    }

    // ---- The same file offered twice at once: the two receives must not share a part -----------

    @Test
    fun concurrentReceivesOfTheSameFileDoNotCorruptEachOther(@TempDir tmp: Path) {
        val chunk = 64 * 1024
        val payload = Random(22).nextBytes(3 * chunk)
        val offer = offerEnv("a", "same.bin", payload.size.toLong(), sha256(payload))
        val destDir = tmp.resolve("dest")
        val tempDir = tmp.resolve("scratch")
        val exec = Executors.newFixedThreadPool(2)
        try {
            val aIn = LinkedBlockingQueue<Envelope>()
            val aProgress = LinkedBlockingQueue<Long>()
            fun awaitA(bytes: Long) { while (aProgress.poll(5, TimeUnit.SECONDS)!! < bytes) Unit }
            val a = exec.submit<TransferResult> {
                FileReceiver.receive(queueChannel(aIn), destDir, tempDir, progress = { b, _ -> aProgress.put(b) })
            }
            aIn.put(offer)
            aIn.put(chunkEnv("a", 0, payload, 0, chunk))
            awaitA(chunk.toLong())

            // B starts while A is mid-file, and A advances between B's resume decision and B's first write.
            val bIn = LinkedBlockingQueue<Envelope>()
            val bAccepted = CompletableFuture<Long>()
            val b = exec.submit<TransferResult> {
                FileReceiver.receive(
                    queueChannel(bIn) { env ->
                        if (env.hasFileAccept()) {
                            aIn.put(chunkEnv("a", chunk.toLong(), payload, chunk, chunk))
                            awaitA(2L * chunk)
                            bAccepted.complete(env.fileAccept.resumeOffset)
                        }
                    },
                    destDir, tempDir,
                )
            }
            bIn.put(offer)
            var off = bAccepted.get(10, TimeUnit.SECONDS)
            aIn.put(chunkEnv("a", 2L * chunk, payload, 2 * chunk, chunk))
            aIn.put(Envelope.newBuilder().setFileComplete(FileComplete.newBuilder().setTransferId("a")).build())
            val first = assertInstanceOf(TransferResult.Completed::class.java, a.get(10, TimeUnit.SECONDS))
            assertArrayEquals(payload, Files.readAllBytes(first.path!!))

            while (off < payload.size) {
                bIn.put(chunkEnv("a", off, payload, off.toInt(), chunk))
                off += chunk
            }
            bIn.put(Envelope.newBuilder().setFileComplete(FileComplete.newBuilder().setTransferId("a")).build())
            val second = assertInstanceOf(TransferResult.Completed::class.java, b.get(10, TimeUnit.SECONDS))
            assertArrayEquals(payload, Files.readAllBytes(second.path!!))
            assertEquals(0, Files.list(tempDir).use { it.count() }, "no part may be left behind")
        } finally {
            exec.shutdownNow()
        }
    }

    // ---- Overflow: chunks summing past the offered size must fail + delete the part -------------

    @Test
    fun chunksExceedingOfferedSizeFailDeletePartAndCancel(@TempDir tmp: Path) {
        val destDir = tmp.resolve("dest")
        val tempDir = tmp.resolve("scratch")
        Files.createDirectories(destDir)
        Files.createDirectories(tempDir)

        val payload = Random(11).nextBytes(128 * 1024) // == offered size, 2 aligned chunks
        val sha = sha256(payload) // honest sha of the OFFERED size
        val (sChan, rChan) = pipePair()
        val exec = Executors.newFixedThreadPool(2)
        val recvFut = exec.submit<TransferResult> { FileReceiver.receive(rChan, destDir, tempDir) }
        val cancelSeen = CompletableFuture<Envelope>()
        exec.submit {
            sChan.send(offerEnv("over", "over.bin", payload.size.toLong(), sha))
            val accept = sChan.receive()!!
            assertTrue(accept.hasFileAccept())
            var off = 0
            while (off < payload.size) {
                sChan.send(chunkEnv("over", off.toLong(), payload, off, 64 * 1024))
                off += 64 * 1024
            }
            // one extra chunk beyond the offered size — must be rejected.
            sChan.send(chunkEnv("over", off.toLong(), Random(12).nextBytes(64 * 1024), 0, 64 * 1024))
            cancelSeen.complete(sChan.receive())
        }
        val r = recvFut.get(30, TimeUnit.SECONDS)
        exec.shutdownNow()

        val failed = assertInstanceOf(TransferResult.Failed::class.java, r)
        assertTrue(failed.reason.contains("size"), "reason: ${failed.reason}")
        assertTrue(cancelSeen.get(5, TimeUnit.SECONDS).hasFileCancel(), "must send FileCancel on overflow")
        assertEquals(0, Files.list(tempDir).use { it.count() }, "temp part must be deleted on overflow")
        assertFalse(Files.exists(destDir.resolve("over.bin")), "nothing may land at destination")
    }

    // ---- Round-trip: multi-chunk file, SHA-256 verified, atomic rename -------------------------

    @Test
    fun roundTripVerifiesAndAtomicRenames(@TempDir tmp: Path) {
        val src = tmp.resolve("src.bin")
        val payload = Random(7).nextBytes(256 * 1024 + 123) // multi-chunk, non-aligned tail
        Files.write(src, payload)
        val destDir = tmp.resolve("dest")
        val tempDir = tmp.resolve("scratch")

        val (result, recvResult) = runTransfer(src, destDir, tempDir, name = "photo.bin")

        val completed = assertInstanceOf(TransferResult.Completed::class.java, recvResult)
        assertEquals(payload.size.toLong(), completed.bytes)
        val dest = destDir.resolve("photo.bin")
        assertTrue(Files.exists(dest), "destination must exist after atomic rename")
        assertArrayEquals(payload, Files.readAllBytes(dest), "received bytes must equal source")
        assertArrayEquals(sha256(payload), sha256(Files.readAllBytes(dest)), "hash must match")
        assertInstanceOf(TransferResult.Completed::class.java, result)
        // no leftover temp part
        assertEquals(0, Files.list(tempDir).use { it.count() }, "temp part must be gone on success")
    }

    // ---- Hash mismatch: receiver fails, leaves NO partial at destination -----------------------

    @Test
    fun hashMismatchLeavesNoFileAtDestination(@TempDir tmp: Path) {
        val src = tmp.resolve("src.bin")
        Files.write(src, Random(1).nextBytes(200 * 1024))
        val destDir = tmp.resolve("dest")
        val tempDir = tmp.resolve("scratch")
        Files.createDirectories(destDir)
        Files.createDirectories(tempDir)

        // Sender lies about the hash: receiver must reject on FileComplete.
        val corruptSha = ByteArray(32) { 0x11 }
        val recvFut = asyncReceive(destDir, tempDir)
        val senderChan: FrameChannel
        val recvChan: FrameChannel
        pipePair().let { senderChan = it.first; recvChan = it.second }
        recvFut.attach(recvChan)

        val exec = Executors.newSingleThreadExecutor()
        val sendFut = exec.submit<TransferResult> {
            forgedSend(senderChan, src, corruptSha, name = "x.bin")
        }
        val recv = recvFut.future.get(30, TimeUnit.SECONDS)
        sendFut.get(30, TimeUnit.SECONDS)
        exec.shutdownNow()

        val failed = assertInstanceOf(TransferResult.Failed::class.java, recv)
        assertTrue(failed.reason.contains("mismatch"), "reason: ${failed.reason}")
        assertFalse(Files.exists(destDir.resolve("x.bin")), "no partial file may be left at destination")
        assertEquals(0, Files.list(tempDir).use { it.count() }, "temp part must be deleted on mismatch")
    }

    // ---- Decline: receiver policy returns false -> FileCancel, no files ------------------------

    @Test
    fun declineSendsCancelAndWritesNothing(@TempDir tmp: Path) {
        val src = tmp.resolve("src.bin")
        Files.write(src, Random(2).nextBytes(100 * 1024))
        val destDir = tmp.resolve("dest")
        val tempDir = tmp.resolve("scratch")
        val (sChan, rChan) = pipePair()
        val exec = Executors.newFixedThreadPool(2)
        val recvFut = exec.submit<TransferResult> {
            FileReceiver.receive(rChan, destDir, tempDir, accept = { false })
        }
        val sendFut = exec.submit<TransferResult> {
            FileSender.send(sChan, src, transferId = "t", name = "x.bin")
        }
        assertInstanceOf(TransferResult.Cancelled::class.java, recvFut.get(30, TimeUnit.SECONDS))
        assertInstanceOf(TransferResult.Cancelled::class.java, sendFut.get(30, TimeUnit.SECONDS))
        exec.shutdownNow()
        assertFalse(Files.exists(destDir.resolve("x.bin")))
    }

    // ---- Resume: interrupt after N chunks, then resume from the partial length -----------------

    @Test
    fun resumeSkipsAlreadyReceivedPrefixAndVerifies(@TempDir tmp: Path) {
        val src = tmp.resolve("src.bin")
        val payload = Random(9).nextBytes(256 * 1024) // exactly 4 chunks of 64 KiB
        Files.write(src, payload)
        val destDir = tmp.resolve("dest")
        val tempDir = tmp.resolve("scratch")
        Files.createDirectories(destDir)
        Files.createDirectories(tempDir)
        val digest = sha256(payload)

        // --- Attempt 1: sender delivers only 2 chunks, then "drops" (closes) mid-transfer. ------
        run {
            val (sChan, rChan) = pipePair()
            val exec = Executors.newFixedThreadPool(2)
            val recvFut = exec.submit<TransferResult> { FileReceiver.receive(rChan, destDir, tempDir) }
            exec.submit {
                // Custom sender: offer, read accept, send 2 chunks, then close the pipe (interrupt).
                sChan.send(offerEnv("t1", "big.bin", payload.size.toLong(), digest))
                val accept = sChan.receive()!!
                assertTrue(accept.hasFileAccept())
                assertEquals(0L, accept.fileAccept.resumeOffset)
                var off = 0
                repeat(2) {
                    sChan.send(chunkEnv("t1", off.toLong(), payload, off, 64 * 1024))
                    off += 64 * 1024
                }
                (sChan as PipeChannel).closeOut() // simulate a mid-transfer connection drop
            }
            val r1 = recvFut.get(30, TimeUnit.SECONDS)
            exec.shutdownNow()
            assertInstanceOf(TransferResult.Interrupted::class.java, r1)
        }

        // A temp part of exactly 2 chunks must remain for resume.
        val part = Files.list(tempDir).use { it.filter { p -> p.toString().endsWith(".part") }.findFirst().get() }
        assertEquals((128 * 1024).toLong(), Files.size(part), "partial temp part must hold the first 2 chunks")

        // --- Attempt 2: fresh transfer; receiver replies resume_offset=partial_len; sender resumes.
        val observedResumeOffset = CompletableFuture<Long>()
        run {
            val (sChan, rChan) = pipePair()
            val exec = Executors.newFixedThreadPool(2)
            val recvFut = exec.submit<TransferResult> { FileReceiver.receive(rChan, destDir, tempDir) }
            val sendFut = exec.submit<TransferResult> {
                FileSender.send(
                    // wrap the real sender's channel to observe the resume_offset it honors
                    object : FrameChannel by sChan {
                        override fun receive(): Envelope? {
                            val e = sChan.receive()
                            if (e != null && e.hasFileAccept()) observedResumeOffset.complete(e.fileAccept.resumeOffset)
                            return e
                        }
                    },
                    src, transferId = "t2", name = "big.bin",
                )
            }
            val r2 = recvFut.get(30, TimeUnit.SECONDS)
            val s2 = sendFut.get(30, TimeUnit.SECONDS)
            exec.shutdownNow()
            assertInstanceOf(TransferResult.Completed::class.java, r2)
            assertInstanceOf(TransferResult.Completed::class.java, s2)
        }

        assertEquals((128 * 1024).toLong(), observedResumeOffset.get(1, TimeUnit.SECONDS),
            "sender must resume at the already-received prefix length")
        val dest = destDir.resolve("big.bin")
        assertArrayEquals(payload, Files.readAllBytes(dest), "resumed file must equal source")
        assertArrayEquals(digest, sha256(Files.readAllBytes(dest)), "resumed file hash must verify")
    }

    // ---- helpers -------------------------------------------------------------------------------

    private fun sha256(b: ByteArray): ByteArray = MessageDigest.getInstance("SHA-256").digest(b)

    private fun offerEnv(id: String, name: String, size: Long, sha: ByteArray) =
        Envelope.newBuilder().setProtocolVersion(1)
            .setFileOffer(
                FileOffer.newBuilder().setTransferId(id).setName(name).setSize(size)
                    .setSha256(com.google.protobuf.ByteString.copyFrom(sha)),
            ).build()

    private fun chunkEnv(id: String, offset: Long, buf: ByteArray, from: Int, len: Int) =
        Envelope.newBuilder().setProtocolVersion(1)
            .setFileChunk(
                FileChunk.newBuilder().setTransferId(id).setOffset(offset)
                    .setData(com.google.protobuf.ByteString.copyFrom(buf, from, minOf(len, buf.size - from))),
            ).build()

    private fun forgedSend(channel: FrameChannel, src: Path, forgedSha: ByteArray, name: String): TransferResult {
        val size = Files.size(src)
        channel.send(offerEnv("t", name, size, forgedSha))
        val reply = channel.receive() ?: return TransferResult.Interrupted
        if (!reply.hasFileAccept()) return TransferResult.Failed("no accept")
        val bytes = Files.readAllBytes(src)
        var off = 0
        while (off < bytes.size) {
            val n = minOf(64 * 1024, bytes.size - off)
            channel.send(chunkEnv("t", off.toLong(), bytes, off, n))
            off += n
        }
        channel.send(
            Envelope.newBuilder().setProtocolVersion(1)
                .setFileComplete(app.compote.protocol.gen.FileComplete.newBuilder().setTransferId("t")).build(),
        )
        return TransferResult.Completed(size)
    }

    private fun runTransfer(src: Path, destDir: Path, tempDir: Path, name: String): Pair<TransferResult, TransferResult> {
        val (sChan, rChan) = pipePair()
        val exec = Executors.newFixedThreadPool(2)
        val recvFut = exec.submit<TransferResult> { FileReceiver.receive(rChan, destDir, tempDir) }
        val sendFut = exec.submit<TransferResult> { FileSender.send(sChan, src, transferId = "t", name = name) }
        val r = recvFut.get(30, TimeUnit.SECONDS)
        val s = sendFut.get(30, TimeUnit.SECONDS)
        exec.shutdownNow()
        return s to r
    }

    // Async-receive helper for the mismatch test (channel attached after construction).
    private class DeferredReceive(val destDir: Path, val tempDir: Path) {
        val future = CompletableFuture<TransferResult>()
        private val exec = Executors.newSingleThreadExecutor()
        fun attach(chan: FrameChannel) {
            exec.submit { future.complete(FileReceiver.receive(chan, destDir, tempDir)) }
        }
    }

    private fun asyncReceive(destDir: Path, tempDir: Path) = DeferredReceive(destDir, tempDir)

    private fun queueChannel(inbound: LinkedBlockingQueue<Envelope>, onSend: (Envelope) -> Unit = {}) =
        object : FrameChannel {
            override fun send(env: Envelope) = onSend(env)
            override fun receive(): Envelope? = inbound.take()
        }

    /** A [FrameChannel] backed by piped streams; closeOut() simulates a connection drop. */
    private class PipeChannel(private val inp: PipedInputStream, private val out: PipedOutputStream) : FrameChannel {
        private val delegate = StreamFrameChannel(inp, out)
        override fun send(env: Envelope) = delegate.send(env)
        override fun receive(): Envelope? = delegate.receive()
        fun closeOut() = out.close()
    }

    /** Two cross-wired [PipeChannel]s: a.out -> b.in and b.out -> a.in. */
    private fun pipePair(): Pair<FrameChannel, FrameChannel> {
        val aToB = PipedOutputStream()
        val bIn = PipedInputStream(aToB, 1 shl 20)
        val bToA = PipedOutputStream()
        val aIn = PipedInputStream(bToA, 1 shl 20)
        return PipeChannel(aIn, aToB) to PipeChannel(bIn, bToA)
    }
}
