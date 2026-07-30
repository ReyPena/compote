package app.compote.session

import android.app.Notification
import android.content.pm.PackageManager
import android.os.Build
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Log
import app.compote.BuildConfig

/**
 * The notification-mirroring listener (Task 2). Declared in the manifest so the Notifications toggle can
 * deep-link to `ACTION_NOTIFICATION_LISTENER_SETTINGS` and verify access via
 * [androidx.core.app.NotificationManagerCompat.getEnabledListenerPackages]. Once access is granted the
 * OS instantiates and drives this service; it maps each posted/removed [StatusBarNotification] to a
 * `Notification` / `NotificationRemoved` envelope and hands it to the [NotificationBridge], which
 * forwards over the ACTIVE session ONLY when notification-access is granted AND the `notifications`
 * capability is enabled AND connected (the bridge's three-way gate). Inbound `NotificationAction{DISMISS}`
 * routes back through the bridge to [cancelNotification].
 *
 * Lifecycle: this service is system-instantiated and may precede/outlive the Activity, so it holds NO
 * reference to the VM — it talks only to the process-wide [NotificationBridge]. [onListenerConnected]
 * attaches (registers `cancelNotification`, marks access live); [onListenerDisconnected]/[onDestroy]
 * detach so a torn-down listener leaks nothing.
 *
 * REPLAY POLICY: we stream NEW notifications only (no replay of the pre-existing active set on
 * (re)connect). This keeps the bridge one-directional and the lifecycle trivial; the Mac's mirror
 * populates as notifications arrive/update. Documented as an intentional v1 simplification.
 *
 * PRIVACY: never logs title/text/key/package. The only debug breadcrumb is a content-free
 * "notif captured, sending" marker under [BuildConfig.DEBUG].
 */
class CompoteNotificationListenerService : NotificationListenerService() {

    override fun onListenerConnected() {
        NotificationBridge.attachService { key -> runCatching { cancelNotification(key) } }
    }

    override fun onListenerDisconnected() {
        NotificationBridge.detachService()
    }

    override fun onDestroy() {
        NotificationBridge.detachService()
        super.onDestroy()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        val snapshot = sbn?.let { toSnapshot(it) } ?: return
        if (!shouldMirror(filterInput(sbn))) return
        val sent = NotificationBridge.mirror(notificationEnvelope(snapshot))
        if (sent && BuildConfig.DEBUG) Log.d(TAG, "notif captured, sending")
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        val key = sbn?.key ?: return
        // Always forward the removal (the bridge gate still applies); the Mac ignores an unknown key.
        NotificationBridge.mirror(notificationRemovedEnvelope(key))
    }

    /** Maps a [StatusBarNotification] to the pure [NotificationSnapshot] (Android-touching extraction). */
    private fun toSnapshot(sbn: StatusBarNotification): NotificationSnapshot {
        val extras = sbn.notification?.extras
        val title = extras?.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val text = extras?.getCharSequence(Notification.EXTRA_TEXT)?.toString().orEmpty()
        return NotificationSnapshot(
            key = sbn.key,
            appName = resolveAppName(sbn.packageName),
            packageName = sbn.packageName,
            title = title,
            text = text,
            postedAtMs = sbn.postTime,
            dismissible = sbn.isClearable,
            category = sbn.notification?.category.orEmpty(),
        )
    }

    /** Lifts the flags + importance off [sbn] into the pure [NotificationFilterInput]. */
    private fun filterInput(sbn: StatusBarNotification): NotificationFilterInput {
        val flags = sbn.notification?.flags ?: 0
        return NotificationFilterInput(
            packageName = sbn.packageName,
            ongoing = flags and Notification.FLAG_ONGOING_EVENT != 0,
            foregroundService = flags and Notification.FLAG_FOREGROUND_SERVICE != 0,
            groupSummary = flags and Notification.FLAG_GROUP_SUMMARY != 0,
            lowImportance = isLowImportance(sbn),
        )
    }

    /**
     * Detects MIN/LOW/NONE importance where the platform exposes it: the ranking's per-notification
     * importance (API 24+). Unknown → false (mirror rather than silently drop).
     */
    private fun isLowImportance(sbn: StatusBarNotification): Boolean {
        val ranking = android.service.notification.NotificationListenerService.Ranking()
        if (!currentRanking.getRanking(sbn.key, ranking)) return false
        return ranking.importance <= android.app.NotificationManager.IMPORTANCE_LOW
    }

    /** Resolves a human app label for [packageName]; falls back to the package id if unresolved. */
    private fun resolveAppName(packageName: String): String = runCatching {
        val pm = packageManager
        @Suppress("DEPRECATION")
        val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            pm.getApplicationInfo(packageName, PackageManager.ApplicationInfoFlags.of(0))
        } else {
            pm.getApplicationInfo(packageName, 0)
        }
        pm.getApplicationLabel(info).toString()
    }.getOrDefault(packageName)

    private companion object {
        const val TAG = "CompoteNotif"
    }
}
