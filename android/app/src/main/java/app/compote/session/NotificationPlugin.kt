package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.NotificationAction

/**
 * The phone's notification feature module. It OWNS the notification body cases so the [PacketRouter]
 * has a single, defined home for each (forward-compatible). The phone is the PRODUCER of `Notification`
 * / `NotificationRemoved` (it sends them; the Mac receives), so those inbound cases are no-ops here —
 * present only to satisfy the router's single-owner contract. The one inbound case it ACTS on is
 * `NotificationAction{ACTION_DISMISS}` (Mac → phone): it forwards the target key to [onDismiss], which
 * cancels the notification on the phone.
 *
 * Declares no STATIC capabilities: the `notifications` capability is dynamic (toggle + notification-
 * access driven) and advertised via `CapabilityUpdate` / the handshake identity, not a fixed plugin
 * advertisement — matching [CapabilityRequestPlugin]. Never a trust input.
 *
 * PRIVACY: never logs the action key.
 */
class NotificationPlugin(private val onDismiss: (String) -> Unit) : Plugin {
    override val incomingCapabilities: Set<String> = emptySet()
    override val outgoingCapabilities: Set<String> = emptySet()
    override val handledBodyCases: Set<Envelope.BodyCase> = setOf(
        Envelope.BodyCase.NOTIFICATION,
        Envelope.BodyCase.NOTIFICATION_REMOVED,
        Envelope.BodyCase.NOTIFICATION_ACTION,
    )

    override fun onEnvelope(envelope: Envelope, context: PluginContext) {
        if (!envelope.hasNotificationAction()) return // NOTIFICATION / *_REMOVED inbound = no-op on phone
        val action = envelope.notificationAction
        if (action.action == NotificationAction.Action.ACTION_DISMISS && action.key.isNotEmpty()) {
            onDismiss(action.key)
        }
    }
}
