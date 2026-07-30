package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.SmsConversation
import app.compote.protocol.gen.SmsConversationList
import app.compote.protocol.gen.SmsIncoming
import app.compote.protocol.gen.SmsMessage
import app.compote.protocol.gen.SmsSendResult
import app.compote.protocol.gen.SmsThread
import java.nio.charset.StandardCharsets
import java.util.Base64

/**
 * Pure, Android-free model + seams for the phone's MESSAGES / SMS feature (PROTOCOL.md §8.9). This file
 * — and every SMS class — lives in the `full` (sideload) source set ONLY: `READ_SMS`/`RECEIVE_SMS`/
 * `SEND_SMS` are Google-Play-restricted, so the Play flavor ships NO SMS code (see [SmsSupport]). The
 * Mac drives everything: it pages conversations, opens a thread, and asks the phone to send; the phone
 * also pushes a live [SmsIncoming] when a new SMS arrives. Everything here is JVM-testable against a
 * fake [SmsStore] / [SmsSender]; the real `content://sms` + `SmsManager` wiring lives in [SmsBridge].
 *
 * PRIVACY (HIGHLY sensitive — SMS bodies carry 2FA/OTP codes and private conversations): message
 * bodies, addresses, and snippets ride ONLY the encrypted session while `messages` is enabled. Nothing
 * here caches them at rest, and NOTHING ever logs a body / address / snippet — only thread ids + counts
 * are ever safe to surface, and this pure layer logs nothing at all.
 */

/** Paging bounds: the phone clamps an over-large / unset `limit` so a page can't be abused to exfiltrate. */
public const val SMS_PAGE_DEFAULT: Int = 50
public const val SMS_PAGE_MAX: Int = 200

/**
 * The opaque paging continuation: the (dateMs, id) of the last item of a page. The next page returns
 * items strictly OLDER than this (dateMs desc, id desc tiebreak), so paging is stable across ties. For
 * a conversation page the id is the thread id; for a thread page it is the message id.
 */
public data class SmsCursor(val dateMs: Long, val id: String)

/** A resolved query for one page: at most [limit], strictly older than [after] (null => first page). */
public data class SmsPageQuery(val limit: Int, val after: SmsCursor?)

/**
 * One conversation summary row as the [SmsStore] returns it — WITHOUT a resolved contact name (the
 * [SmsController] enriches `display_name` via the contacts-optional [SmsNameResolver]). [threadId] is an
 * opaque phone-local id; [snippet]/[address] are sensitive and never logged.
 */
public data class SmsConversationRow(
    val threadId: String,
    val address: String,
    val snippet: String,
    val dateMs: Long,
    val unreadCount: Int,
)

/** One SMS message row as the [SmsStore] returns it. `status`: 0 received, 1 sending, 2 sent, 3 failed. */
public data class SmsMessageRow(
    val id: String,
    val threadId: String,
    val address: String,
    val body: String,
    val dateMs: Long,
    val inbound: Boolean,
    val status: Int,
)

/** The outcome of a [SmsSender.send]: honest success/failure with a short, body-free diagnostic. */
public data class SmsSendOutcome(val ok: Boolean, val id: String = "", val error: String = "")

/**
 * The narrow seam over the Android SMS provider (`content://sms`) so the [SmsController] is JVM-testable
 * with a fake. All calls run off the caller's thread (the controller offloads them) and MUST honor the
 * [SmsPageQuery] (limit + `after`) to page most-recent-first. Implementations MUST NOT log a body /
 * address / snippet and MUST NOT cache messages at rest.
 */
public interface SmsStore {
    /** A page of conversation summaries, most-recent-first, honoring [SmsPageQuery.after] + `limit`. */
    public fun conversations(query: SmsPageQuery): List<SmsConversationRow>

    /** A page of messages in [threadId], most-recent-first, honoring [SmsPageQuery.after] + `limit`. */
    public fun thread(threadId: String, query: SmsPageQuery): List<SmsMessageRow>

    /**
     * Best-effort mirror of a just-sent message into the provider's Sent box, returning its new id, or
     * null if the mirror is unavailable (a non-default SMS app can't write the provider — the send still
     * succeeded; the Mac simply gets an empty id and relies on its optimistic bubble). Never throws.
     */
    public fun mirrorSent(threadId: String, address: String, body: String, dateMs: Long): String?
}

/** Sends a text SMS (multipart for long bodies). JVM-testable seam over `SmsManager`. Never logs. */
public fun interface SmsSender {
    public fun send(address: String, body: String): SmsSendOutcome
}

/**
 * Resolves a phone number to a contact display name — ONLY when the `contacts` runtime permission is
 * held; otherwise returns "" so the Mac falls back to the raw address. Contacts-optional by design: the
 * SMS feature never hard-depends on the contacts provider. Never logs.
 */
public fun interface SmsNameResolver {
    public fun displayName(address: String): String
}

