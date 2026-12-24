package app.compote

import android.content.Context
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import app.compote.session.FileSource
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.atomic.AtomicBoolean

/**
 * P2-4: the share target opens each URI's [InputStream] eagerly (while the content grant is valid), so
 * a source the bridge DECLINES (returns null — gated off / unknown size) must have its stream CLOSED,
 * never leaked. [ShareReceiverActivity.sendAll] is the Android-free seam that owns that close, so the
 * fix is unit-tested here without standing up the activity or a real ContentResolver.
 */
@RunWith(RobolectricTestRunner::class)
class ShareReceiverActivityTest {

    /** An [InputStream] that flips a flag when closed, wrapped by an [ShareReceiverActivity.EagerFileSource]. */
    private fun source(name: String, closed: AtomicBoolean): ShareReceiverActivity.EagerFileSource {
        val stream: InputStream = object : ByteArrayInputStream(ByteArray(4)) {
            override fun close() { closed.set(true); super.close() }
        }
        return ShareReceiverActivity.EagerFileSource(name, "application/octet-stream", 4, stream)
    }

    @Test
    fun nullSendPathClosesTheOpenedStream() {
        val closed = AtomicBoolean(false)
        val uri = Uri.parse("content://x/1")
        val count = ShareReceiverActivity.sendAll(
            uris = listOf(uri),
            open = { source("a.bin", closed) },
            send = { null }, // bridge declines (gated off) → the opened stream must be closed
        )
        assertEquals("nothing was handed off", 0, count)
        assertTrue("the leaked-on-null-path stream must be closed", closed.get())
    }

    @Test
    fun handedOffSourceIsNotClosedByTheShareActivity() {
        val closed = AtomicBoolean(false)
        val count = ShareReceiverActivity.sendAll(
            uris = listOf(Uri.parse("content://x/2")),
            open = { source("b.bin", closed) },
            send = { "transfer-1" }, // handed off → the streamer owns the stream, we must NOT close it
        )
        assertEquals(1, count)
        assertFalse("a handed-off stream must be left for the streamer to consume", closed.get())
    }

    @Test
    fun aSourceThatFailsToOpenIsSkippedWithoutAffectingOthers() {
        val closedB = AtomicBoolean(false)
        val count = ShareReceiverActivity.sendAll(
            uris = listOf(Uri.parse("content://x/3"), Uri.parse("content://x/4")),
            open = { uri -> if (uri.toString().endsWith("3")) throw java.io.IOException("boom") else source("d.bin", closedB) },
            send = { "ok" },
        )
        assertEquals("only the openable URI is handed off", 1, count)
    }

    @Test
    fun eagerSourceHandsTheStreamOutExactlyOnceAndCloseIsInertAfterHandoff() {
        val closed = AtomicBoolean(false)
        val src = source("e.bin", closed)
        val handed = src.openStream()
        assertEquals(4, handed.available())
        // close() after hand-off is a no-op — the streamer owns the descriptor now.
        src.close()
        assertFalse("close must not touch a handed-off stream", closed.get())
    }

    /**
     * Android kills a `Theme.NoDisplay` activity that is still running after onResume with an
     * IllegalStateException, and this one stays up while it opens the shared files.
     */
    @Test
    fun shareActivityDoesNotUseTheNoDisplayTheme() {
        val manifest = File("src/main/AndroidManifest.xml").readText()
        val activity = manifest.substringAfter("android:name=\".ShareReceiverActivity\"").substringBefore(">")
        assertTrue(activity.contains("android:theme="))
        assertFalse(activity.contains("Theme.NoDisplay"))
    }

    /** A `file://` URI would be opened with OUR access, so another app could name our private files. */
    @Test
    fun onlyContentUrisAreOpened() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val secret = File(context.filesDir, "secret").apply { writeText("private") }
        assertThrows(IOException::class.java) {
            ShareReceiverActivity.eagerSource(context.contentResolver, Uri.fromFile(secret)).close()
        }
    }
}
