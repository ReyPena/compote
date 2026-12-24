package app.compote.session

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import androidx.annotation.RequiresApi
import app.compote.protocol.gen.Envelope
import app.compote.transport.PartSweeper
import java.io.File
import java.nio.file.Files
import java.nio.file.Path
import java.util.concurrent.Executors

/**
 * The process-wide seam joining the three actors of file transfer: the
 * [app.compote.pairing.PairingViewModel] (live session send + `files` capability state), the
 * [FilePlugin] on the session reader thread (inbound File* frames), and the UI (a share target / the
 * "Send file to Mac" picker + the progress/cancel affordances). All transfer logic lives in the
 * injectable, Android-free [FileTransferController]; this object only supplies the Android pieces — an
 * app-cache staging dir (NOT world-readable), a [MediaStoreFileStore] destination, and content-URI
 * reads — and forwards progress snapshots to a UI [listener].
 *
 * Gating: the controller acts on an inbound offer / permits a send ONLY while the `files` capability is
 * enabled AND a session is live; a disconnect poisons in-flight transfers (no thread hangs). Threading:
 * [onInboundFrame] arrives on the reader thread and is handed straight to the controller (which owns its
 * own worker threads); [setSession]/[setCapabilityEnabled] arrive on main; [sendFile] offloads its
 * content-resolver metadata read off main.
 *
 * PRIVACY: holds no file contents; logs nothing here (only ids/sizes ever surface, in the controller).
 */
public object FileTransferBridge {
    @Volatile private var controller: FileTransferController? = null
    @Volatile private var appContext: Context? = null
    @Volatile private var listener: ((List<FileTransferInfo>) -> Unit)? = null
    @Volatile private var latest: List<FileTransferInfo> = emptyList()

    private var capabilityEnabled = false

    private val setup by lazy {
        Executors.newSingleThreadExecutor { r -> Thread(r, "file-send-setup").apply { isDaemon = true } }
    }

    /** MainActivity.onCreate: bind the app context + build the controller once (idempotent). Main thread. */
    public fun init(context: Context) {
        if (controller != null) return
        val ctx = context.applicationContext
        appContext = ctx
        val staging = stagingDirOf(ctx)
        val store = MediaStoreFileStore(ctx, staging)
        controller = FileTransferController(
            stagingDir = staging,
            store = store,
            onUpdate = { list -> latest = list; listener?.invoke(list) },
        ).also { it.setCapabilityEnabled(capabilityEnabled) }
        // SF-1: no transfer can span a process launch, so every `.part` present is a stale carcass of
        // an interrupted transfer — sweep them off-main before anything can leave plaintext at rest.
        setup.execute { runCatching { PartSweeper.purge(staging) } }
    }

    /** App-cache staging dir (NOT world-readable) — the single source of truth for its location. */
    private fun stagingDirOf(ctx: Context): java.nio.file.Path = File(ctx.cacheDir, "compote-files").toPath()

    /**
     * VM Forget/unpair: purge ALL staged `.part` partials off-main. Resume across a re-pair is
     * impossible, so any retained partial is dead weight — sensitive plaintext that must not survive
     * Forget. No-op before [init].
     */
    public fun purgePartials() {
        val ctx = appContext ?: return
        setup.execute { runCatching { PartSweeper.purge(stagingDirOf(ctx)) } }
    }

    /** VM: adopt the live session sender on connect, or clear it (null) on disconnect/drop/teardown. */
    public fun setSession(send: ((Envelope) -> Unit)?) {
        controller?.setSession(send)
    }

    /** VM: the `files` capability is enabled (toggle on AND storage permission granted). */
    public fun setCapabilityEnabled(enabled: Boolean) {
        capabilityEnabled = enabled
        controller?.setCapabilityEnabled(enabled)
    }

    /** Plugin: an inbound File* frame off the session reader thread → hand to the controller's demux. */
    public fun onInboundFrame(envelope: Envelope) {
        controller?.onInboundFrame(envelope)
    }

    /** True iff a send may start now (files enabled AND a live session). Drives the picker's visibility. */
    public val isActive: Boolean get() = controller?.isActive == true

    /**
     * UI (picker / share target): open [uri], read its display name/size/mime, and offer + stream it to
     * the Mac. The content-resolver read runs off main; a null/unreadable pick or a gated-off state is a
     * silent no-op (the controller returns null).
     */
    public fun sendFile(uri: Uri) {
        val ctx = appContext ?: return
        setup.execute {
            val source = runCatching { contentFileSource(ctx, uri) }.getOrNull() ?: return@execute
            controller?.sendFile(source)
        }
    }

