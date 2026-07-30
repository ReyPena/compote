package app.compote.session

import app.compote.protocol.gen.Envelope
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure-model checks for the SMS wire mapping / paging / cursor helpers (no Android, no session): a
 * clamp bounds the page size; a cursor round-trips and rejects garbage; `next_cursor` is empty at the
 * end of data; and the Sms* body-case set matches the owned Envelope fields (38-44).
 */
class SmsModelTest {

    @Test fun clampBoundsThePageSize() {
        assertEquals(SMS_PAGE_DEFAULT, clampSmsLimit(0))
        assertEquals(SMS_PAGE_DEFAULT, clampSmsLimit(-5))
        assertEquals(10, clampSmsLimit(10))
        assertEquals(SMS_PAGE_MAX, clampSmsLimit(SMS_PAGE_MAX + 1000))
    }

    @Test fun cursorRoundTripsAndRejectsGarbage() {
        val c = SmsCursor(1234567890L, "thread-42")
        assertEquals(c, decodeSmsCursor(encodeSmsCursor(c)))
        assertNull(decodeSmsCursor(""))
        assertNull(decodeSmsCursor("!!!not-base64!!!"))
        assertNull(decodeSmsCursor("bm8tbmV3bGluZQ")) // base64 of "no-newline" (no '\n')
    }

    @Test fun nextCursorEmptyWhenPageUnderFilled() {
        // Under-filled page (size < limit) => end of data => empty next cursor.
        assertTrue(nextSmsCursor(500L, "t1", size = 2, limit = 5).isEmpty())
        // Full page => a real continuation cursor keyed on the last row.
        val next = nextSmsCursor(500L, "t1", size = 5, limit = 5)
        assertEquals(SmsCursor(500L, "t1"), decodeSmsCursor(next))
        // Empty page => empty cursor.
        assertTrue(nextSmsCursor(null, null, size = 0, limit = 5).isEmpty())
    }

    @Test fun bodyCasesMatchOwnedEnvelopeFields() {
        assertEquals(
            setOf(
                Envelope.BodyCase.SMS_CONVERSATIONS_REQUEST,
                Envelope.BodyCase.SMS_CONVERSATION_LIST,
                Envelope.BodyCase.SMS_THREAD_REQUEST,
                Envelope.BodyCase.SMS_THREAD,
                Envelope.BodyCase.SMS_SEND_REQUEST,
                Envelope.BodyCase.SMS_SEND_RESULT,
                Envelope.BodyCase.SMS_INCOMING,
            ),
            SMS_BODY_CASES,
        )
    }

    @Test fun messageMappingPreservesStatusAndDirection() {
        val row = SmsMessageRow("m1", "t1", "+1555", "hi", 42L, inbound = false, status = SMS_STATUS_SENT)
        val wire = smsMessageOf(row)
        assertEquals("m1", wire.id)
        assertEquals(SMS_STATUS_SENT, wire.status)
        assertEquals(false, wire.inbound)
        assertEquals(42L, wire.dateMs)
    }
}
