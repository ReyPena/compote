package app.compote.session

import android.app.Notification
import android.os.Process
import android.os.UserHandle
import android.service.notification.StatusBarNotification
import app.compote.protocol.gen.Envelope
import org.junit.After
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner

/**
 * Robolectric coverage of the system-instantiated [CompoteNotificationListenerService]: the
 * attach/detach lifecycle wiring into [NotificationBridge] and the removal-mirror path. Verifies the
 * bridge gate actually admits/blocks a mirror as the service connects/disconnects.
 */
@RunWith(RobolectricTestRunner::class)
class CompoteNotificationListenerServiceTest {
    private lateinit var service: CompoteNotificationListenerService
    private val sent = ArrayList<Envelope>()

    @Before
    fun setUp() {
        NotificationBridge.reset()
        service = Robolectric.buildService(CompoteNotificationListenerService::class.java).create().get()
        NotificationBridge.setSession { sent.add(it) }
        NotificationBridge.setCapabilityEnabled(true)
    }

    @After
    fun tearDown() = NotificationBridge.reset()

    @Test
    fun listenerConnectedGrantsAccessSoMirrorFlows() {
        // Before connect: access not granted → mirror gated.
        assertFalse(NotificationBridge.mirror(Envelope.getDefaultInstance()))
        service.onListenerConnected()
        assertTrue(NotificationBridge.mirror(Envelope.getDefaultInstance()))
    }

    @Test
    fun listenerDisconnectedRevokesAccess() {
        service.onListenerConnected()
        assertTrue(NotificationBridge.mirror(Envelope.getDefaultInstance()))
        service.onListenerDisconnected()
        assertFalse(NotificationBridge.mirror(Envelope.getDefaultInstance()))
    }

    @Test
    fun destroyDetaches() {
        service.onListenerConnected()
        service.onDestroy()
        assertFalse(NotificationBridge.mirror(Envelope.getDefaultInstance()))
    }

    @Test
    fun notificationRemovedForwardsRemovalEnvelope() {
        service.onListenerConnected()
        sent.clear()
        service.onNotificationRemoved(sampleSbn("k1"))
        assertTrue(sent.any { it.hasNotificationRemoved() })
    }

    @Test
    fun nullRemovedIsNoOp() {
        service.onListenerConnected()
        sent.clear()
        service.onNotificationRemoved(null)
        assertTrue(sent.isEmpty())
    }

    @Test
    fun nullPostedIsNoOp() {
        service.onListenerConnected()
        sent.clear()
        service.onNotificationPosted(null)
        assertTrue(sent.isEmpty())
    }

    @Test
    fun postedNotificationMirrorsWhenPassingFilter() {
        service.onListenerConnected()
        sent.clear()
        // A plain dismissible notification passes shouldMirror → mapped + sent through the bridge.
        service.onNotificationPosted(sampleSbn("posted-1"))
        assertTrue(sent.any { it.hasNotification() })
    }

    private fun sampleSbn(key: String): StatusBarNotification {
        val n = Notification.Builder(service).setSmallIcon(android.R.drawable.ic_dialog_info)
            .setContentTitle("t").setContentText("b").build()
        @Suppress("DEPRECATION")
        return StatusBarNotification(
            "com.example", "com.example", key.hashCode(), key, Process.myUid(), 0, 0, n,
            UserHandle.getUserHandleForUid(Process.myUid()), System.currentTimeMillis(),
        )
    }
}
