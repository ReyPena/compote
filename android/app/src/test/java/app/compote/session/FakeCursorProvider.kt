package app.compote.session

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import org.robolectric.shadows.ShadowContentResolver
import java.io.File

/**
 * A tiny in-test [ContentProvider] that serves preset [Cursor]s (typically [android.database.MatrixCursor])
 * per query URI, so the app's `ContentResolver`-backed readers (contacts / MediaStore / SMS) can be
 * exercised off-device. The real providers apply SQL selection/sort; here the test supplies exactly the
 * rows a query should see (the readers still run their full mapping + cursor code over them). Registering
 * a cursor for `null` makes it the fallback for any unmatched URI (e.g. the per-contact detail URIs).
 */
class FakeCursorProvider : ContentProvider() {
    private val byUri = HashMap<String, () -> Cursor?>()
    private var fallback: (() -> Cursor?)? = null

    /** [insert] returns this when non-null, so publish/mirror paths can assert a written row. */
    var insertResult: Uri? = null
    var updateResult: Int = 1
    var deleteResult: Int = 1

    /** Number of [query] calls served — lets a test assert a reader doesn't re-scan the provider. */
    var queryCount: Int = 0
        private set

    /** The sort of the latest [query]; the real provider would apply it, this fake only records it. */
    var lastSortOrder: String? = null
        private set

    fun put(uri: Uri, cursor: Cursor) = apply { byUri[uri.toString()] = { cursor } }

    /** Register a FRESH cursor per query (needed when a reader re-queries the same URI, e.g. SMS unread). */
    fun putFactory(uri: Uri, factory: () -> Cursor) = apply { byUri[uri.toString()] = factory }
    fun putFallback(cursor: Cursor?) = apply { fallback = { cursor } }

    override fun onCreate(): Boolean = true

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? {
        queryCount++
        lastSortOrder = sortOrder
        return (byUri[uri.toString()] ?: fallback)?.invoke()
    }

    override fun getType(uri: Uri): String? = "application/octet-stream"

    /** Backs `resolver.openOutputStream`/`openInputStream` with a throwaway temp file so publish paths run. */
    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        val f = File.createTempFile("fake-provider", ".bin")
        f.deleteOnExit()
        return ParcelFileDescriptor.open(
            f,
            ParcelFileDescriptor.MODE_READ_WRITE or ParcelFileDescriptor.MODE_CREATE,
        )
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = insertResult
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int = updateResult
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = deleteResult

    companion object {
        /** Register [provider] as THE provider for [authority] on the shadow resolver. */
        fun register(authority: String, provider: FakeCursorProvider): FakeCursorProvider {
            provider.onCreate()
            ShadowContentResolver.registerProviderInternal(authority, provider)
            return provider
        }
    }
}
