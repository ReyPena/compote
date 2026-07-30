package app.compote.session

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.provider.Telephony

/**
 * Manifest-declared receiver for `android.provider.Telephony.SMS_RECEIVED` (declared in
 * `src/full/AndroidManifest.xml`, `full` flavor ONLY). On a new SMS it hands a body-free-logged
 * [SmsMessageRow] to [SmsBridge], which forwards to the [SmsController] — and the controller pushes an
 * `SmsIncoming` ONLY while `messages` is enabled AND a session is live (else it drops). As defence in
 * depth the component itself is DISABLED whenever the capability is off (see
 * [SmsBridge.setCapabilityEnabled]), so SMS_RECEIVED isn't even delivered here when Messages is off.
 *
 * Multi-part messages are concatenated into one row. PRIVACY: NEVER logs a body / address; nothing is
 * cached at rest; a malformed intent is ignored.
 */
public class SmsReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION) return
        runCatching {
            val messages = Telephony.Sms.Intents.getMessagesFromIntent(intent) ?: return
            if (messages.isEmpty()) return
            val address = messages.first().displayOriginatingAddress ?: ""
            val body = buildString { for (m in messages) append(m.displayMessageBody ?: "") }
            val dateMs = messages.first().timestampMillis.takeIf { it > 0 } ?: System.currentTimeMillis()
            // Resolve/create the thread id so the Mac can correlate the push with the conversation.
            val threadId = runCatching {
                if (address.isNotEmpty()) Telephony.Threads.getOrCreateThreadId(context, address).toString() else ""
            }.getOrDefault("")
            val row = SmsMessageRow(
                id = "", // provider id not yet assigned when the broadcast fires; empty is acceptable
                threadId = threadId,
                address = address,
                body = body,
                dateMs = dateMs,
                inbound = true,
                status = SMS_STATUS_RECEIVED,
            )
            SmsBridge.onIncoming(row)
        }
    }
}
