package app.compote.session

import android.provider.MediaStore
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The photo-enumeration scope predicate ([mediaTypeSelection]) must reflect the ACTUALLY-granted media
 * types: images are always in scope; video is queried ONLY when READ_MEDIA_VIDEO is held. An images-only
 * grant (e.g. Android 14 READ_MEDIA_VISUAL_USER_SELECTED, or images-only) must never emit the video
 * MEDIA_TYPE into the query — so a partial grant enumerates exactly what is permitted, never beyond scope.
 * Pure/JVM (MediaStore MEDIA_TYPE_* are inlined compile-time constants) so this needs no device.
 */
class MediaTypeSelectionTest {

    private val col = MediaStore.Files.FileColumns.MEDIA_TYPE
    private val imageType = MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE
    private val videoType = MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO

    @Test
    fun bothGrantedEnumeratesImagesAndVideo() {
        val where = mediaTypeSelection(includeVideo = true)
        assertTrue("images must always be in scope", where.contains("$col=$imageType"))
        assertTrue("video must be in scope when READ_MEDIA_VIDEO is held", where.contains("$col=$videoType"))
    }

    @Test
    fun imagesOnlyGrantNeverQueriesVideo() {
        val where = mediaTypeSelection(includeVideo = false)
        assertTrue("images must always be in scope", where.contains("$col=$imageType"))
        assertFalse(
            "an images-only grant must NEVER query the video media type (never beyond scope)",
            where.contains("$col=$videoType"),
        )
    }
}
