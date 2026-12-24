package app.compote.session

import android.content.Context
import android.database.DatabaseUtils
import android.database.MatrixCursor
import android.database.sqlite.SQLiteDatabase
import android.provider.ContactsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * Robolectric coverage of the MediaStore reader ([MediaStorePhotoSource]) — the Android piece behind the
 * (already-unit-tested) [PhotoController]. Feeds a files cursor through a fake `media` provider and
 * asserts row mapping (image vs video, taken-at fallback), the video-scope gate, and the thumbnail /
 * original null paths. Also covers the pure [mediaTypeSelection] scoping helper.
 */
@RunWith(RobolectricTestRunner::class)
class MediaStorePhotoSourceTest {
    private val ctx: Context = ApplicationProvider.getApplicationContext()
    private val filesUri = MediaStore.Files.getContentUri("external")
    private lateinit var provider: FakeCursorProvider

    @Before
    fun setUp() {
        provider = FakeCursorProvider.register(MediaStore.AUTHORITY, FakeCursorProvider())
    }

    private fun filesCursor(vararg rows: Array<Any?>): MatrixCursor {
        val c = MatrixCursor(
            arrayOf(
                MediaStore.Files.FileColumns._ID,
                MediaStore.Files.FileColumns.DISPLAY_NAME,
                MediaStore.Files.FileColumns.DATE_TAKEN,
                MediaStore.Files.FileColumns.DATE_ADDED,
                MediaStore.Files.FileColumns.SIZE,
                MediaStore.Files.FileColumns.MIME_TYPE,
                MediaStore.Files.FileColumns.WIDTH,
                MediaStore.Files.FileColumns.HEIGHT,
                MediaStore.Files.FileColumns.DURATION,
                MediaStore.Files.FileColumns.MEDIA_TYPE,
            ),
        )
        rows.forEach { c.addRow(it) }
        return c
    }

    @Test
    fun pageMapsImageAndVideoRows() {
        provider.put(
            filesUri,
            filesCursor(
                arrayOf<Any?>(1L, "a.jpg", 1000L, 5L, 2048L, "image/jpeg", 100, 200, 0L, MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE),
                arrayOf<Any?>(2L, "b.mp4", 0L, 7L, 4096L, "video/mp4", 640, 480, 3000L, MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO),
            ),
        )
        val src = MediaStorePhotoSource(ctx, videoGranted = { true })
        val page = src.page(PhotoQuery(limit = 60, beforeMs = 0L, after = null))
        assertEquals(2, page.size)
        val img = page.first { !it.isVideo }
        assertEquals("a.jpg", img.name)
        assertEquals(1000L, img.takenAtMs)
        val vid = page.first { it.isVideo }
        assertTrue(vid.isVideo)
        // DATE_TAKEN 0 falls back to DATE_ADDED*1000.
        assertEquals(7_000L, vid.takenAtMs)
        assertEquals(3000L, vid.durationMs)
    }

    @Test
    fun pageHonorsLimit() {
        provider.put(
            filesUri,
            filesCursor(
                arrayOf<Any?>(1L, "a.jpg", 1000L, 5L, 1L, "image/jpeg", 1, 1, 0L, MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE),
                arrayOf<Any?>(2L, "b.jpg", 2000L, 5L, 1L, "image/jpeg", 1, 1, 0L, MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE),
            ),
        )
        val src = MediaStorePhotoSource(ctx, videoGranted = { false })
        assertEquals(1, src.page(PhotoQuery(limit = 1, beforeMs = 0L, after = null)).size)
    }

    @Test
    fun pageWithBeforeAndAfterCursorRuns() {
        provider.put(filesUri, filesCursor())
        val src = MediaStorePhotoSource(ctx, videoGranted = { true })
        // Exercises the beforeMs + after-cursor selection-building branches (empty result is fine).
        val out = src.page(PhotoQuery(limit = 60, beforeMs = 5_000L, after = PhotoCursor(4_000L, "content://media/external/images/media/9")))
        assertTrue(out.isEmpty())
    }

    @Test
    fun thumbnailReturnsNullWhenUnavailable() {
        val src = MediaStorePhotoSource(ctx, videoGranted = { true })
        assertNull(src.thumbnail("content://media/external/images/media/1", 96, 16_384))
    }

    @Test
    fun originalReturnsNullWithoutReadableSize() {
        val src = MediaStorePhotoSource(ctx, videoGranted = { true })
        // No cursor registered for the item URI → size stays -1 → not offerable.
        assertNull(src.original("content://media/external/images/media/42"))
    }

    @Test
    fun mediaTypeSelectionScopesToGrantedTypes() {
        val col = MediaStore.Files.FileColumns.MEDIA_TYPE
        assertTrue(mediaTypeSelection(includeVideo = true).contains("$col=${MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO}"))
        assertFalse(mediaTypeSelection(includeVideo = false).contains("$col=${MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO}"))
    }

    /** The id comes back from the Mac, so it must not open anything but a photo or video. */
    @Test
    fun onlyMediaItemIdsAreServed() {
        val row = { MatrixCursor(arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)).apply { addRow(arrayOf<Any?>("x", 10L)) } }
        val contacts = FakeCursorProvider.register(ContactsContract.AUTHORITY, FakeCursorProvider())
        contacts.putFallback(row())
        provider.putFallback(row())
        val src = MediaStorePhotoSource(ctx, videoGranted = { true })

        for (id in listOf(
            "content://com.android.contacts/contacts/as_vcard/1",
            "content://media/external/file/7",
            "content://media/external/images/media/7/../../file/7",
            "content://media/external/images/media/7?x=1",
            "file:///data/data/app.compote/files/identity",
            "7",
        )) assertNull(id, src.original(id))
        assertEquals("a foreign provider must not even be asked", 0, contacts.queryCount)
        assertEquals("x", src.original("content://media/external/images/media/7")!!.displayName)
        assertEquals("x", src.original("content://media/external/video/media/7")!!.displayName)
    }

    /** Rows report "taken 0" as the add time, so the sort must too or pages repeat and skip items. */
    @Test
    fun sortTreatsAZeroCaptureTimeAsUnknown() {
        provider.put(filesUri, filesCursor())
        MediaStorePhotoSource(ctx, videoGranted = { true }).page(PhotoQuery(limit = 60, beforeMs = 0L, after = null))
        val key = provider.lastSortOrder!!.substringBefore(" DESC")
        SQLiteDatabase.create(null).use { db ->
            val sql = "SELECT $key FROM (SELECT 0 AS datetaken, 7 AS date_added)"
            assertEquals(7_000L, DatabaseUtils.longForQuery(db, sql, null))
        }
    }
}
