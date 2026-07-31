package app.compote.session

import android.content.Context
import android.database.MatrixCursor
import android.net.Uri
import android.provider.Telephony
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * Robolectric coverage of the SMS-provider reader ([ContentSmsStore], `src/full` ONLY) — the Android
 * piece behind the (already-unit-tested) [SmsController]. Feeds cursors through a fake `sms` provider and
 * asserts conversation de-duplication, thread mapping (inbound vs sent status), and the mirror-sent
 * insert path (success + the typical companion-app write-denied null).
 */
@RunWith(RobolectricTestRunner::class)
class ContentSmsStoreTest {
    private val ctx: Context = ApplicationProvider.getApplicationContext()
    private val smsUri = Telephony.Sms.CONTENT_URI
    private lateinit var provider: FakeCursorProvider
    private val store by lazy { ContentSmsStore(ctx) }

    @Before
    fun setUp() {
        provider = FakeCursorProvider.register("sms", FakeCursorProvider())
    }

    private fun convCursor(vararg rows: Array<Any?>): MatrixCursor {
        val c = MatrixCursor(
            arrayOf(Telephony.Sms.THREAD_ID, Telephony.Sms.ADDRESS, Telephony.Sms.BODY, Telephony.Sms.DATE, Telephony.Sms.READ),
        )
        rows.forEach { c.addRow(it) }
        return c
    }

    private fun threadCursor(vararg rows: Array<Any?>): MatrixCursor {
        val c = MatrixCursor(
            arrayOf(Telephony.Sms._ID, Telephony.Sms.THREAD_ID, Telephony.Sms.ADDRESS, Telephony.Sms.BODY, Telephony.Sms.DATE, Telephony.Sms.TYPE),
        )
        rows.forEach { c.addRow(it) }
        return c
    }

    @Test
    fun conversationsDeduplicatesByThreadKeepingLatest() {
        provider.putFactory(smsUri) {
            convCursor(
                arrayOf<Any?>(10L, "+1555", "latest in 10", 5000L, 1),
                arrayOf<Any?>(10L, "+1555", "older in 10", 4000L, 0),
                arrayOf<Any?>(20L, "+1777", "only in 20", 3000L, 0),
            )
        }
        val rows = store.conversations(SmsPageQuery(limit = 100, after = null))
        assertEquals(2, rows.size)
        val t10 = rows.first { it.threadId == "10" }
        assertEquals("latest in 10", t10.snippet)
        assertEquals(5000L, t10.dateMs)
    }

    @Test
    fun conversationsEmptyWhenNoRows() {
        provider.putFactory(smsUri) { convCursor() }
        assertTrue(store.conversations(SmsPageQuery(100, null)).isEmpty())
    }

    @Test
    fun threadMapsInboundAndSentStatus() {
        provider.putFactory(smsUri) {
            threadCursor(
                arrayOf<Any?>(1L, 10L, "+1555", "hi", 5000L, Telephony.Sms.MESSAGE_TYPE_INBOX),
                arrayOf<Any?>(2L, 10L, "+1555", "reply", 6000L, Telephony.Sms.MESSAGE_TYPE_SENT),
                arrayOf<Any?>(3L, 10L, "+1555", "failed", 6100L, Telephony.Sms.MESSAGE_TYPE_FAILED),
            )
        }
        val rows = store.thread("10", SmsPageQuery(limit = 100, after = null))
        assertEquals(3, rows.size)
        assertTrue(rows.first { it.id == "1" }.inbound)
        assertEquals(SMS_STATUS_RECEIVED, rows.first { it.id == "1" }.status)
        assertEquals(SMS_STATUS_SENT, rows.first { it.id == "2" }.status)
        assertEquals(SMS_STATUS_FAILED, rows.first { it.id == "3" }.status)
    }

    @Test
    fun threadWithAfterCursorBuildsPagedQuery() {
        provider.putFactory(smsUri) { threadCursor() }
        // Exercises the after-cursor selection branch; empty result is acceptable.
        assertTrue(store.thread("10", SmsPageQuery(limit = 50, after = SmsCursor(5000L, "2"))).isEmpty())
    }

    @Test
    fun mirrorSentReturnsInsertedIdOnSuccess() {
        provider.insertResult = Uri.parse("content://sms/sent/99")
        assertEquals("99", store.mirrorSent(threadId = "10", address = "+1555", body = "hey", dateMs = 7000L))
    }

    @Test
    fun mirrorSentReturnsNullWhenWriteDenied() {
        provider.insertResult = null // companion apps typically can't write the provider
        assertNull(store.mirrorSent(threadId = "", address = "+1555", body = "hey", dateMs = 7000L))
    }
}
