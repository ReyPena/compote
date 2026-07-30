package app.compote.session

import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification

/**
 * Minimal notification-listener service, declared so the Notifications capability toggle can request
 * notification access via the `ACTION_NOTIFICATION_LISTENER_SETTINGS` deep link and verify it with
 * [androidx.core.app.NotificationManagerCompat.getEnabledListenerPackages]. It is a deliberate NO-OP
 * today: the actual mirroring-to-Mac behavior ships as a later plugin. Present only so the OS exposes
 * the enable switch and reports this package as an enabled listener once the user grants access.
 */
class CompoteNotificationListenerService : NotificationListenerService() {
    override fun onNotificationPosted(sbn: StatusBarNotification?) = Unit
    override fun onNotificationRemoved(sbn: StatusBarNotification?) = Unit
}
