package app.compote.session

import app.compote.protocol.gen.Envelope
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/** Pure (Android-free) coverage of the [NotificationBridge] three-way mirror gate + dismiss routing. */
class NotificationBridgeTest {
    private fun env() = Envelope.newBuilder().setProtocolVersion(1).build()

    @Before fun setUp() = NotificationBridge.reset()
    @After fun tearDown() = NotificationBridge.reset()

    @Test
    fun mirrorRequiresSenderAccessCapabilityAll() {
        // No sender adopted yet → nothing to mirror through.
        assertFalse(NotificationBridge.mirror(env()))

        val sent = ArrayList<Envelope>()
        NotificationBridge.setSession { sent.add(it) }
        // sender present, but access + capability still off → gated.
        assertFalse(NotificationBridge.mirror(env()))

        NotificationBridge.setCapabilityEnabled(true)
        assertFalse(NotificationBridge.mirror(env())) // access still not granted

        NotificationBridge.attachService { /* cancel */ } // grants access
        assertTrue(NotificationBridge.mirror(env()))
        assertEquals(1, sent.size)
    }

    @Test
    fun detachStopsMirroring() {
        val sent = ArrayList<Envelope>()
        NotificationBridge.setSession { sent.add(it) }
        NotificationBridge.setCapabilityEnabled(true)
        NotificationBridge.attachService { }
        assertTrue(NotificationBridge.mirror(env()))
        NotificationBridge.detachService()
        assertFalse(NotificationBridge.mirror(env())) // access revoked with the service gone
    }

    @Test
    fun dismissRoutesToAttachedCanceler() {
        val cancelled = ArrayList<String>()
        // No service attached → dismiss is a safe no-op.
        NotificationBridge.dismiss("key-x")
        assertTrue(cancelled.isEmpty())
        NotificationBridge.attachService { key -> cancelled.add(key) }
        NotificationBridge.dismiss("key-y")
        assertEquals(listOf("key-y"), cancelled)
    }

    @Test
    fun clearingSessionStopsMirroring() {
        NotificationBridge.setSession { }
        NotificationBridge.setCapabilityEnabled(true)
        NotificationBridge.attachService { }
        assertTrue(NotificationBridge.mirror(env()))
        NotificationBridge.setSession(null)
        assertFalse(NotificationBridge.mirror(env()))
    }
}
