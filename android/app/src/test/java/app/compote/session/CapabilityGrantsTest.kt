package app.compote.session

import android.app.Application
import android.provider.Settings
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

/** Robolectric coverage of the live OS-grant reads in [CapabilityGrants]. */
@RunWith(RobolectricTestRunner::class)
class CapabilityGrantsTest {
    private val app: Application = ApplicationProvider.getApplicationContext()

    @Test
    fun clipboardIsAlwaysGranted() {
        assertTrue(CapabilityGrants.granted(app, ToggleableCapability.CLIPBOARD))
    }

    @Test
    fun contactsReflectsRuntimeGrant() {
        assertFalse(CapabilityGrants.granted(app, ToggleableCapability.CONTACTS))
        shadowOf(app).grantPermissions(PERM_READ_CONTACTS)
        assertTrue(CapabilityGrants.granted(app, ToggleableCapability.CONTACTS))
    }

    @Test
    fun messagesRequiresAllThreeSmsPermissions() {
        shadowOf(app).grantPermissions(PERM_READ_SMS, PERM_RECEIVE_SMS)
        assertFalse("missing SEND_SMS must gate messages", CapabilityGrants.granted(app, ToggleableCapability.MESSAGES))
        shadowOf(app).grantPermissions(PERM_SEND_SMS)
        assertTrue(CapabilityGrants.granted(app, ToggleableCapability.MESSAGES))
    }

    @Test
    fun photosAndVideoGrantOnTiramisu() {
        assertFalse(CapabilityGrants.videoMediaGranted(app))
        shadowOf(app).grantPermissions(PERM_READ_MEDIA_IMAGES, PERM_READ_MEDIA_VIDEO)
        assertTrue(CapabilityGrants.granted(app, ToggleableCapability.PHOTOS))
        assertTrue(CapabilityGrants.videoMediaGranted(app))
    }

    @Test
    fun notificationAccessReadsEnabledListeners() {
        assertFalse(CapabilityGrants.notificationAccessGranted(app))
        Settings.Secure.putString(
            app.contentResolver,
            "enabled_notification_listeners",
            "${app.packageName}/${app.packageName}.session.CompoteNotificationListenerService",
        )
        assertTrue(CapabilityGrants.notificationAccessGranted(app))
    }

    @Test
    fun grantedSetAggregatesEnabledCapabilities() {
        shadowOf(app).grantPermissions(PERM_READ_CONTACTS)
        val set = CapabilityGrants.grantedSet(app)
        // Clipboard (always) + contacts (just granted) are present; SMS is not.
        assertTrue(ToggleableCapability.CLIPBOARD in set)
        assertTrue(ToggleableCapability.CONTACTS in set)
        assertFalse(ToggleableCapability.MESSAGES in set)
    }
}
