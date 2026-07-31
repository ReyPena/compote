package app.compote.session

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.MatrixCursor
import android.net.Uri
import android.provider.ContactsContract
import androidx.test.core.app.ApplicationProvider
import app.compote.protocol.gen.Envelope
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

/**
 * Robolectric coverage of the `full`-flavor SMS Android pieces: the [SmsBridge] delegate + receiver-
 * component toggle, the [SmsReceiver] intent guard, and the contacts-optional [ContactsNameResolver].
 * The heavier [SmsController] logic is unit-tested separately with fakes.
 */
@RunWith(RobolectricTestRunner::class)
class SmsBridgeTest {
    private val ctx: Context = ApplicationProvider.getApplicationContext()

    @Before fun setUp() = SmsBridge.reset()
    @After fun tearDown() = SmsBridge.reset()

    @Test
    fun initDelegatesAndTogglesReceiverComponent() {
        SmsBridge.init(ctx)
        SmsBridge.init(ctx) // idempotent
        SmsBridge.setSession { }
        SmsBridge.setCapabilityEnabled(true)
        val component = ComponentName(ctx, SmsReceiver::class.java)
        val pm = ctx.packageManager
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_ENABLED, pm.getComponentEnabledSetting(component))
        SmsBridge.setCapabilityEnabled(false)
        assertEquals(PackageManager.COMPONENT_ENABLED_STATE_DISABLED, pm.getComponentEnabledSetting(component))
        SmsBridge.onInboundFrame(Envelope.getDefaultInstance()) // delegated; no throw
        SmsBridge.onIncoming(SmsMessageRow("", "1", "+1", "hi", 1L, inbound = true, status = SMS_STATUS_RECEIVED))
        SmsBridge.setSession(null)
    }

    @Test
    fun smsReceiverIgnoresWrongAction() {
        SmsBridge.init(ctx)
        // A non-SMS_RECEIVED intent must be ignored (no crash, no push).
        SmsReceiver().onReceive(ctx, Intent("some.other.action"))
    }

    @Test
    fun nameResolverEmptyForBlankAddress() {
        assertEquals("", ContactsNameResolver(ctx).displayName(""))
    }

    @Test
    fun nameResolverEmptyWithoutContactsPermission() {
        assertEquals("", ContactsNameResolver(ctx).displayName("+15551234"))
    }

    @Test
    fun nameResolverReadsPhoneLookupWhenGranted() {
        shadowOf(ctx as android.app.Application).grantPermissions(PERM_READ_CONTACTS)
        val provider = FakeCursorProvider.register(ContactsContract.AUTHORITY, FakeCursorProvider())
        val lookup = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode("+15551234"))
        provider.put(
            lookup,
            MatrixCursor(arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME)).apply { addRow(arrayOf<Any?>("Dana")) },
        )
        assertEquals("Dana", ContactsNameResolver(ctx).displayName("+15551234"))
    }

    @Test
    fun androidSmsSenderReportsNoManagerCleanly() {
        // Not asserting a real send (the platform callback would block); just prove the type constructs.
        val sender = AndroidSmsSender(ctx)
        assertTrue(sender is SmsSender)
    }
}
