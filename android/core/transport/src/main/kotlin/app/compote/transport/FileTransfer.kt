package app.compote.transport

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.FileAccept
import app.compote.protocol.gen.FileCancel
import app.compote.protocol.gen.FileChunk
import app.compote.protocol.gen.FileComplete
import app.compote.protocol.gen.FileOffer
import com.google.protobuf.ByteString
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.io.RandomAccessFile
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap

/**
 * Cross-language file-transfer engine (JVM side) — see PROTOCOL.md §8.7. Byte-for-byte
 * interoperable with the Swift `FileTransfer` (proven by the interop rig, Phase D).
 *
 * Every transfer is chunked (~64 KiB, bounded memory — never buffers the whole file),
 * SHA-256-verified end-to-end, offset-resumable, and committed via a temp file + atomic
 * rename so a partial file is NEVER observed at the destination. The received name is
 * sanitized to a bare basename to prevent path traversal.
 *
 * Chunks ride the ESTABLISHED encrypted session (MVP); a payload side-channel is a follow-up.
 */

/** Duplex stream of [Envelope] frames — the transport the transfer engine drives. */
interface FrameChannel {
    fun send(env: Envelope)

    /** Next frame, or null on a clean EOF at a frame boundary. */
    fun receive(): Envelope?
}

/** [FrameChannel] over blocking [InputStream]/[OutputStream] (production sockets, interop rig). */
class StreamFrameChannel(
    private val input: InputStream,
    private val output: OutputStream,
) : FrameChannel {
    override fun send(env: Envelope) = FrameStream.write(output, env)

    override fun receive(): Envelope? = FrameStream.read(input)
}

/** Outcome of one transfer, from either endpoint's perspective. */
sealed interface TransferResult {
    /** Fully transferred + (receiver) verified + atomically renamed to the destination. */
    data class Completed(val bytes: Long, val path: Path? = null) : TransferResult

    /** Aborted by an explicit FileCancel or a policy decline — temp part deleted. */
    data object Cancelled : TransferResult

    /** Connection dropped mid-transfer — the receiver RETAINS its temp part for a later resume. */
    data object Interrupted : TransferResult

    /** Protocol/verification failure (e.g. hash mismatch) — receiver leaves NO partial at dest. */
    data class Failed(val reason: String) : TransferResult
}

/** Progress sink for the future UI: (bytesTransferred, totalBytes). */
fun interface TransferProgress {
    fun onProgress(bytes: Long, total: Long)
}

/**
 * Sanitizes an attacker-controlled [FileOffer.name] down to a safe bare basename (SECURITY, §8.7):
 * strips directory components and both separators, drops control/NUL bytes, and neutralizes
 * empty / dot-only names. The result is never a path — always a single path segment.
 */
object FileName {
    /**
     * Basename cap in UTF-8 BYTES (what NAME_MAX counts, not chars): keeps name + the `.<sha16>.part`
     * suffix well under NAME_MAX (255) on all targets.
     */
    private const val MAX_BASENAME = 200

    fun sanitize(raw: String): String {
        var name = raw.replace('\\', '/')
        name = name.substringAfterLast('/') // basename: drops any directory prefix incl. "../"
        name = buildString(name.length) { for (c in name) if (c.code >= 0x20) append(c) }
        name = name.trim()
        if (name.isEmpty() || name.all { it == '.' }) return "file"
        return capLength(name, MAX_BASENAME)
    }

    /** Bounds an over-long basename to [max] bytes, truncating the stem and preserving the extension. */
    private fun capLength(name: String, max: Int): String {
        if (utf8Size(name) <= max) return name
        val dot = name.lastIndexOf('.')
        // Only treat a trailing dot as an extension if it is real (present, not leading) and short enough
        // to leave room for at least one stem char.
        if (dot > 0) {
            val ext = name.substring(dot) // includes the dot
            val extSize = utf8Size(ext)
            if (extSize < max) return takeUtf8(name.substring(0, dot), max - extSize) + ext
        }
        return takeUtf8(name, max)
    }

    private fun utf8Size(s: String): Int = s.toByteArray(Charsets.UTF_8).size

    /** The longest prefix of [s] that encodes to at most [max] bytes, never splitting a surrogate pair. */
    private fun takeUtf8(s: String, max: Int): String {
        var end = 0
        var bytes = 0
        while (end < s.length) {
            val next = end + Character.charCount(s.codePointAt(end))
            bytes += utf8Size(s.substring(end, next))
            if (bytes > max) break
            end = next
        }
        return s.substring(0, end)
    }
}

internal const val FILE_CHUNK_SIZE = 64 * 1024

internal fun ByteArray.toHex(): String =
    joinToString("") { "%02x".format(it) }

private fun sha256Of(path: Path): ByteArray {
    val md = MessageDigest.getInstance("SHA-256")
    Files.newInputStream(path).use { ins ->
        val buf = ByteArray(FILE_CHUNK_SIZE)
        while (true) {
            val n = ins.read(buf)
            if (n < 0) break
            md.update(buf, 0, n)
        }
    }
    return md.digest()
}

