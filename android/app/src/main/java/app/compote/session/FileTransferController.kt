package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.FileCancel
import app.compote.transport.FileName
import app.compote.transport.FileReceiver
import app.compote.transport.FileSender
import app.compote.transport.TransferProgress
import app.compote.transport.TransferResult
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executor
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Bound concurrent file transfers (P2-1): a flooding (authenticated-but-hostile/buggy) peer must not
 * be able to spawn unbounded threads OR unbounded temp files. A small FIXED pool caps how many
 * transfers run (and thus how many `.part`s exist) at once; a BOUNDED queue caps pending ones. Excess
 * is declined (see [FileTransferController.startReceive]) rather than fanning out into new threads.
 */
internal const val FILE_TRANSFER_THREADS: Int = 4
internal const val FILE_TRANSFER_QUEUE_CAPACITY: Int = 64

private val fileTransferThreadSeq = AtomicInteger(0)

/** The bounded default worker pool (fixed size + bounded queue). Exposed for tests to assert bounds. */
internal fun defaultFileTransferExecutor(threads: Int = FILE_TRANSFER_THREADS): ThreadPoolExecutor =
    ThreadPoolExecutor(
        threads,
        threads,
        60L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue(FILE_TRANSFER_QUEUE_CAPACITY),
    ) { r -> Thread(r, "file-transfer-${fileTransferThreadSeq.incrementAndGet()}").apply { isDaemon = true } }
        .apply { allowCoreThreadTimeOut(true) }

/**
 * The Android-free core of the phone's file feature: it drives the blocking `:core:transport` engine
 * ([FileSender] / [FileReceiver]) over per-transfer [QueueFrameChannel]s, gated on the `files`
 * capability + a live session. It NEVER reads the socket (the [SessionChannel] reader owns that): the
 * [FilePlugin] feeds inbound File* frames in via [onInboundFrame]; this demuxes them by `transfer_id`.
 *
 * Receive: an inbound `FileOffer` (when enabled + connected) spawns a [FileReceiver] writing a temp
 * part into [stagingDir] (app cache — NOT world-readable) and, on verify + atomic rename, publishes
 * the finished file to the user's Downloads via [store]. A size-cap / free-space precheck declines an
 * over-large / no-room offer (engine emits `FileCancel`; nothing is written). Send: [sendFile] stages
 * the picked content to a temp file (streamed — never fully in memory), then a [FileSender] offers +
 * streams it. Both directions report progress and support [cancel] (which cleans up any temp part).
 *
 * The protocol moves one file at a time (PROTOCOL.md §8.7), so sends run one after another on
 * [sendExecutor]. Receives have their own [executor], so a waiting send can never block one.
 *
 * Everything runs off the caller's thread; state snapshots are emitted via [onUpdate].
 * PRIVACY: no file contents or paths are logged — only ids + sizes surface anywhere.
 */
