package app.compote.session

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.NotificationAction
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NotificationMirrorTest {

    private fun snapshot() = NotificationSnapshot(
        key = "0|com.example|1|null|10",
        appName = "Example",
        packageName = "com.example",
        title = "Hi",
        text = "there",
        postedAtMs = 1_720_000_000_000L,
        dismissible = true,
        category = "msg",
    )

    // ---- mapping ------------------------------------------------------------------------------

    @Test
    fun notificationEnvelopeCarriesEveryField() {
        val env = notificationEnvelope(snapshot())
        assertTrue(env.hasNotification())
        val n = env.notification
        assertEquals("0|com.example|1|null|10", n.key)
        assertEquals("Example", n.appName)
        assertEquals("com.example", n.packageName)
        assertEquals("Hi", n.title)
        assertEquals("there", n.text)
        assertEquals(1_720_000_000_000L, n.postedAtMs)
        assertTrue(n.dismissible)
        assertEquals("msg", n.category)
    }

    @Test
    fun removedEnvelopeCarriesOnlyTheKey() {
        val env = notificationRemovedEnvelope("0|com.example|1|null|10")
        assertTrue(env.hasNotificationRemoved())
        assertEquals("0|com.example|1|null|10", env.notificationRemoved.key)
    }

    // ---- filter -------------------------------------------------------------------------------

    private fun input(
        pkg: String = "com.example",
        ongoing: Boolean = false,
        fgs: Boolean = false,
        summary: Boolean = false,
        low: Boolean = false,
    ) = NotificationFilterInput(pkg, ongoing, fgs, summary, low)

    @Test
    fun normalNotificationIsMirrored() {
        assertTrue(shouldMirror(input()))
    }

    @Test
    fun ownPackageIsDropped() {
        assertFalse(shouldMirror(input(pkg = COMPOTE_PACKAGE)))
    }

    @Test
    fun ongoingAndForegroundServiceAreDropped() {
        assertFalse(shouldMirror(input(ongoing = true)))
        assertFalse(shouldMirror(input(fgs = true)))
    }

    @Test
    fun groupSummaryIsDropped() {
        assertFalse(shouldMirror(input(summary = true)))
    }

    @Test
    fun lowImportanceIsDropped() {
        assertFalse(shouldMirror(input(low = true)))
    }

    // ---- gating -------------------------------------------------------------------------------

    @Test
    fun canMirrorRequiresAllThree() {
        assertTrue(canMirror(accessGranted = true, capabilityEnabled = true, connected = true))
        assertFalse(canMirror(accessGranted = false, capabilityEnabled = true, connected = true))
        assertFalse(canMirror(accessGranted = true, capabilityEnabled = false, connected = true))
        assertFalse(canMirror(accessGranted = true, capabilityEnabled = true, connected = false))
    }

    // ---- inbound DISMISS routing --------------------------------------------------------------

    private fun dismissEnvelope(key: String, action: NotificationAction.Action): Envelope =
        Envelope.newBuilder()
            .setProtocolVersion(1)
            .setNotificationAction(
                NotificationAction.newBuilder().setKey(key).setAction(action),
            )
            .build()

    @Test
    fun inboundDismissInvokesCancelWithKey() {
        val cancelled = ArrayList<String>()
        val plugin = NotificationPlugin { key -> cancelled.add(key) }
        plugin.onEnvelope(
            dismissEnvelope("0|com.example|1|null|10", NotificationAction.Action.ACTION_DISMISS),
            noopContext(),
        )
        assertEquals(listOf("0|com.example|1|null|10"), cancelled)
    }

    @Test
    fun inboundUnspecifiedActionIsIgnored() {
        val cancelled = ArrayList<String>()
        val plugin = NotificationPlugin { key -> cancelled.add(key) }
        plugin.onEnvelope(
            dismissEnvelope("k", NotificationAction.Action.ACTION_UNSPECIFIED),
            noopContext(),
        )
        assertTrue(cancelled.isEmpty())
    }

    @Test
    fun inboundNotificationBodyIsNoOpOnPhone() {
        val cancelled = ArrayList<String>()
        val plugin = NotificationPlugin { key -> cancelled.add(key) }
        plugin.onEnvelope(notificationEnvelope(snapshot()), noopContext())
        assertTrue(cancelled.isEmpty())
    }

    // ---- bridge gating (end-to-end of the three-way gate + dismiss seam) -----------------------

    @Test
    fun bridgeMirrorsOnlyWhenConnectedAndEnabledAndAccessGranted() {
        NotificationBridge.reset()
        val sent = ArrayList<Envelope>()
        // No session yet -> dropped.
        assertFalse(NotificationBridge.mirror(notificationEnvelope(snapshot())))

        NotificationBridge.attachService { /* canceler */ }
        NotificationBridge.setSession { env -> sent.add(env) }
        // Access granted (attachService) + connected (session) but capability OFF -> dropped.
        assertFalse(NotificationBridge.mirror(notificationEnvelope(snapshot())))

        NotificationBridge.setCapabilityEnabled(true)
        assertTrue(NotificationBridge.mirror(notificationEnvelope(snapshot())))
        assertEquals(1, sent.size)

        // Toggle off -> stops mirroring immediately (no leak).
        NotificationBridge.setCapabilityEnabled(false)
        assertFalse(NotificationBridge.mirror(notificationEnvelope(snapshot())))

        // Re-enable then drop the session -> stops mirroring.
        NotificationBridge.setCapabilityEnabled(true)
        NotificationBridge.setSession(null)
        assertFalse(NotificationBridge.mirror(notificationEnvelope(snapshot())))

        // Access revoked -> stops mirroring even if session + capability return.
        NotificationBridge.setSession { env -> sent.add(env) }
        NotificationBridge.detachService()
        assertFalse(NotificationBridge.mirror(notificationEnvelope(snapshot())))
        assertEquals(1, sent.size)
        NotificationBridge.reset()
    }

    @Test
    fun bridgeDismissForwardsToAttachedCanceler() {
        NotificationBridge.reset()
        val cancelled = ArrayList<String>()
        NotificationBridge.attachService { key -> cancelled.add(key) }
        NotificationBridge.dismiss("0|com.example|1|null|10")
        assertEquals(listOf("0|com.example|1|null|10"), cancelled)
        // After detach, a dismiss is a safe no-op.
        NotificationBridge.detachService()
        NotificationBridge.dismiss("k")
        assertEquals(1, cancelled.size)
        NotificationBridge.reset()
    }

    private fun noopContext() = object : PluginContext {
        override val deviceId: String = "mac-1"
        override fun send(envelope: Envelope) = Unit
    }
}