private fun env(build: Envelope.Builder.() -> Unit): Envelope =
    Envelope.newBuilder().setProtocolVersion(1).apply(build).build()

private fun cancelEnv(transferId: String, reason: String): Envelope =
    env { setFileCancel(FileCancel.newBuilder().setTransferId(transferId).setReason(reason)) }

/** Sends one file: FileOffer -> await FileAccept{resume_offset} -> stream FileChunks -> FileComplete. */
object FileSender {
    /**
     * Blocks driving the whole send over [channel]. [cancelled] is polled before each chunk so a
     * local cancel aborts cleanly (sends FileCancel). A peer decline (FileCancel instead of
     * FileAccept) yields [TransferResult.Cancelled].
     */
    fun send(
        channel: FrameChannel,
        source: Path,
        transferId: String,
        name: String = source.fileName.toString(),
        mime: String = "",
        chunkSize: Int = FILE_CHUNK_SIZE,
        cancelled: () -> Boolean = { false },
        progress: TransferProgress = TransferProgress { _, _ -> },
    ): TransferResult {
        val size = Files.size(source)
        val digest = sha256Of(source)
        channel.send(
            env {
                setFileOffer(
                    FileOffer.newBuilder()
                        .setTransferId(transferId)
                        .setName(name)
                        .setSize(size)
                        .setMime(mime)
                        .setSha256(ByteString.copyFrom(digest)),
                )
            },
        )

        val reply = channel.receive() ?: return TransferResult.Interrupted
        when {
            reply.hasFileCancel() -> return TransferResult.Cancelled
            reply.hasFileAccept() -> Unit
            else -> return TransferResult.Failed("expected FileAccept, got ${reply.bodyCase}")
        }
        val start = reply.fileAccept.resumeOffset.coerceIn(0, size)
        progress.onProgress(start, size)

        try {
            RandomAccessFile(source.toFile(), "r").use { raf ->
                raf.seek(start)
                var offset = start
                val buf = ByteArray(chunkSize)
                while (offset < size) {
                    if (cancelled()) {
                        channel.send(cancelEnv(transferId, "cancelled by sender"))
                        return TransferResult.Cancelled
                    }
                    val toRead = minOf(chunkSize.toLong(), size - offset).toInt()
                    val n = raf.read(buf, 0, toRead)
                    if (n <= 0) {
                        // The source shrank after we hashed it: the peer can never verify this file.
                        channel.send(cancelEnv(transferId, "source changed"))
                        return TransferResult.Failed("source truncated at $offset of $size")
                    }
                    channel.send(
                        env {
                            setFileChunk(
                                FileChunk.newBuilder()
                                    .setTransferId(transferId)
                                    .setOffset(offset)
                                    .setData(ByteString.copyFrom(buf, 0, n)),
                            )
                        },
                    )
                    offset += n
                    progress.onProgress(offset, size)
                }
            }
            channel.send(env { setFileComplete(FileComplete.newBuilder().setTransferId(transferId)) })
        } catch (_: IOException) {
            return TransferResult.Interrupted
        }
        return TransferResult.Completed(size - start)
    }
}

/** Receives one file into [destDir] via a temp part + atomic rename; SHA-256 verified end-to-end. */
object FileReceiver {
    /** Parts being written right now, so two receives of the same file never share one. */
    private val partsInUse: MutableSet<Path> = ConcurrentHashMap.newKeySet()

    /**
     * Blocks driving the whole receive over [channel]. [accept] gates the incoming offer (return
     * false to decline -> sends FileCancel). Writes into `tempDir/<name>.<sha[:16]>.part`, resumes
     * from any matching part, and only ATOMIC-renames onto the destination after the full-file
     * SHA-256 + size verify. A mid-stream drop leaves the part for resume; cancel/mismatch deletes it.
     */
    fun receive(
        channel: FrameChannel,
        destDir: Path,
        tempDir: Path = destDir,
        accept: (FileOffer) -> Boolean = { true },
        progress: TransferProgress = TransferProgress { _, _ -> },
    ): TransferResult {
        val offerEnv = channel.receive() ?: return TransferResult.Interrupted
        if (offerEnv.hasFileCancel()) return TransferResult.Cancelled
        require(offerEnv.hasFileOffer()) { "expected FileOffer, got ${offerEnv.bodyCase}" }
        val offer = offerEnv.fileOffer
        val transferId = offer.transferId

        if (!accept(offer)) {
            channel.send(cancelEnv(transferId, "declined"))
            return TransferResult.Cancelled
        }

        val safeName = FileName.sanitize(offer.name)
        val sha = offer.sha256.toByteArray()
        Files.createDirectories(tempDir)
        Files.createDirectories(destDir)
        val partStem = "$safeName.${sha.toHex().take(16)}."
        val resumable = tempDir.resolve("${partStem}part")
        if (!partsInUse.add(resumable)) {
            // The same file is already arriving: give this copy its own part. It cannot be found again
            // for a resume, so it never outlives this call.
            val own = Files.createTempFile(tempDir, partStem, ".part")
            try {
                return receiveInto(own, channel, offer, safeName, sha, destDir, progress)
            } finally {
                Files.deleteIfExists(own)
            }
        }
        try {
            return receiveInto(resumable, channel, offer, safeName, sha, destDir, progress)
        } finally {
            partsInUse.remove(resumable)
        }
    }

