package app.compote

import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.widget.Toast
import androidx.activity.ComponentActivity
import app.compote.session.FileSource
import app.compote.session.FileTransferBridge
import java.io.Closeable
import java.io.IOException
import java.io.InputStream

/**
 * The `ACTION_SEND` / `ACTION_SEND_MULTIPLE` share target (manifest intent-filter). Another app shares
 * one or more content URIs to Compote → we offer + stream each to the paired Mac over the live session.
 *
 * The transient read grant on an `ACTION_SEND` URI lasts only while this activity's task is alive, but
 * streaming runs on a background worker that outlives us. So we read each URI's metadata AND OPEN its
 * stream HERE (grant valid), then hand the already-open [FileSource] to the [FileTransferBridge] — the
 * open descriptor keeps working after we finish. No live session (files enabled + connected) → we tell
 * the user to connect first. This UI-less activity always brings [MainActivity] forward so progress is
 * visible, then finishes.
 */
class ShareReceiverActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        FileTransferBridge.init(applicationContext)

        val uris = extractUris(intent)
        when {
            uris.isEmpty() -> bringForwardAndFinish()
            !FileTransferBridge.isActive -> {
                toast("Open Compote and connect to your Mac, then share again.")
                bringForwardAndFinish()
            }
            else -> {
                // P2-4: the transient content grant is valid until this activity's task finishes, so run
                // the query + stream-open on a background thread (NOT main) while we stay alive, then
                // finish once every URI is handed off (or its stream closed). No main-thread content I/O.
                val resolver = contentResolver
                Thread {
                    val count = sendAll(uris, { uri -> eagerSource(resolver, uri) }, FileTransferBridge::sendSource)
                    runOnUiThread {
                        toast(
                            if (count > 0) "Sending $count file${if (count == 1) "" else "s"} to your Mac"
                            else "Couldn't read the shared file",
                        )
                        bringForwardAndFinish()
                    }
                }.apply { name = "share-open"; isDaemon = true }.start()
            }
        }
    }

    /** Bring the app forward so the Connected screen's transfer progress is visible, then finish. */
    private fun bringForwardAndFinish() {
        runCatching {
            startActivity(
                Intent(this, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT),
            )
        }
        finish()
    }

    private fun toast(msg: String) = Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()

    /** Collects the shared URI(s) from a single or multiple ACTION_SEND intent. */
    private fun extractUris(intent: Intent): List<Uri> = when (intent.action) {
        Intent.ACTION_SEND -> listOfNotNull(parcelable(intent, Intent.EXTRA_STREAM))
        Intent.ACTION_SEND_MULTIPLE -> parcelableList(intent, Intent.EXTRA_STREAM)
        else -> emptyList()
    }

    @Suppress("DEPRECATION")
    private fun parcelable(intent: Intent, key: String): Uri? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) intent.getParcelableExtra(key, Uri::class.java)
        else intent.getParcelableExtra(key)

    @Suppress("DEPRECATION")
    private fun parcelableList(intent: Intent, key: String): List<Uri> =
        (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) intent.getParcelableArrayListExtra(key, Uri::class.java)
        else intent.getParcelableArrayListExtra(key)) ?: emptyList()

    companion object {
        /**
         * Offer each opened source to the bridge. P2-4: if [send] declines a source (returns null —
         * gated off / unknown size), the already-open stream would leak, so CLOSE it. On success the
         * background streamer consumes + closes it. A source that failed to open is simply skipped.
         * Android-free so the leak-on-null-path fix is unit-testable without an activity. Returns the
         * count actually handed off.
         */
        internal fun sendAll(
            uris: List<Uri>,
            open: (Uri) -> EagerFileSource?,
            send: (FileSource) -> String?,
        ): Int {
            var count = 0
            for (uri in uris) {
                val source = runCatching { open(uri) }.getOrNull() ?: continue
                val handedOff = runCatching { send(source) }.getOrNull() != null
                if (handedOff) count++ else source.close() // never leak the open descriptor
            }
            return count
        }

        /**
         * Reads name/size/mime and OPENS the input stream NOW (while the content grant is valid). The
         * returned [EagerFileSource] hands back that single open stream, so the background streamer works
         * after this activity finishes and the grant is gone; [EagerFileSource.close] closes the stream
         * if it was never handed off (the null-send path).
         *
         * Only `content://` is accepted: a `file://` URI is opened with this app's own access, so the
         * sharing app could name one of our private files.
         */
        internal fun eagerSource(resolver: ContentResolver, uri: Uri): EagerFileSource {
            if (uri.scheme != ContentResolver.SCHEME_CONTENT) throw IOException("not a content URI")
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
            val stream: InputStream = resolver.openInputStream(uri) ?: throw IOException("cannot open $uri")
            return EagerFileSource(name, mimeType, sz, stream)
        }
    }

    /**
     * A [FileSource] over a single already-open [stream]. [openStream] hands the stream out exactly once;
     * [close] closes it only if it was NEVER handed off — so the null-send path frees the descriptor
     * while a handed-off stream is left for the streamer to consume + close.
     */
    internal class EagerFileSource(
        override val displayName: String,
        override val mime: String,
        override val size: Long,
        private val stream: InputStream,
    ) : FileSource, Closeable {
        private var handed = false

        override fun openStream(): InputStream =
            synchronized(this) {
                check(!handed) { "stream already consumed" }
                handed = true
                stream
            }

        override fun close() {
            synchronized(this) {
                if (!handed) runCatching { stream.close() }
            }
        }
    }
}