    /**
     * Share target (`ACTION_SEND`): offer + stream an already-resolved [FileSource]. The share activity
     * reads metadata + OPENS the stream while its transient content grant is valid and passes it here,
     * so streaming survives the activity finishing. No-op if gated off (controller returns null).
     */
    public fun sendSource(source: FileSource): String? = controller?.sendFile(source)

    /**
     * Photos reuse (§8.8): stream a resolved photo/video original over the SAME verified engine +
     * session as a file send, but gated by the caller (the [PhotoController]: `photos` + a live
     * session) rather than the `files` toggle. No-op if there is no session. Returns the transfer id.
     */
    public fun sendPhotoOriginal(source: FileSource): String? = controller?.sendResolved(source)

    /** UI: cancel a live transfer (cleans up its temp part + tells the peer). */
    public fun cancel(id: String) {
        controller?.cancel(id)
    }

    /** UI "clear finished". */
    public fun clearTerminal() {
        controller?.clearTerminal()
    }

    /**
     * VM: subscribe to progress snapshots (immediately replays the latest). The VM wraps this to hop to
     * the main thread before touching Compose state. Pass null to unsubscribe.
     */
    public fun setListener(l: ((List<FileTransferInfo>) -> Unit)?) {
        listener = l
        if (l != null) l(latest)
    }

    /** Test/reset hook. */
    internal fun reset() {
        controller?.setSession(null)
        controller = null
        appContext = null
        listener = null
        latest = emptyList()
        capabilityEnabled = false
    }
}

/**
 * [FileStore] over Android scoped storage. Publishes to the user's shared Downloads via `MediaStore`
 * on API 29+ (no legacy `WRITE_EXTERNAL_STORAGE`; the collection resolves display-name collisions and
 * `IS_PENDING` hides the row until the copy finishes). On API 26-28 (no `MediaStore.Downloads`), it
 * writes to the app-scoped external Downloads dir — no permission, never the shared collection.
 * [freeSpace] reports the usable bytes at the staging (cache) location.
 */
public class MediaStoreFileStore(
    private val context: Context,
    private val stagingDir: Path,
) : FileStore {

    override fun publishToDownloads(source: Path, displayName: String, mime: String): String? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) publishViaMediaStore(source, displayName, mime)
        else publishLegacyAppScoped(source, displayName)

    @RequiresApi(Build.VERSION_CODES.Q)
    private fun publishViaMediaStore(source: Path, displayName: String, mime: String): String? {
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, displayName)
            if (mime.isNotEmpty()) put(MediaStore.Downloads.MIME_TYPE, mime)
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: return null
        return try {
            resolver.openOutputStream(uri).use { os ->
                if (os == null) throw java.io.IOException("no output stream")
                Files.copy(source, os) // streamed — never buffers the whole file
            }
            values.clear()
            values.put(MediaStore.Downloads.IS_PENDING, 0)
            resolver.update(uri, values, null, null)
            uri.toString()
        } catch (_: Throwable) {
            runCatching { resolver.delete(uri, null, null) } // leave no half-written pending row
            null
        }
    }

    private fun publishLegacyAppScoped(source: Path, displayName: String): String? {
        val dir = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: File(context.filesDir, "Download")
        if (!dir.exists()) dir.mkdirs()
        val dest = uniqueLegacyFile(dir, displayName)
        return runCatching { Files.copy(source, dest.toPath()); dest.absolutePath }.getOrNull()
    }

    private fun uniqueLegacyFile(dir: File, name: String): File {
        val base = File(dir, name)
        if (!base.exists()) return base
        val dot = name.lastIndexOf('.')
        val stem = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot) else ""
        var i = 1
        while (true) {
            val cand = File(dir, "$stem ($i)$ext")
            if (!cand.exists()) return cand
            i++
        }
    }

    override fun freeSpace(): Long =
        runCatching {
            val f = stagingDir.toFile()
            (if (f.exists()) f else f.parentFile ?: context.cacheDir).usableSpace
        }.getOrDefault(Long.MAX_VALUE)
}

/**
 * Reads an outbound pick's metadata via the [android.content.ContentResolver] and exposes it as a
 * [FileSource]. Display name/size come from [OpenableColumns]; mime from the resolver. A missing size
 * yields -1 (the controller rejects it — an offer needs a real size). Streams are opened lazily so the
 * file is never fully buffered in memory.
 */
public fun contentFileSource(context: Context, uri: Uri): FileSource {
    val resolver = context.contentResolver
    var name = uri.lastPathSegment ?: "file"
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
    val mimeType = resolver.getType(uri) ?: ""
    return object : FileSource {
        override val displayName: String = name
        override val mime: String = mimeType
        override val size: Long = sz
        override fun openStream() =
            resolver.openInputStream(uri) ?: throw java.io.IOException("cannot open $uri")
    }
}
