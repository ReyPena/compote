package app.compote.session

import app.compote.protocol.gen.Envelope

/**
 * The process-wide seam that bridges the system-instantiated [CompoteNotificationListenerService] to
 * the session sender and the live capability/connection state that the [app.compote.pairing.PairingViewModel]
 * owns. The listener service can PRECEDE or OUTLIVE the Activity/VM, so neither may hold the other; a
 * shared singleton with plain volatile fields is the clean, lifecycle-safe join.
 *
 * Data flow:
 *  - VM → bridge: [setSession] (the live channel's send, or null on disconnect/drop), [setCapabilityEnabled]
 *    (notifications toggle-on AND access granted).
 *  - Service → bridge: [attachService] (its `cancelNotification` + access = true) on listener-connected,
 *    [detachService] on listener-disconnected/destroy; [mirror] to push a captured frame.
 *  - Inbound Mac `NotificationAction{DISMISS}` → the [NotificationPlugin] → [dismiss] → the service.
 *
 * Gating: [mirror] forwards a frame ONLY when [canMirror] holds (access ∧ capability ∧ connected).
 * Turning the capability off, revoking access, or dropping the session each individually stops the
 * mirror — no leak. Thread-safe via volatiles (the service delivers on its own thread; the VM writes on
 * main; the router reads on the session reader thread).
 *
 * PRIVACY: holds NO notification content — only a transient function reference to the live channel and
 * three booleans. Nothing here is logged or persisted.
 */
object NotificationBridge {
    @Volatile private var sender: ((Envelope) -> Unit)? = null
    @Volatile private var canceler: ((String) -> Unit)? = null
    @Volatile private var accessGranted: Boolean = false
    @Volatile private var capabilityEnabled: Boolean = false

    /** VM: adopt the live session's sender on connect, or clear it (null) on disconnect/drop/teardown. */
    fun setSession(send: ((Envelope) -> Unit)?) {
        sender = send
    }

    /** VM: the `notifications` capability is enabled (toggle on AND notification-access granted). */
    fun setCapabilityEnabled(enabled: Boolean) {
        capabilityEnabled = enabled
    }

    /** Service: register its `cancelNotification` and mark listener-access live (on listener-connected). */
    fun attachService(cancel: (String) -> Unit) {
        canceler = cancel
        accessGranted = true
    }

    /** Service: listener disconnected / destroyed — access gone, no canceler. Idempotent, no leak. */
    fun detachService() {
        accessGranted = false
        canceler = null
    }

    /**
     * Service: attempt to mirror a captured frame. Forwards through the live [sender] ONLY when
     * [canMirror] holds. Returns true iff it was actually sent (used only for a NON-PII debug marker).
     */
    fun mirror(envelope: Envelope): Boolean {
        val send = sender ?: return false
        if (!canMirror(accessGranted, capabilityEnabled, connected = true)) return false
        send(envelope)
        return true
    }

    /** Plugin: an inbound Mac DISMISS → cancel the notification on the phone (no-op if no service). */
    fun dismiss(key: String) {
        canceler?.invoke(key)
    }

    /** Test/reset hook: clear all state. */
    internal fun reset() {
        sender = null
        canceler = null
        accessGranted = false
        capabilityEnabled = false
    }
}
