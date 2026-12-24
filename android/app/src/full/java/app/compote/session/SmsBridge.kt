package app.compote.session

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.provider.ContactsContract
import android.provider.Telephony
import android.telephony.SmsManager
import app.compote.protocol.gen.Envelope
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * The process-wide seam joining the SMS actors: the [app.compote.pairing.PairingViewModel] (live
 * session send + `messages` capability state) and the [SmsPlugin] on the session reader thread (inbound
 * Sms* requests), plus the manifest-declared [SmsReceiver] (live SMS_RECEIVED). All logic lives in the
 * injectable, Android-free [SmsController]; this object only supplies the Android pieces — a
 * [ContentSmsStore] over `content://sms`, an [SmsManager]-backed [SmsSender], and a contacts-optional
 * name resolver — and drives the receiver's lifecycle with the toggle.
 *
 * This object lives in the `full` (sideload) source set ONLY; the Play flavor ships no SMS code and the
 * shared [smsSupport] seam routes here from `src/main` without a direct reference.
 *
 * Gating: the controller serves/pushes ONLY while `messages` is enabled (toggle on AND READ_SMS/
 * RECEIVE_SMS granted) AND a session is live. Turning the capability off unregisters the receiver AND
 * disables its manifest component, so no new SMS is even observed; a disconnect clears the session so
 * nothing more is served/pushed.
 *
 * PRIVACY: holds no messages at rest; logs NOTHING — no body / address / snippet ever surfaces here.
 */
public object SmsBridge {
    @Volatile private var controller: SmsController? = null
    @Volatile private var appContext: Context? = null
    @Volatile private var capabilityEnabled: Boolean = false

    /** MainActivity.onCreate: build the controller once over the app context (idempotent). Main thread. */
    public fun init(context: Context) {
        if (controller != null) return
        val ctx = context.applicationContext
        appContext = ctx
        controller = SmsController(
            store = ContentSmsStore(ctx),
            sender = AndroidSmsSender(ctx),
            nameResolver = ContactsNameResolver(ctx),
        )
    }

    /** VM: adopt the live session sender on connect, or clear it (null) on disconnect/drop/teardown. */
    public fun setSession(send: ((Envelope) -> Unit)?) {
        controller?.setSession(send)
    }

    /** VM: the `messages` capability is enabled (toggle on AND SMS permissions granted). Drives the
     *  live receiver: registered + component-enabled when on; unregistered + component-disabled when off. */
    public fun setCapabilityEnabled(enabled: Boolean) {
        capabilityEnabled = enabled
        controller?.setCapabilityEnabled(enabled)
        appContext?.let { setReceiverEnabled(it, enabled) }
    }

    /** Plugin: an inbound Sms* frame off the session reader thread → hand to the controller. */
    public fun onInboundFrame(envelope: Envelope) {
        controller?.onInboundFrame(envelope)
    }

    /** [SmsReceiver]: a newly-received message → push it (the controller drops it when not active). */
    internal fun onIncoming(row: SmsMessageRow) {
        controller?.onIncoming(row)
    }

    /** Toggle the manifest-declared [SmsReceiver] component so SMS_RECEIVED stops being delivered when
     *  the capability is off (defense-in-depth over the controller's runtime gate). Best-effort. */
    private fun setReceiverEnabled(ctx: Context, enabled: Boolean) {
        runCatching {
            val component = ComponentName(ctx, SmsReceiver::class.java)
            val state = if (enabled) {
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            } else {
                PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            }
            ctx.packageManager.setComponentEnabledSetting(component, state, PackageManager.DONT_KILL_APP)
        }
    }

    /** Test/reset hook. */
    internal fun reset() {
        controller?.setSession(null)
        controller = null
        appContext = null
    }
}

/**
 * [SmsStore] over the Android SMS provider (`content://sms`). Enumerates conversations + a thread's
 * messages most-recent-first with a (date, id) cursor, and best-effort mirrors a sent row. Never logs a
 * body / address / snippet and never caches messages at rest.
 */
public class ContentSmsStore(private val context: Context) : SmsStore {

