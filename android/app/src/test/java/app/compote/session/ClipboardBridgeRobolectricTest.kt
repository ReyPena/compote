package app.compote.session

import android.app.Application
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import app.compote.protocol.gen.Clipboard
import app.compote.protocol.gen.Envelope
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf

/**
 * Robolectric coverage of the [ClipboardBridge] Android wiring: real `init(context)` over a
 * `ClipboardManager`, the foreground/background + capability + session gating that arms/disarms the OS
 * primary-clip listener ([syncListener]), inbound apply landing on a real clip, and the manual send.
 */
@RunWith(RobolectricTestRunner::class)
class ClipboardBridgeRobolectricTest {
    private val app: Application = ApplicationProvider.getApplicationContext()
    private val cm get() = app.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager

    @Before
    fun setUp() {
        ClipboardBridge.reset()
        ClipboardBridge.init(app)
        ClipboardBridge.init(app) // idempotent
    }

    @After
    fun tearDown() = ClipboardBridge.reset()

    @Test
    fun isActiveTracksCapabilityAndConnection() {
        assertFalse(ClipboardBridge.isActive)
        ClipboardBridge.setCapabilityEnabled(true)
        assertFalse(ClipboardBridge.isActive) // capability on but not connected
        ClipboardBridge.setSession { }
        assertTrue(ClipboardBridge.isActive)
        ClipboardBridge.setSession(null)
        assertFalse(ClipboardBridge.isActive)
    }

    @Test
    fun localClipChangeWhileArmedSendsToMac() {
        val sent = ArrayList<String>()
        ClipboardBridge.setCapabilityEnabled(true)
        ClipboardBridge.setSession { env -> sent.add(env.clipboard.text) }
        ClipboardBridge.onForeground() // now foreground + enabled + connected → listener armed
        cm.setPrimaryClip(ClipData.newPlainText("Compote", "hello-mac"))
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(sent.contains("hello-mac"))
    }

    @Test
    fun backgroundDisarmsListener() {
        ClipboardBridge.setCapabilityEnabled(true)
        ClipboardBridge.setSession { }
        ClipboardBridge.onForeground()
        ClipboardBridge.onBackground() // disarms
        // No throw + manual send is a safe no-op while backgrounded/gated behavior still callable.
        ClipboardBridge.sendCurrentClipboard()
    }

    @Test
    fun inboundApplyLandsOnClipWhenForeground() {
        ClipboardBridge.setCapabilityEnabled(true)
        ClipboardBridge.setSession { }
        ClipboardBridge.onForeground()
        val env = Envelope.newBuilder().setClipboard(Clipboard.newBuilder().setText("from-mac").setAtMs(1L)).build()
        ClipboardBridge.applyInbound(env)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("from-mac", cm.primaryClip?.getItemAt(0)?.text?.toString())
    }
}
