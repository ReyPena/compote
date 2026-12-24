package app.compote.session

import android.content.ContentUris
import android.content.Context
import android.database.MatrixCursor
import android.provider.ContactsContract
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * Robolectric coverage of the `ContactsContract` reader ([ContactsContractSource]) — the Android piece
 * behind the (already-unit-tested) [ContactsController]. Feeds cursors through a shadow
 * [android.content.ContentResolver] and asserts the row mapping, field aggregation, search post-filter,
 * detail, and the empty/absent-cursor error paths.
 */
@RunWith(RobolectricTestRunner::class)
class ContactsContractSourceTest {
    private val ctx: Context = ApplicationProvider.getApplicationContext()
    private val source = ContactsContractSource(ctx)

    private val contactsUri = ContactsContract.Contacts.CONTENT_URI
    private val dataUri = ContactsContract.Data.CONTENT_URI
    private lateinit var provider: FakeCursorProvider

    @Before
    fun setUp() {
        provider = FakeCursorProvider.register(ContactsContract.AUTHORITY, FakeCursorProvider())
    }

    private fun contactsCursor(vararg rows: Pair<Long, String>): MatrixCursor {
        val c = MatrixCursor(
            arrayOf(ContactsContract.Contacts._ID, ContactsContract.Contacts.DISPLAY_NAME_PRIMARY),
        )
        rows.forEach { (id, name) -> c.addRow(arrayOf<Any?>(id, name)) }
        return c
    }

    private fun dataCursor(vararg entries: Array<Any?>): MatrixCursor {
        val c = MatrixCursor(
            arrayOf(
                ContactsContract.Data.CONTACT_ID,
                ContactsContract.Data.MIMETYPE,
                ContactsContract.Data.DATA1,
                ContactsContract.Data.DATA2,
                ContactsContract.Data.DATA3,
            ),
        )
        entries.forEach { c.addRow(it) }
        return c
    }

    private fun setContacts(c: MatrixCursor) { provider.put(contactsUri, c) }
    private fun setData(c: MatrixCursor) { provider.put(dataUri, c) }

    @Test
    fun plainPageMapsNamesAndAggregatesFields() {
        setContacts(contactsCursor(1L to "Alice", 2L to "Bob"))
        setData(
            dataCursor(
                arrayOf<Any?>(1L, android.provider.ContactsContract.CommonDataKinds.Phone.CONTENT_ITEM_TYPE, "555-1", 2, null),
                arrayOf<Any?>(1L, android.provider.ContactsContract.CommonDataKinds.Email.CONTENT_ITEM_TYPE, "a@x.com", null, "work"),
                arrayOf<Any?>(1L, android.provider.ContactsContract.CommonDataKinds.Organization.CONTENT_ITEM_TYPE, "Acme", null, null),
            ),
        )
        val page = source.page(ContactQuery(limit = 100, query = "", after = null))
        assertEquals(2, page.size)
        val alice = page.first { it.displayName == "Alice" }
        assertEquals("555-1", alice.phones.single().value)
        assertEquals("a@x.com", alice.emails.single().value)
        assertEquals("Acme", alice.org)
        // LIST rows carry no avatar.
        assertNull(alice.avatarJpeg)
    }

    @Test
    fun plainPageEmptyWhenNoContacts() {
        setContacts(contactsCursor())
        assertTrue(source.page(ContactQuery(100, "", null)).isEmpty())
    }

    @Test
    fun searchPostFiltersAcrossFields() {
        setContacts(contactsCursor(1L to "Alice", 2L to "Bob"))
        setData(
            dataCursor(
                arrayOf<Any?>(2L, android.provider.ContactsContract.CommonDataKinds.Organization.CONTENT_ITEM_TYPE, "Umbrella Corp", null, null),
            ),
        )
        // "umbrella" only matches Bob's org — proves the search reads aggregated fields, not just names.
        val hits = source.page(ContactQuery(limit = 100, query = "umbrella", after = null))
        assertEquals(1, hits.size)
        assertEquals("Bob", hits.single().displayName)
    }

    @Test
    fun searchEmptyWhenNoContacts() {
        setContacts(contactsCursor())
        assertTrue(source.page(ContactQuery(100, "zzz", null)).isEmpty())
    }

    /**
     * P2-7/P2-8: a burst of page/search requests (per-keystroke search, paging) must NOT re-scan the
     * whole provider each time — a per-session snapshot serves them off one warm-up scan (Contacts +
     * Data = 2 queries). Search semantics are preserved (the snapshot feeds the exact `pageContactRows`
     * filter), so the org match still lands.
     */
    @Test
    fun repeatedPagesAndSearchesScanTheProviderOnce() {
        setContacts(contactsCursor(1L to "Alice", 2L to "Bob"))
        setData(
            dataCursor(
                arrayOf<Any?>(2L, android.provider.ContactsContract.CommonDataKinds.Organization.CONTENT_ITEM_TYPE, "Umbrella Corp", null, null),
            ),
        )
        val before = provider.queryCount
        source.page(ContactQuery(100, "", null)) // plain page
        source.page(ContactQuery(100, "u", null)) // keystroke
        val hits = source.page(ContactQuery(100, "umbrella", null)) // keystroke
        // One warm-up scan only: Contacts + Data (2), not 2-per-request.
        assertEquals(2, provider.queryCount - before)
        // Org search still matches Bob (semantics preserved through the snapshot).
        assertEquals("Bob", hits.single().displayName)
    }

    @Test
    fun detailReturnsNullForNonNumericId() {
        assertNull(source.detail("not-a-number"))
    }

    @Test
    fun detailReturnsNullWhenContactMissing() {
        val perContact = ContentUris.withAppendedId(contactsUri, 9L)
        provider.put(perContact, MatrixCursor(arrayOf(ContactsContract.Contacts.DISPLAY_NAME_PRIMARY)))
        assertNull(source.detail("9"))
    }

    @Test
    fun detailMapsNameAndFields() {
        val id = 5L
        val perContact = ContentUris.withAppendedId(contactsUri, id)
        val nameCursor = MatrixCursor(arrayOf(ContactsContract.Contacts.DISPLAY_NAME_PRIMARY)).apply {
            addRow(arrayOf<Any?>("Carol"))
        }
        provider.put(perContact, nameCursor)
        setData(
            dataCursor(
                arrayOf<Any?>(id, android.provider.ContactsContract.CommonDataKinds.Phone.CONTENT_ITEM_TYPE, "555-9", 2, null),
            ),
        )
        val row = source.detail("5")
        assertEquals("Carol", row?.displayName)
        assertEquals("555-9", row?.phones?.single()?.value)
    }

    @Test
    fun contactsLeaveMemoryWhenTheCapabilityOrSessionEnds() {
        for (end in listOf<(ContactsController) -> Unit>({ it.setCapabilityEnabled(false) }, { it.setSession(null) })) {
            setContacts(contactsCursor(1L to "Alice"))
            setData(dataCursor())
            val controller = ContactsController(source, executor = { it.run() })
            controller.setCapabilityEnabled(true)
            controller.setSession { }
            source.page(ContactQuery(limit = 10, query = "", after = null))
            val scans = provider.queryCount

            end(controller)

            setContacts(contactsCursor(1L to "Alice"))
            setData(dataCursor())
            source.page(ContactQuery(limit = 10, query = "", after = null))
            assertTrue("a page after the end must scan again, not serve a kept copy", provider.queryCount > scans)
        }
    }
}