    override fun conversations(query: SmsPageQuery): List<SmsConversationRow> {
        val resolver = context.contentResolver
        val projection = arrayOf(
            Telephony.Sms.THREAD_ID,
            Telephony.Sms.ADDRESS,
            Telephony.Sms.BODY,
            Telephony.Sms.DATE,
            Telephony.Sms.READ,
        )
        // Walk all SMS newest-first, keeping each thread's FIRST (latest) row as its conversation. The
        // (date, thread_id) cursor pages over those per-thread latest rows. No SQL LIMIT (unsupported
        // portably) — we cap in-loop.
        val rows = ArrayList<SmsConversationRow>(query.limit)
        val seen = HashSet<String>()
        resolver.query(Telephony.Sms.CONTENT_URI, projection, null, null, "${Telephony.Sms.DATE} DESC")?.use { c ->
            val threadI = c.getColumnIndex(Telephony.Sms.THREAD_ID)
            val addrI = c.getColumnIndex(Telephony.Sms.ADDRESS)
            val bodyI = c.getColumnIndex(Telephony.Sms.BODY)
            val dateI = c.getColumnIndex(Telephony.Sms.DATE)
            while (c.moveToNext() && rows.size < query.limit) {
                val threadId = longOrZero(c, threadI).toString()
                if (!seen.add(threadId)) continue // already captured this thread's latest row
                val dateMs = longOrZero(c, dateI)
                val after = query.after
                if (after != null && !(dateMs < after.dateMs || (dateMs == after.dateMs && threadId < after.id))) {
                    continue // before the cursor position — skip until we pass it
                }
                rows.add(
                    SmsConversationRow(
                        threadId = threadId,
                        address = stringOrEmpty(c, addrI),
                        snippet = stringOrEmpty(c, bodyI),
                        dateMs = dateMs,
                        unreadCount = unreadCount(threadId),
                    ),
                )
            }
        }
        return rows
    }

    override fun thread(threadId: String, query: SmsPageQuery): List<SmsMessageRow> {
        val resolver = context.contentResolver
        val projection = arrayOf(
            Telephony.Sms._ID,
            Telephony.Sms.THREAD_ID,
            Telephony.Sms.ADDRESS,
            Telephony.Sms.BODY,
            Telephony.Sms.DATE,
            Telephony.Sms.TYPE,
        )
        val where = StringBuilder("${Telephony.Sms.THREAD_ID} = ?")
        val args = ArrayList<String>()
        args.add(threadId)
        query.after?.let { a ->
            where.append(" AND (${Telephony.Sms.DATE} < ? OR (${Telephony.Sms.DATE} = ? AND ${Telephony.Sms._ID} < ?))")
            args.add(a.dateMs.toString()); args.add(a.dateMs.toString()); args.add(a.id)
        }
        val sortOrder = "${Telephony.Sms.DATE} DESC, ${Telephony.Sms._ID} DESC"
        val rows = ArrayList<SmsMessageRow>(query.limit)
        resolver.query(Telephony.Sms.CONTENT_URI, projection, where.toString(), args.toTypedArray(), sortOrder)?.use { c ->
            val idI = c.getColumnIndex(Telephony.Sms._ID)
            val addrI = c.getColumnIndex(Telephony.Sms.ADDRESS)
            val bodyI = c.getColumnIndex(Telephony.Sms.BODY)
            val dateI = c.getColumnIndex(Telephony.Sms.DATE)
            val typeI = c.getColumnIndex(Telephony.Sms.TYPE)
            while (c.moveToNext() && rows.size < query.limit) {
                val type = intOrZero(c, typeI)
                val inbound = type == Telephony.Sms.MESSAGE_TYPE_INBOX
                rows.add(
                    SmsMessageRow(
                        id = longOrZero(c, idI).toString(),
                        threadId = threadId,
                        address = stringOrEmpty(c, addrI),
                        body = stringOrEmpty(c, bodyI),
                        dateMs = longOrZero(c, dateI),
                        inbound = inbound,
                        status = statusForType(type),
                    ),
                )
            }
        }
        return rows
    }

    override fun mirrorSent(threadId: String, address: String, body: String, dateMs: Long): String? {
        // Only the default SMS app may write the provider; for a companion app this typically fails —
        // return null (the send still succeeded) and NEVER throw / log.
        return runCatching {
            val values = ContentValues().apply {
                put(Telephony.Sms.ADDRESS, address)
                put(Telephony.Sms.BODY, body)
                put(Telephony.Sms.DATE, dateMs)
                put(Telephony.Sms.TYPE, Telephony.Sms.MESSAGE_TYPE_SENT)
                if (threadId.isNotEmpty()) put(Telephony.Sms.THREAD_ID, threadId.toLongOrNull() ?: return@apply)
            }
            val uri: Uri? = context.contentResolver.insert(Telephony.Sms.Sent.CONTENT_URI, values)
            uri?.lastPathSegment
        }.getOrNull()
    }

    private fun unreadCount(threadId: String): Int = runCatching {
        context.contentResolver.query(
            Telephony.Sms.CONTENT_URI,
            arrayOf(Telephony.Sms._ID),
            "${Telephony.Sms.THREAD_ID} = ? AND ${Telephony.Sms.READ} = 0",
            arrayOf(threadId),
            null,
        )?.use { it.count } ?: 0
    }.getOrDefault(0)