public class FileTransferController(
    private val stagingDir: Path,
    private val store: FileStore,
    private val maxBytes: Long = FILE_MAX_BYTES,
    private val executor: Executor = defaultFileTransferExecutor(),
    private val sendExecutor: Executor = defaultFileTransferExecutor(threads = 1),
    private val newTransferId: () -> String = { UUID.randomUUID().toString() },
    private val onUpdate: (List<FileTransferInfo>) -> Unit = {},
) {
    @Volatile private var enabled: Boolean = false
    @Volatile private var sink: ((Envelope) -> Unit)? = null

    private val channels = ConcurrentHashMap<String, Active>()
    private val lock = Any()
    private val transfers = LinkedHashMap<String, FileTransferInfo>()

    private class Active(
        val channel: QueueFrameChannel,
        val mime: String,
        val senderCancel: AtomicBoolean = AtomicBoolean(false),
        @Volatile var lastEmitted: Long = -1L,
    )

    /**
     * The `files` capability is enabled (toggle on AND storage permission granted). Turning it OFF
     * cancels every in-flight transfer (notifies the peer, deletes any temp part, publishes nothing) so
     * a running receive can't still land in Downloads after the user disabled the feature.
     */
    public fun setCapabilityEnabled(on: Boolean) {
        enabled = on
        if (!on) channels.keys.toList().forEach { cancel(it) }
    }

    /**
     * Adopt the live session's send on connect, or clear it (null) on disconnect/drop/teardown. A
     * disconnect poisons every in-flight transfer's channel so no engine thread hangs on a dead socket
     * (a receiver keeps its temp part for a future resume; a sender ends Interrupted).
     */
    public fun setSession(send: ((Envelope) -> Unit)?) {
        sink = send
        if (send == null) channels.values.forEach { it.channel.poison() }
    }

    /** True iff a new outbound send may start (capability enabled AND a live session). */
    public val isActive: Boolean get() = enabled && sink != null

    // ---- inbound (from the FilePlugin, on the session reader thread) ---------------------------

    /** Route one inbound File* frame: a fresh `FileOffer` starts a receive; the rest feed their transfer. */
    public fun onInboundFrame(env: Envelope) {
        val id = transferIdOf(env)
        if (id.isEmpty()) return
        val active = channels[id]
        when {
            active != null -> {
                // A FileSender stops reading once its offer is accepted, so it polls this flag instead.
                if (env.hasFileCancel()) active.senderCancel.set(true)
                active.channel.enqueue(env)
            }
            env.hasFileOffer() -> startReceive(env)
            else -> Unit // a stray frame for an unknown/finished transfer — ignore (forward-compatible)
        }
    }

    private fun startReceive(offerEnv: Envelope) {
        val send = sink
        val offer = offerEnv.fileOffer
        val id = offer.transferId
        // Gate: only accept when the capability is on and the session is live. Decline anything else so
        // a peer that raced the toggle-off / disconnect gets a clean FileCancel rather than a hang.
        if (!enabled || send == null) {
            send?.invoke(cancelEnvelope(id, "files disabled"))
            return
        }
        val channel = QueueFrameChannel { env -> (sink ?: throw java.io.IOException("no session")).invoke(env) }
        channel.enqueue(offerEnv) // seed: the engine reads the offer first
        val active = Active(channel, offer.mime)
        register(active, FileTransferInfo(id, FileName.sanitize(offer.name), FileDirection.INCOMING, 0, offer.size, FileStatus.ACTIVE))
        if (sink !== send) channel.poison() // the session ended before setSession() could see this one
        val submitted = runCatching {
            executor.execute {
                val result = runCatching {
                    FileReceiver.receive(
                        channel = channel,
                        destDir = stagingDir,
                        tempDir = stagingDir,
                        accept = { o -> fileOfferAcceptable(o.size, store.freeSpace(), maxBytes) },
                        progress = progressFor(id),
                    )
                }.getOrElse { TransferResult.Failed("receive error") }
                finishReceive(id, active, result)
            }
        }.isSuccess
        // P2-1: the bounded pool is saturated — decline rather than fan out. Nothing was written yet
        // (the receiver never ran), so tell the peer to stop and drop the row cleanly.
        if (!submitted) {
            channels.remove(id)
            update(id) { it.copy(status = FileStatus.FAILED) }
            send.invoke(cancelEnvelope(id, "busy"))
        }
    }

    /** The engine is done with [id]: forget it, and release a reader still waiting to hand it a frame. */
    private fun retire(id: String, active: Active) {
        channels.remove(id)
        active.channel.poison()
    }

    private fun finishReceive(id: String, active: Active, result: TransferResult) {
        retire(id, active)
        when (result) {
            is TransferResult.Completed -> {
                val path = result.path
                if (path == null) {
                    update(id) { it.copy(status = FileStatus.FAILED) }
                    return
                }
                // P2-3: the engine renamed the verified file to its plaintext final name in cache. Re-stage
                // it under a `.part` name BEFORE publishing so ANY crash mid-publish (rename→publish→delete)
                // leaves only a PartSweeper-cleanable carcass — never a decrypted file the sweeper ignores.
                val displayName = path.fileName.toString()
                val guarded = runCatching {
                    val p = path.resolveSibling("$displayName.part")
                    Files.move(path, p, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                    p
                }.getOrDefault(path)
                val published = runCatching {
                    store.publishToDownloads(guarded, displayName, active.mime) != null
                }.getOrDefault(false)
                runCatching { Files.deleteIfExists(guarded) } // never leave content in cache
                update(id) { it.copy(bytes = it.total, status = if (published) FileStatus.COMPLETED else FileStatus.FAILED) }
            }
            is TransferResult.Cancelled -> update(id) { it.copy(status = FileStatus.CANCELLED) }
            else -> update(id) { it.copy(status = FileStatus.FAILED) } // Failed / Interrupted
        }
    }

    // ---- outbound (from the UI: share target / picker) -----------------------------------------

    /**
     * Stage [source] to a temp file (streamed) and offer + stream it to the Mac. Returns the new
     * `transfer_id`, or null if gated off, the size is unknown, or it exceeds [maxBytes]. Runs entirely
     * off the caller's thread; progress + terminal state surface via [onUpdate].
     */
    public fun sendFile(source: FileSource): String? = startSend(source, requireCapability = true)

    /**
     * Photos reuse (§8.8): stream an already-resolved original over the SAME verified engine + session
     * as [sendFile], but gated by the CALLER (the [PhotoController]: `photos` enabled + live session)
     * rather than the `files` toggle — a photo download must not require the files capability. Still
     * requires a live session and respects the same size caps. Returns the transfer id, or null if
     * there is no session, the size is unknown, or it exceeds [maxBytes].
     */
    public fun sendResolved(source: FileSource): String? = startSend(source, requireCapability = false)

    private fun startSend(source: FileSource, requireCapability: Boolean): String? {
        val send = sink
        if (send == null) return null
        if (requireCapability && !enabled) return null
        // P2-2: precheck free space (size + margin for the single staged copy) BEFORE staging so a huge
        // original is declined up front — never half-copied into cache. Also enforces the size cap.
        if (!outboundStageAcceptable(source.size, store.freeSpace(), maxBytes)) return null
        val id = newTransferId()
        val name = FileName.sanitize(source.displayName)
        val channel = QueueFrameChannel { env -> (sink ?: throw java.io.IOException("no session")).invoke(env) }
        val active = Active(channel, source.mime)
        register(active, FileTransferInfo(id, name, FileDirection.OUTGOING, 0, source.size, FileStatus.ACTIVE))
        if (sink !== send) channel.poison() // the session ended before setSession() could see this one
        val submitted = runCatching {
            sendExecutor.execute {
                val staged: Path = try {
                    stageOutbound(source)
                } catch (_: Throwable) {
                    channels.remove(id)
                    update(id) { it.copy(status = FileStatus.FAILED) }
                    return@execute
                }
                val result = runCatching {
                    // Cancelled while it waited: an offer now would leave the Mac waiting for the file.
                    if (active.senderCancel.get()) return@runCatching TransferResult.Cancelled
                    FileSender.send(
                        channel = channel,
                        source = staged,
                        transferId = id,
                        name = name,
                        mime = source.mime,
                        cancelled = { active.senderCancel.get() },
                        progress = progressFor(id),
                    )
                }.getOrElse { TransferResult.Failed("send error") }
                runCatching { Files.deleteIfExists(staged) }
                retire(id, active)
                when (result) {
                    is TransferResult.Completed -> update(id) { it.copy(bytes = it.total, status = FileStatus.COMPLETED) }
                    is TransferResult.Cancelled -> update(id) { it.copy(status = FileStatus.CANCELLED) }
                    else -> update(id) { it.copy(status = FileStatus.FAILED) }
                }
            }
        }.isSuccess
        // P2-1: the bounded pool is saturated — decline the send (nothing staged yet) rather than spawn.
        if (!submitted) {
            channels.remove(id)
            update(id) { it.copy(status = FileStatus.FAILED) }
            return null
        }
        return id
    }

    private fun stageOutbound(source: FileSource): Path {
        Files.createDirectories(stagingDir)
        val tmp = Files.createTempFile(stagingDir, "send-", ".part")
        source.openStream().use { ins -> Files.copy(ins, tmp, StandardCopyOption.REPLACE_EXISTING) }
        return tmp
    }

    // ---- cancel --------------------------------------------------------------------------------

    /**
     * Cancel a live transfer: tell the peer (a `FileCancel`), flip the sender's cancel poll, and feed a
     * synthetic `FileCancel` into the engine so a receiver deletes its temp part and a sender parked on
     * the accept wakes — both end cleanly with no partial file left behind.
     */
    public fun cancel(id: String) {
        val active = channels[id] ?: return
        sink?.invoke(cancelEnvelope(id, "cancelled by user"))
        active.senderCancel.set(true)
        active.channel.cancelWith(cancelEnvelope(id, "cancelled locally"))
    }

    // ---- snapshot / progress plumbing ----------------------------------------------------------

    private fun register(active: Active, info: FileTransferInfo) {
        channels[info.id] = active
        synchronized(lock) { transfers[info.id] = info }
        emit()
    }

    private fun update(id: String, f: (FileTransferInfo) -> FileTransferInfo) {
        synchronized(lock) { transfers[id]?.let { transfers[id] = f(it) } }
        emit()
    }

    private fun progressFor(id: String): TransferProgress = TransferProgress { bytes, total ->
        val active = channels[id]
        // Throttle: emit on the first byte, each ~1% (or 512 KiB), and completion — not every 64 KiB chunk.
        val step = maxOf(total / 100, 512L * 1024)
        if (active == null || bytes == total || bytes - active.lastEmitted >= step) {
            active?.lastEmitted = bytes
            update(id) { it.copy(bytes = bytes, total = total) }
        }
    }

    private fun emit() {
        val snapshot = synchronized(lock) { transfers.values.toList() }
        runCatching { onUpdate(snapshot) }
    }

    /** Current snapshot of all transfers (live + terminal), newest last. */
    public fun snapshot(): List<FileTransferInfo> = synchronized(lock) { transfers.values.toList() }

    /** Drop finished (non-[FileStatus.ACTIVE]) rows — a UI "clear completed" affordance. */
    public fun clearTerminal() {
        synchronized(lock) { transfers.values.removeAll { it.status != FileStatus.ACTIVE } }
        emit()
    }

    private fun cancelEnvelope(id: String, reason: String): Envelope =
        Envelope.newBuilder().setProtocolVersion(1)
            .setFileCancel(FileCancel.newBuilder().setTransferId(id).setReason(reason))
            .build()
}