    /** The receive itself, once the offer is accepted and [part] is exclusively ours. */
    private fun receiveInto(
        part: Path,
        channel: FrameChannel,
        offer: FileOffer,
        safeName: String,
        sha: ByteArray,
        destDir: Path,
        progress: TransferProgress,
    ): TransferResult {
        val transferId = offer.transferId
        // Resume offset: the length of a matching part (same name + same sha), 0..size; else fresh.
        var resumeOffset = 0L
        if (Files.exists(part)) {
            val plen = Files.size(part)
            if (plen in 0..offer.size) resumeOffset = plen else Files.deleteIfExists(part)
        }

        val md = MessageDigest.getInstance("SHA-256")
        if (resumeOffset > 0) {
            RandomAccessFile(part.toFile(), "r").use { raf ->
                val buf = ByteArray(FILE_CHUNK_SIZE)
                var rem = resumeOffset
                while (rem > 0) {
                    val n = raf.read(buf, 0, minOf(buf.size.toLong(), rem).toInt())
                    if (n <= 0) break
                    md.update(buf, 0, n)
                    rem -= n
                }
            }
        }

        channel.send(
            env {
                setFileAccept(
                    FileAccept.newBuilder().setTransferId(transferId).setResumeOffset(resumeOffset),
                )
            },
        )
        progress.onProgress(resumeOffset, offer.size)

        var written = resumeOffset
        try {
            RandomAccessFile(part.toFile(), "rw").use { raf ->
                raf.setLength(resumeOffset)
                raf.seek(resumeOffset)
                while (true) {
                    val e = channel.receive() ?: return TransferResult.Interrupted // retain part
                    when {
                        e.hasFileChunk() -> {
                            val c = e.fileChunk
                            if (c.offset != written) {
                                channel.send(cancelEnv(transferId, "out-of-order chunk"))
                                Files.deleteIfExists(part)
                                return TransferResult.Failed("out-of-order chunk: got ${c.offset}, expected $written")
                            }
                            val data = c.data.toByteArray()
                            // Bound the stream to the offered size: a peer must not write past what it
                            // offered (disk-exhaustion / size-cap bypass). Reject + delete the part so it
                            // is NOT retained as resumable.
                            if (written + data.size > offer.size) {
                                channel.send(cancelEnv(transferId, "size exceeded"))
                                Files.deleteIfExists(part)
                                return TransferResult.Failed(
                                    "size exceeded: offered ${offer.size}, got ${written + data.size}",
                                )
                            }
                            raf.write(data)
                            md.update(data)
                            written += data.size
                            progress.onProgress(written, offer.size)
                        }
                        e.hasFileComplete() -> {
                            if (written == offer.size && md.digest().contentEquals(sha)) {
                                raf.fd.sync()
                                val dest = uniqueDestination(destDir, safeName)
                                atomicMove(part, dest)
                                return TransferResult.Completed(written, dest)
                            }
                            Files.deleteIfExists(part)
                            return TransferResult.Failed("hash/size mismatch")
                        }
                        e.hasFileCancel() -> {
                            Files.deleteIfExists(part)
                            return TransferResult.Cancelled
                        }
                        else -> Unit // ignore unknown bodies (§2 forward-compat)
                    }
                }
                @Suppress("UNREACHABLE_CODE")
                TransferResult.Interrupted
            }
        } catch (_: IOException) {
            return TransferResult.Interrupted // connection dropped: retain part for resume
        }
    }

    private fun atomicMove(src: Path, dest: Path) {
        try {
            Files.move(src, dest, StandardCopyOption.ATOMIC_MOVE) // same volume: rename in place.
        } catch (_: Exception) {
            // Cross-volume: ATOMIC_MOVE is unsupported. Copy into the DESTINATION dir under a unique temp
            // name (same volume as dest), then ATOMIC_MOVE that onto the uniquely-reserved dest — never a
            // REPLACE_EXISTING onto a path we didn't reserve (which could clobber on a TOCTOU race).
            val tmp = Files.createTempFile(dest.parent, ".compote-", ".tmp")
            try {
                Files.copy(src, tmp, StandardCopyOption.REPLACE_EXISTING)
                Files.move(tmp, dest, StandardCopyOption.ATOMIC_MOVE)
                Files.deleteIfExists(src)
            } catch (e: Exception) {
                Files.deleteIfExists(tmp)
                throw e
            }
        }
    }

    /** Avoids clobbering an existing file: `name.ext` -> `name (1).ext`, `name (2).ext`, ... */
    private fun uniqueDestination(dir: Path, name: String): Path {
        val base = dir.resolve(name)
        if (!Files.exists(base)) return base
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        var i = 1
        while (true) {
            val candidate = dir.resolve("$stem ($i)$ext")
            if (!Files.exists(candidate)) return candidate
            i++
        }
    }
}
