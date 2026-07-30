package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.Notification
import app.compote.protocol.gen.NotificationRemoved

/**
 * A snapshot of a phone notification, decoupled from Android's `StatusBarNotification`/`Notification`
 * so the envelope build and the mirror filter are unit-testable on the JVM (no Robolectric). The
 * Android-touching extraction (extras, app-name resolution) lives in
 * [CompoteNotificationListenerService]; everything below is pure.
 *
 * PRIVACY: [title]/[text]/[key] are sensitive (SMS/2FA/message previews). They live here only long
 * enough to build one envelope that flows over the encrypted session — never logged, never persisted.
 */
data class NotificationSnapshot(
    val key: String,
    val appName: String,
    val packageName: String,
    val title: String,
    val text: String,
    val postedAtMs: Long,
    val dismissible: Boolean,
    val category: String,
)

/**
 * The pure inputs the mirror filter needs, lifted off `StatusBarNotification`/`NotificationChannel` so
 * [shouldMirror] is testable without a device. [ongoing]/[foregroundService]/[groupSummary] come from
 * the notification flags; [lowImportance] is true when the OS importance is MIN/LOW (or NONE) where
 * detectable, else false (default to mirroring rather than silently dropping).
 */
data class NotificationFilterInput(
    val packageName: String,
    val ongoing: Boolean,
    val foregroundService: Boolean,
    val groupSummary: Boolean,
    val lowImportance: Boolean,
)

/** Our own package — never mirror Compote's own notifications back to the Mac. */
const val COMPOTE_PACKAGE: String = "app.compote"

/**
 * Pure mirror filter (Task 2 §2). Drops: our own package; ongoing / foreground-service notifications
 * (persistent, not user-dismissible chrome); group summaries (the children carry the content); and
 * MIN/LOW/NONE-importance notifications where detectable. Everything else is mirrored. Kept Android-free
 * so the drop/keep rules are unit-testable on the JVM.
 */
fun shouldMirror(input: NotificationFilterInput): Boolean {
    if (input.packageName == COMPOTE_PACKAGE) return false
    if (input.ongoing || input.foregroundService || input.groupSummary) return false
    if (input.lowImportance) return false
    return true
}

/**
 * The three-way gate for sending any mirror frame (Task 2 §1): notification-access granted AND the
 * `notifications` capability enabled AND a session connected. Pure so the gating is unit-testable; the
 * live values are tracked by [NotificationBridge].
 */
fun canMirror(accessGranted: Boolean, capabilityEnabled: Boolean, connected: Boolean): Boolean =
    accessGranted && capabilityEnabled && connected

/** Builds a `Notification` [Envelope] from a [snapshot]. Pure/Android-free. */
fun notificationEnvelope(snapshot: NotificationSnapshot): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setNotification(
            Notification.newBuilder()
                .setKey(snapshot.key)
                .setAppName(snapshot.appName)
                .setPackageName(snapshot.packageName)
                .setTitle(snapshot.title)
                .setText(snapshot.text)
                .setPostedAtMs(snapshot.postedAtMs)
                .setDismissible(snapshot.dismissible)
                .setCategory(snapshot.category),
        )
        .build()

/** Builds a `NotificationRemoved` [Envelope] for a removed notification [key]. Pure/Android-free. */
fun notificationRemovedEnvelope(key: String): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setNotificationRemoved(NotificationRemoved.newBuilder().setKey(key))
        .build()
