package app.compote.session

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import app.compote.MainActivity
import app.compote.R

/**
 * Builds the persistent foreground-service notification for [CompoteConnectionService] and owns its
 * dedicated low-importance channel. Split into a pure content helper ([contentText], testable off
 * device) and the Android builder ([ensureChannel] / [build]) so the copy is unit-verifiable without a
 * live [NotificationManager].
 *
 * The notification is deliberately minimal and low-importance (Android 8+ requires a foreground service
 * to post an ongoing notification): a single "Compote is connected to <device>" line, no actions, no
 * sound/vibration. It is ongoing (not user-dismissible) for as long as the session is live; tapping it
 * reopens [MainActivity].
 *
 * PRIVACY: the only variable content is the peer's user-facing display name (already shown throughout
 * the pairing UI). Nothing here is logged or persisted.
 */
object ConnectionNotification {

    /** Dedicated low-importance channel so users can silence/hide it independently of feature alerts. */
    const val CHANNEL_ID: String = "compote_connection"

    /** Stable foreground-service notification id (arbitrary, non-zero — 0 is illegal for startForeground). */
    const val NOTIFICATION_ID: Int = 0x0C0F // "COF"

    private const val CHANNEL_NAME: String = "Connection status"
    private const val CHANNEL_DESCRIPTION: String =
        "Shows an ongoing notice while Compote keeps its link to your Mac alive in the background."

    /**
     * Pure, Android-free content line for the ongoing notification. [deviceName] is the peer's friendly
     * display name; a blank/whitespace name falls back to the generic "your Mac" so the line always reads
     * naturally. Kept pure so the copy is unit-tested without a device.
     */
    fun contentText(deviceName: String?): String {
        val name = deviceName?.trim().takeUnless { it.isNullOrEmpty() } ?: "your Mac"
        return "Compote is connected to $name"
    }

    /** Idempotently creates the low-importance channel (API 26+); a no-op below (no channels there). */
    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(CHANNEL_ID, CHANNEL_NAME, NotificationManager.IMPORTANCE_LOW).apply {
            description = CHANNEL_DESCRIPTION
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }

    /** Builds the ongoing foreground notification for [deviceName]; tapping it reopens [MainActivity]. */
    fun build(context: Context, deviceName: String?): Notification {
        ensureChannel(context)
        val contentIntent = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        return builder
            .setContentTitle("Compote")
            .setContentText(contentText(deviceName))
            .setSmallIcon(R.drawable.ic_launcher_monochrome)
            .setOngoing(true)
            .setContentIntent(contentIntent)
            .setCategory(Notification.CATEGORY_STATUS)
            .build()
    }
}