/** Message `status` values on the wire (PROTOCOL.md §8.9). */
public const val SMS_STATUS_RECEIVED: Int = 0
public const val SMS_STATUS_SENDING: Int = 1
public const val SMS_STATUS_SENT: Int = 2
public const val SMS_STATUS_FAILED: Int = 3

/** The Envelope body cases the [SmsPlugin] OWNS (PROTOCOL.md §8.9, Envelope fields 38-44). */
public val SMS_BODY_CASES: Set<Envelope.BodyCase> = setOf(
    Envelope.BodyCase.SMS_CONVERSATIONS_REQUEST,
    Envelope.BodyCase.SMS_CONVERSATION_LIST,
    Envelope.BodyCase.SMS_THREAD_REQUEST,
    Envelope.BodyCase.SMS_THREAD,
    Envelope.BodyCase.SMS_SEND_REQUEST,
    Envelope.BodyCase.SMS_SEND_RESULT,
    Envelope.BodyCase.SMS_INCOMING,
)

/** Clamp a requested page size to `[1, SMS_PAGE_MAX]`, defaulting an unset/absurd value. Pure. */
public fun clampSmsLimit(requested: Int): Int = when {
    requested <= 0 -> SMS_PAGE_DEFAULT
    requested > SMS_PAGE_MAX -> SMS_PAGE_MAX
    else -> requested
}

/** Encode an [SmsCursor] to an opaque wire string (base64 of `dateMs\nid`). Pure. */
public fun encodeSmsCursor(cursor: SmsCursor): String {
    val raw = "${cursor.dateMs}\n${cursor.id}".toByteArray(StandardCharsets.UTF_8)
    return Base64.getUrlEncoder().withoutPadding().encodeToString(raw)
}

/** Decode an opaque cursor produced by [encodeSmsCursor]; null on empty/malformed (=> first page). */
public fun decodeSmsCursor(encoded: String): SmsCursor? {
    if (encoded.isEmpty()) return null
    return runCatching {
        val raw = String(Base64.getUrlDecoder().decode(encoded), StandardCharsets.UTF_8)
        val nl = raw.indexOf('\n')
        if (nl < 0) return null
        SmsCursor(raw.substring(0, nl).toLong(), raw.substring(nl + 1))
    }.getOrNull()
}

/**
 * The `next_cursor` for a page keyed by (dateMs, id): empty when the page under-filled [limit] (end of
 * data), else the last row's cursor so the Mac can ask for the following page. Pure.
 */
public fun nextSmsCursor(lastDateMs: Long?, lastId: String?, size: Int, limit: Int): String =
    if (size < limit || lastId == null || lastDateMs == null) "" else encodeSmsCursor(SmsCursor(lastDateMs, lastId))

/** Map an [SmsConversationRow] (+ resolved name) to the wire [SmsConversation]. Pure. */
public fun smsConversationOf(row: SmsConversationRow, displayName: String): SmsConversation =
    SmsConversation.newBuilder()
        .setThreadId(row.threadId)
        .setAddress(row.address)
        .setDisplayName(displayName)
        .setSnippet(row.snippet)
        .setDateMs(row.dateMs)
        .setUnreadCount(row.unreadCount)
        .build()

/** Map an [SmsMessageRow] to the wire [SmsMessage]. Pure. */
public fun smsMessageOf(row: SmsMessageRow): SmsMessage =
    SmsMessage.newBuilder()
        .setId(row.id)
        .setThreadId(row.threadId)
        .setAddress(row.address)
        .setBody(row.body)
        .setDateMs(row.dateMs)
        .setInbound(row.inbound)
        .setStatus(row.status)
        .build()

/** Build the [SmsConversationList] reply Envelope for a page. Pure. */
public fun smsConversationListEnvelope(conversations: List<SmsConversation>, nextCursor: String): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setSmsConversationList(
            SmsConversationList.newBuilder().addAllConversations(conversations).setNextCursor(nextCursor),
        )
        .build()

/** Build the [SmsThread] reply Envelope for a page within one thread. Pure. */
public fun smsThreadEnvelope(threadId: String, messages: List<SmsMessage>, nextCursor: String): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setSmsThread(
            SmsThread.newBuilder().setThreadId(threadId).addAllMessages(messages).setNextCursor(nextCursor),
        )
        .build()

/** Build the [SmsSendResult] reply Envelope (client_ref echoed). Pure. */
public fun smsSendResultEnvelope(clientRef: String, id: String, ok: Boolean, error: String): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setSmsSendResult(
            SmsSendResult.newBuilder().setClientRef(clientRef).setId(id).setOk(ok).setError(error),
        )
        .build()

/** Build the [SmsIncoming] push Envelope for one newly-received message. Pure. */
public fun smsIncomingEnvelope(row: SmsMessageRow): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setSmsIncoming(SmsIncoming.newBuilder().setMessage(smsMessageOf(row)))
        .build()
