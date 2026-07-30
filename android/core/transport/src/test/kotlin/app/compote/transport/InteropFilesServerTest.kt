package app.compote.transport

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.FileChunk
import app.compote.protocol.gen.FileOffer
import com.google.protobuf.ByteString
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.condition.EnabledIfEnvironmentVariable
import java.io.File
import java.nio.file.Files
import java.nio.file.Path
import java.security.MessageDigest
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket

/**
 * Cross-language interop rig, Phase D (`tools/interop/run-interop.sh`): the JVM side plays the
 * mutual-TLS **server**; the real Swift `CompoteTransport` client (`InteropFilesClientTests.swift`)
 * is the peer. Proves the file-transfer ENGINE (PROTOCOL.md §8.7) interoperates byte-exact over the
 * encrypted TLS session, in three sequential connections:
 *
 *   conn 1 — round-trip: JVM SENDS `rt.bin` (256 KiB, multi-chunk) -> Swift receives + verifies;
 *            then Swift SENDS `rev.bin` -> JVM receives + verifies (reverse direction, same link).
 *   conn 2 — interrupt: JVM offers `res.bin`, streams only 2 chunks, then drops (closes) mid-transfer;
 *            the Swift receiver retains a 128 KiB temp part.
 *   conn 3 — resume: JVM re-offers `res.bin` in full; the Swift receiver replies
 *            FileAccept{resume_offset=131072} and the sender resumes -> final file verifies.
 *
 * Gated on `COMPOTE_INTEROP_DIR` so it is inert under a normal `./gradlew :core:transport:test`.
 */
@EnabledIfEnvironmentVariable(named = "COMPOTE_INTEROP_DIR", matches = ".+")
class InteropFilesServerTest {

    private val serverId = "jvm-files-server"
    private val clientId = "swift-files-client"
    private val chunk = 64 * 1024

    private fun log(msg: String) = println("[jvm-files] $msg")

    private fun writeAtomic(target: File, bytes: ByteArray) {
        val tmp = File(target.parentFile, target.name + ".tmp")
        tmp.writeBytes(bytes)
        check(tmp.renameTo(target)) { "atomic rename failed for ${target.absolutePath}" }
    }