    private fun statusForType(type: Int): Int = when (type) {
        Telephony.Sms.MESSAGE_TYPE_INBOX -> SMS_STATUS_RECEIVED
        Telephony.Sms.MESSAGE_TYPE_FAILED -> SMS_STATUS_FAILED
        Telephony.Sms.MESSAGE_TYPE_OUTBOX, Telephony.Sms.MESSAGE_TYPE_QUEUED -> SMS_STATUS_SENDING
        else -> SMS_STATUS_SENT
    }

    private fun longOrZero(c: Cursor, i: Int): Long = if (i >= 0 && !c.isNull(i)) c.getLong(i) else 0L
    private fun intOrZero(c: Cursor, i: Int): Int = if (i >= 0 && !c.isNull(i)) c.getInt(i) else 0
    private fun stringOrEmpty(c: Cursor, i: Int): String = if (i >= 0 && !c.isNull(i)) c.getString(i) else ""
}

/**
 * [SmsSender] over [SmsManager], multipart for long bodies. Tracks the actual send result via a `sent`
 * [PendingIntent] + a bounded wait, so a `SEND_SMS`-denied / no-service failure is reported honestly
 * (ok=false + a short, body-free error). Never logs a body / address.
 */
public class AndroidSmsSender(private val context: Context) : SmsSender {

    private val counter = AtomicInteger(0)

    override fun send(address: String, body: String): SmsSendOutcome {
        val manager = smsManager() ?: return SmsSendOutcome(ok = false, error = "no-sms-manager")
        return runCatching {
            val parts = manager.divideMessage(body)
            val token = counter.incrementAndGet()
            val action = "app.compote.SMS_SENT.$token"
            val latch = CountDownLatch(parts.size)
            val failure = arrayOfNulls<String>(1)
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(ctx: Context, intent: Intent) {
                    if (resultCode != android.app.Activity.RESULT_OK && failure[0] == null) {
                        failure[0] = "result-$resultCode"
                    }
                    latch.countDown()
                }
            }
            registerPrivate(receiver, IntentFilter(action))
            try {
                // Named package + immutable: Android 14 throws on a mutable, implicit PendingIntent.
                val sentAction = Intent(action).setPackage(context.packageName)
                val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                if (parts.size > 1) {
                    val sentIntents = ArrayList<PendingIntent>(parts.size)
                    for (i in parts.indices) {
                        sentIntents.add(
                            PendingIntent.getBroadcast(context, token * 100 + i, sentAction, flags),
                        )
                    }
                    manager.sendMultipartTextMessage(address, null, parts, sentIntents, null)
                } else {
                    val sentIntent = PendingIntent.getBroadcast(context, token, sentAction, flags)
                    manager.sendTextMessage(address, null, body, sentIntent, null)
                }
                // Bounded wait for the platform's send callback; a timeout is treated as accepted (the
                // radio took it) so the Mac's optimistic bubble isn't wrongly failed.
                latch.await(30, TimeUnit.SECONDS)
            } finally {
                runCatching { context.unregisterReceiver(receiver) }
            }
            val err = failure[0]
            if (err == null) SmsSendOutcome(ok = true) else SmsSendOutcome(ok = false, error = err)
        }.getOrElse { SmsSendOutcome(ok = false, error = "send-exception") }
    }

    private fun registerPrivate(receiver: BroadcastReceiver, filter: IntentFilter) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(receiver, filter)
        }
    }

    @Suppress("DEPRECATION")
    private fun smsManager(): SmsManager? = runCatching {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            context.getSystemService(SmsManager::class.java)
        } else {
            SmsManager.getDefault()
        }
    }.getOrNull()
}

/**
 * Contacts-optional [SmsNameResolver]: resolves a phone number to a display name via
 * `PhoneLookup` ONLY when `READ_CONTACTS` is held; any failure (permission absent, no match) yields ""
 * so the Mac falls back to the raw address. Never logs the address or the resolved name.
 */
public class ContactsNameResolver(private val context: Context) : SmsNameResolver {
    override fun displayName(address: String): String {
        if (address.isEmpty()) return ""
        if (!hasContactsPermission()) return ""
        return runCatching {
            val uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(address))
            context.contentResolver.query(
                uri,
                arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME),
                null,
                null,
                null,
            )?.use { c -> if (c.moveToFirst() && !c.isNull(0)) c.getString(0) else "" } ?: ""
        }.getOrDefault("")
    }

    private fun hasContactsPermission(): Boolean =
        context.checkSelfPermission(PERM_READ_CONTACTS) == PackageManager.PERMISSION_GRANTED
}
