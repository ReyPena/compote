package app.compote.session

import app.compote.protocol.gen.Clipboard
import app.compote.protocol.gen.Envelope
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Verifies the [ClipboardBridge] marshals an inbound apply (invoked on the session-reader thread) onto
 * the main looper — so the controller's loop-guard state + `setPrimaryClip` never race the main-thread
 * clip listener. Uses a controllable "main post" that captures the runnable instead of running it.
 */
class ClipboardBridgeTest {

    private class FakeClipboard(var stored: String? = null) : ClipboardAccess {
        override fun currentText(): String? = stored
        override fun setText(text: String) { stored = text }
    }

    private fun inbound(text: String): Envelope =
        Envelope.newBuilder().setClipboard(Clipboard.newBuilder().setText(text).setAtMs(1L)).build()

    @After fun tearDown() = ClipboardBridge.reset()

    @Test
    fun inboundIsMarshaledToMainThenAppliedWithoutEcho() {
        val clip = FakeClipboard()
        val posts = ArrayList<() -> Unit>()
        ClipboardBridge.initForTest(clip) { block -> posts.add(block) } // capture, don't run inline
        ClipboardBridge.setCapabilityEnabled(true)
        val sent = ArrayList<String>()
        ClipboardBridge.setSession { env -> sent.add(env.clipboard.text) }
        ClipboardBridge.onForeground()

        // Inbound arrives on the "reader thread": it must NOT touch the clip synchronously.
        ClipboardBridge.applyInbound(inbound("from-mac"))
        assertNull("apply must be deferred to main, not run on the reader thread", clip.stored)
        assertEquals(1, posts.size)

        // Now drain the main-looper post — the apply lands.
        posts.forEach { it() }
        assertEquals("from-mac", clip.stored)

        // The listener fires on main for that just-applied value → must NOT echo it back.
        assertFalse(ClipboardBridge.controllerForTest()!!.onLocalClipChange())
        assertTrue("no echo of a just-applied inbound value", sent.isEmpty())
    }
}