    private fun waitForFile(f: File, timeoutMs: Long): ByteArray {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (f.exists() && f.length() > 0) return f.readBytes()
            Thread.sleep(50)
        }
        error("timed out after ${timeoutMs}ms waiting for ${f.absolutePath}")
    }

    private fun pattern(size: Int, a: Int, b: Int): ByteArray =
        ByteArray(size) { ((it * a + b) and 0xFF).toByte() }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }

    @Test
    fun fileRoundTripAndResume() {
        val dir = File(System.getenv("COMPOTE_INTEROP_DIR"))
        require(dir.isDirectory) { "COMPOTE_INTEROP_DIR is not a directory: $dir" }
        val work = Files.createTempDirectory("jvm-files-work")

        // Deterministic payloads (regenerated identically on both stacks).
        val rt = pattern(256 * 1024, 31, 7)      // JVM -> Swift
        val rev = pattern(192 * 1024, 17, 3)     // Swift -> JVM
        val res = pattern(256 * 1024, 13, 5)     // JVM -> Swift (interrupt + resume)
        val rtSrc = work.resolve("rt.bin").also { Files.write(it, rt) }
        val resSrc = work.resolve("res.bin").also { Files.write(it, res) }
        val recvDir: Path = work.resolve("recv")
        val tempDir: Path = work.resolve("scratch")
        val revSha = sha256Hex(rev)

        // Mutual-TLS 1.3 server pinned to the Swift client cert (mirrors Phase A).
        val identity = DeviceIdentity.generate(deviceId = serverId)
        writeAtomic(File(dir, "jvm-files-cert.der"), identity.certificate.encoded)
        val swiftDer = waitForFile(File(dir, "swift-files-cert.der"), 120_000)
        val swiftCert = CertificateFactory.getInstance("X.509")
            .generateCertificate(swiftDer.inputStream()) as X509Certificate
        val store = InMemoryTrustStore().apply { pin(clientId, swiftCert) }

        val ctx = Tls.sslContext(identity, PinningTrustManager(store, expectedDeviceId = clientId))
        val ss = ctx.serverSocketFactory.createServerSocket(0) as SSLServerSocket
        ss.needClientAuth = true
        ss.enabledProtocols = arrayOf("TLSv1.3")
        ss.soTimeout = 120_000
        val port = ss.localPort
        // Readiness signal LAST.
        writeAtomic(File(dir, "jvm-files-port.txt"), port.toString().toByteArray())

        var rtSentSha = ""
        var revRecvSha = ""
        var revBytesOk = false

        ss.use {
            // --- conn 1: round-trip both directions -------------------------------------------
            (ss.accept() as SSLSocket).use { socket ->
                socket.soTimeout = 120_000
                val ch = StreamFrameChannel(socket.inputStream, socket.outputStream)
                // 1a: JVM sends rt.bin
                val s = FileSender.send(ch, rtSrc, transferId = "rt", name = "rt.bin")
                require(s is TransferResult.Completed) { "rt send not completed: $s" }
                rtSentSha = sha256Hex(rt)
                log("conn1: sent rt.bin (${rt.size} bytes, sha=${rtSentSha.take(12)}…)")
                // 1b: JVM receives rev.bin (reverse direction)
                val r = FileReceiver.receive(ch, recvDir, tempDir)
                require(r is TransferResult.Completed) { "rev receive not completed: $r" }
                val received = Files.readAllBytes(r.path!!)
                revRecvSha = sha256Hex(received)
                revBytesOk = received.contentEquals(rev)
                assertArrayEquals(rev, received, "reverse-direction bytes must equal Swift source")
                assertEquals(revSha, revRecvSha, "reverse-direction hash must match")
                log("conn1: received rev.bin (${received.size} bytes, bytesOk=$revBytesOk)")
            }

            // --- conn 2: interrupt (offer + 2 chunks of res.bin, then drop) --------------------
            (ss.accept() as SSLSocket).use { socket ->
                socket.soTimeout = 120_000
                val out = socket.outputStream
                val input = socket.inputStream
                FrameStream.write(
                    out,
                    Envelope.newBuilder().setProtocolVersion(1).setFileOffer(
                        FileOffer.newBuilder().setTransferId("res").setName("res.bin")
                            .setSize(res.size.toLong())
                            .setSha256(ByteString.copyFrom(MessageDigest.getInstance("SHA-256").digest(res))),
                    ).build(),
                )
                val accept = FrameStream.read(input) ?: error("no FileAccept on conn2")
                require(accept.hasFileAccept() && accept.fileAccept.resumeOffset == 0L) {
                    "expected fresh FileAccept(0), got $accept"
                }
                var off = 0
                repeat(2) {
                    FrameStream.write(
                        out,
                        Envelope.newBuilder().setProtocolVersion(1).setFileChunk(
                            FileChunk.newBuilder().setTransferId("res").setOffset(off.toLong())
                                .setData(ByteString.copyFrom(res, off, chunk)),
                        ).build(),
                    )
                    off += chunk
                }
                log("conn2: sent 2 chunks (128 KiB) then dropping mid-transfer")
                // Close WITHOUT FileComplete -> the Swift receiver must retain its temp part.
            }

            // --- conn 3: resume (full send; sender must skip the 128 KiB prefix) ---------------
            (ss.accept() as SSLSocket).use { socket ->
                socket.soTimeout = 120_000
                val ch = StreamFrameChannel(socket.inputStream, socket.outputStream)
                val s = FileSender.send(ch, resSrc, transferId = "res2", name = "res.bin")
                require(s is TransferResult.Completed) { "res resume send not completed: $s" }
                // Completed.bytes == remaining after resume (256 KiB - 128 KiB) proves the skip.
                assertEquals((res.size - 128 * 1024).toLong(), s.bytes, "sender must have skipped the 128 KiB prefix")
                log("conn3: resumed res.bin, streamed only ${s.bytes} bytes (skipped 131072)")
            }
        }

        writeAtomic(
            File(dir, "jvm-files-result.txt"),
            ("rt-sent=$rtSentSha/${rt.size}\n" +
                "rev-recv=$revRecvSha/${192 * 1024}\n" +
                "rev-bytes-ok=$revBytesOk\n").toByteArray(),
        )
    }
}
