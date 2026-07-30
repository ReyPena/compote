package app.compote.session

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Pure model coverage: paging-limit clamp, opaque cursor round-trip, row->PhotoItem mapping, and the
 *  memory-bounding thumbnail downscale math (all Android-free). */
class PhotoModelTest {

    @Test
    fun clampsPageLimit() {
        assertEquals(PHOTO_PAGE_DEFAULT, clampPhotoLimit(0))
        assertEquals(PHOTO_PAGE_DEFAULT, clampPhotoLimit(-5))
        assertEquals(PHOTO_PAGE_MAX, clampPhotoLimit(PHOTO_PAGE_MAX + 1000))
        assertEquals(25, clampPhotoLimit(25))
    }

    @Test
    fun cursorRoundTrips() {
        val c = PhotoCursor(1_700_000_000_000L, "content://media/external/images/media/42")
        val decoded = decodePhotoCursor(encodePhotoCursor(c))
        assertEquals(c, decoded)
    }

    @Test
    fun cursorDecodeIsNullForEmptyOrGarbage() {
        assertNull(decodePhotoCursor(""))
        assertNull(decodePhotoCursor("!!!not-base64!!!"))
        assertNull(decodePhotoCursor("bm8tbmV3bGluZQ")) // base64 of "no-newline"
    }

    @Test
    fun nextCursorEmptyWhenPageUnderfilled() {
        val rows = listOf(row("a", 30), row("b", 20))
        assertEquals("", nextPhotoCursor(rows, limit = 5)) // fewer than limit => end of library
        assertEquals("", nextPhotoCursor(emptyList(), limit = 5))
        // Full page => cursor of the last row.
        val full = nextPhotoCursor(rows, limit = 2)
        assertEquals(PhotoCursor(20, "b"), decodePhotoCursor(full))
    }

    @Test
    fun mapsRowToPhotoItem() {
        val item = photoItemOf(
            PhotoRow("id1", "IMG.jpg", 123L, 999L, "image/jpeg", 4000, 3000, isVideo = false, durationMs = 0),
        )
        assertEquals("id1", item.id)
        assertEquals("IMG.jpg", item.name)
        assertEquals(123L, item.takenAtMs)
        assertEquals(999L, item.size)
        assertEquals("image/jpeg", item.mime)
        assertEquals(4000, item.width)
        assertEquals(3000, item.height)
        assertEquals(false, item.isVideo)
        val vid = photoItemOf(PhotoRow("v", "clip.mp4", 1L, 2L, "video/mp4", 1920, 1080, isVideo = true, durationMs = 5000))
        assertTrue(vid.isVideo)
        assertEquals(5000L, vid.durationMs)
    }

    @Test
    fun thumbnailSampleSizeBoundsMemory() {
        // 4000x3000, target 256 long edge: 4000/8 = 500 >= 256, 4000/16 = 250 < 256 => sample 8.
        assertEquals(8, thumbnailSampleSize(4000, 3000, 256))
        assertEquals(1, thumbnailSampleSize(200, 100, 256)) // already small
        assertEquals(1, thumbnailSampleSize(0, 0, 256)) // degenerate
    }

    @Test
    fun thumbnailTargetSizePreservesAspectAndNeverUpscales() {
        assertEquals(256 to 192, thumbnailTargetSize(4000, 3000, 256))
        assertEquals(128 to 256, thumbnailTargetSize(1000, 2000, 256))
        assertEquals(100 to 80, thumbnailTargetSize(100, 80, 256)) // smaller than budget => unchanged
    }

    private fun row(id: String, takenAtMs: Long) =
        PhotoRow(id, "n", takenAtMs, 0, "image/jpeg", 0, 0, false, 0)
}
