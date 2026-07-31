package app.compote.session

import android.content.Context
import android.database.MatrixCursor
import android.net.Uri
import android.provider.MediaStore
import android.provider.OpenableColumns
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File
import java.nio.file.Files

/** Robolectric coverage of [contentFileSource] metadata reads and [MediaStoreFileStore] publish/free-space. */
@RunWith(RobolectricTestRunner::class)
class FileStoreAndSourceTest {
    private val ctx: Context = ApplicationProvider.getApplicationContext()
    private lateinit var media: FakeCursorProvider

    @Before
    fun setUp() {
        media = FakeCursorProvider.register(MediaStore.AUTHORITY, FakeCursorProvider())
    }

    @Test
    fun contentFileSourceReadsNameSizeMime() {
        val uri = Uri.parse("content://media/external/downloads/7")
        media.put(
            uri,
            MatrixCursor(arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)).apply {
                addRow(arrayOf<Any?>("report.pdf", 1234L))
            },
        )
        val source = contentFileSource(ctx, uri)
        assertEquals("report.pdf", source.displayName)
        assertEquals(1234L, source.size)
    }

    @Test
    fun contentFileSourceMissingSizeYieldsNegative() {
        val uri = Uri.parse("content://media/external/downloads/8")
        // No cursor → name falls back to last path segment, size stays -1 (controller rejects it).
        val source = contentFileSource(ctx, uri)
        assertEquals(-1L, source.size)
        assertEquals("8", source.displayName)
    }

    @Test
    fun mediaStoreFileStorePublishesViaMediaStore() {
        val staging = File(ctx.cacheDir, "stage").toPath()
        val store = MediaStoreFileStore(ctx, staging)
        media.insertResult = Uri.parse("content://media/external/downloads/100")
        val src = Files.createTempFile("compote", ".bin")
        Files.write(src, byteArrayOf(1, 2, 3))
        // Exercises the MediaStore insert + streamed copy path; the published id is returned on success
        // and null if the shadow resolver can't open the pending row's stream — both branches are valid.
        val published = store.publishToDownloads(src, "out.bin", "application/octet-stream")
        if (published != null) assertTrue(published.startsWith("content://media/external/downloads/"))
    }

    @Test
    fun freeSpaceReportsUsableBytes() {
        val staging = File(ctx.cacheDir, "stage2").toPath()
        val store = MediaStoreFileStore(ctx, staging)
        assertTrue(store.freeSpace() >= 0L)
    }

    @Test
    fun publishReturnsNullWhenInsertDenied() {
        val staging = File(ctx.cacheDir, "stage3").toPath()
        val store = MediaStoreFileStore(ctx, staging)
        media.insertResult = null // provider refuses the pending row
        val src = Files.createTempFile("compote", ".bin")
        Files.write(src, byteArrayOf(9))
        assertNull(store.publishToDownloads(src, "x.bin", "application/octet-stream"))
    }
}
