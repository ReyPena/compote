package app.compote.session

import app.compote.protocol.gen.Clipboard
import app.compote.protocol.gen.Envelope
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ClipboardControllerTest {

    /** In-memory fake for the Android ClipboardManager. */
    private class FakeClipboard(var stored: String? = null) : ClipboardAccess {
        var setCount = 0
        override fun currentText(): String? = stored
        override fun setText(text: String) {
            stored = text
            setCount++
        }
    }

    private class FakeSender {
        val sent = ArrayList<String>()
        val fn: (Envelope) -> Unit = { env -> sent.add(env.clipboard.text) }
    }

    private fun inbound(text: String, atMs: Long = 111L): Envelope =
        Envelope.newBuilder()
            .setClipboard(Clipboard.newBuilder().setText(text).setAtMs(atMs))
            .build()

    private fun controller(
        clip: FakeClipboard,
        sender: FakeSender? = null,
        now: () -> Long = { 42L },
    ) = ClipboardController(clip, now).apply {
        setEnabled(true)
        sender?.let { setSession(it.fn) }
    }

    // ---- envelope + pure guard ----------------------------------------------------------------

    @Test
    fun clipboardEnvelopeCarriesTextAndTimestamp() {
        val env = clipboardEnvelope("hello", 1_720_000_000_000L)
        assertTrue(env.hasClipboard())
        assertEquals("hello", env.clipboard.text)
        assertEquals(1_720_000_000_000L, env.clipboard.atMs)
        assertEquals(1, env.protocolVersion)
    }

    @Test
    fun shouldSendGuardsEmptyOversizeAndEchoes() {
        assertFalse(shouldSendClipboard(null, null, null))
        assertFalse(shouldSendClipboard("", null, null))
        assertTrue(shouldSendClipboard("hi", null, null))
        assertFalse(shouldSendClipboard("hi", lastApplied = "hi", lastSent = null))
        assertFalse(shouldSendClipboard("hi", lastApplied = null, lastSent = "hi"))
        val oversize = "x".repeat(CLIPBOARD_MAX_BYTES + 1)
        assertFalse(shouldSendClipboard(oversize, null, null))
        val atCap = "x".repeat(CLIPBOARD_MAX_BYTES)
        assertTrue(shouldSendClipboard(atCap, null, null))
    }

    // ---- inbound apply (best-effort + stash-on-foreground) ------------------------------------

    @Test
    fun inboundWhenForegroundAppliesImmediately() {
        val clip = FakeClipboard()
        val c = controller(clip).apply { onForeground() }
        c.onInbound(inbound("from-mac"))
        assertEquals("from-mac", clip.stored)
        assertEquals(1, clip.setCount)
    }

    @Test
    fun inboundWhenBackgroundStashesThenAppliesOnForeground() {
        val clip = FakeClipboard()
        val c = controller(clip) // starts backgrounded
        c.onInbound(inbound("later"))
        assertNull("must NOT modify the clip while backgrounded", clip.stored)
        assertEquals(0, clip.setCount)
        c.onForeground()
        assertEquals("later", clip.stored)
        assertEquals(1, clip.setCount)
    }

    @Test
    fun inboundIgnoredWhenCapabilityOff() {
        val clip = FakeClipboard()
        val c = ClipboardController(clip).apply { onForeground() } // enabled defaults false
        c.onInbound(inbound("blocked"))
        assertNull(clip.stored)
    }

    @Test
    fun inboundOversizeNotApplied() {
        val clip = FakeClipboard()
        val c = controller(clip).apply { onForeground() }
        c.onInbound(inbound("x".repeat(CLIPBOARD_MAX_BYTES + 1)))
        assertNull("an oversize inbound value must not land on the clip", clip.stored)
    }

    @Test
    fun stashedInboundDroppedIfCapabilityDisabledBeforeForeground() {
        val clip = FakeClipboard()
        val c = controller(clip) // backgrounded, enabled
        c.onInbound(inbound("deferred"))
        c.setEnabled(false) // user turns clipboard off while backgrounded
        c.onForeground()
        assertNull("a deferred value must not apply after the capability is turned off", clip.stored)
    }

    @Test
    fun disconnectClearsStashedInbound() {
        val clip = FakeClipboard()
        val c = controller(clip) // backgrounded, enabled
        c.onInbound(inbound("deferred"))
        c.setSession(null) // session dropped
        c.onForeground()
        assertNull("a value from a dropped session must not silently apply later", clip.stored)
    }

    // ---- outbound listener (one send; no echo of a just-applied value) ------------------------

    @Test
    fun localChangeSendsOnce() {
        val clip = FakeClipboard()
        val sender = FakeSender()
        val c = controller(clip, sender).apply { onForeground() }
        clip.stored = "copied on phone"
        assertTrue(c.onLocalClipChange())
        assertEquals(listOf("copied on phone"), sender.sent)
        // A second identical change is deduped (lastSent guard) — no double send.
        assertFalse(c.onLocalClipChange())
        assertEquals(1, sender.sent.size)
    }

    @Test
    fun justAppliedInboundValueIsNotEchoedBack() {
        val clip = FakeClipboard()
        val sender = FakeSender()
        val c = controller(clip, sender).apply { onForeground() }
        // Mac → phone: applying sets the clip, which on a device fires the listener.
        c.onInbound(inbound("from-mac"))
        assertEquals("from-mac", clip.stored)
        // The listener fires for exactly that value → must NOT be sent back (no echo loop).
        assertFalse(c.onLocalClipChange())
        assertTrue("no echo", sender.sent.isEmpty())
    }

    @Test
    fun stashedInboundAppliedOnForegroundIsNotEchoed() {
        val clip = FakeClipboard()
        val sender = FakeSender()
        val c = controller(clip, sender) // backgrounded
        c.onInbound(inbound("deferred"))
        c.onForeground() // applies → device fires the listener
        assertFalse(c.onLocalClipChange())
        assertTrue(sender.sent.isEmpty())
    }

    @Test
    fun oversizeAndEmptyLocalChangesAreSkipped() {
        val clip = FakeClipboard()
        val sender = FakeSender()
        val c = controller(clip, sender).apply { onForeground() }
        clip.stored = ""
        assertFalse(c.onLocalClipChange())
        clip.stored = "x".repeat(CLIPBOARD_MAX_BYTES + 1)
        assertFalse(c.onLocalClipChange())
        assertTrue(sender.sent.isEmpty())
    }

    // ---- gating: no flow when capability off / disconnected -----------------------------------

    @Test
    fun noOutboundWhenCapabilityOff() {
        val clip = FakeClipboard("copied")
        val sender = FakeSender()
        val c = ClipboardController(clip).apply { onForeground(); setSession(sender.fn) } // not enabled
        assertFalse(c.onLocalClipChange())
        assertFalse(c.sendCurrentClipboard())
        assertTrue(sender.sent.isEmpty())
    }

    @Test
    fun noOutboundWhenDisconnected() {
        val clip = FakeClipboard("copied")
        val c = ClipboardController(clip).apply { onForeground(); setEnabled(true) } // no session
        assertFalse(c.onLocalClipChange())
        assertFalse(c.sendCurrentClipboard())
    }

    @Test
    fun disconnectClearsSenderSoNoSend() {
        val clip = FakeClipboard("copied")
        val sender = FakeSender()
        val c = controller(clip, sender).apply { onForeground() }
        c.setSession(null) // drop
        assertFalse(c.onLocalClipChange())
        assertTrue(sender.sent.isEmpty())
    }

    // ---- manual "Send clipboard to Mac" -------------------------------------------------------

    @Test
    fun manualSendShipsCurrentClipEvenIfPreviouslySent() {
        val clip = FakeClipboard("note")
        val sender = FakeSender()
        val c = controller(clip, sender, now = { 99L }).apply { onForeground() }
        assertTrue(c.sendCurrentClipboard())
        // A second manual tap re-sends the same value on purpose (user intent), unlike the listener.
        assertTrue(c.sendCurrentClipboard())
        assertEquals(listOf("note", "note"), sender.sent)
    }

    @Test
    fun manualSendDoesNotEchoAJustAppliedMacValue() {
        val clip = FakeClipboard()
        val sender = FakeSender()
        val c = controller(clip, sender).apply { onForeground() }
        c.onInbound(inbound("from-mac"))
        assertFalse("manual send must not echo the Mac's own value", c.sendCurrentClipboard())
        assertTrue(sender.sent.isEmpty())
    }

    @Test
    fun manualSendSkipsEmptyAndOversize() {
        val sender = FakeSender()
        val clip = FakeClipboard("")
        val c = controller(clip, sender).apply { onForeground() }
        assertFalse(c.sendCurrentClipboard())
        clip.stored = "x".repeat(CLIPBOARD_MAX_BYTES + 1)
        assertFalse(c.sendCurrentClipboard())
        assertTrue(sender.sent.isEmpty())
    }

    /** The last values are often one-time codes: they must not outlive the session that carried them. */
    @Test
    fun disconnectForgetsTheEchoGuardValues() {
        val access = FakeClipboard()
        val sent = ArrayList<Envelope>()
        val c = ClipboardController(access) { 1L }
        c.setEnabled(true)
        c.setSession { sent.add(it) }
        c.onForeground()
        c.onInbound(clipboardEnvelope("123456", 1L))
        assertFalse("still guarded within the session", c.sendCurrentClipboard())
        c.setSession(null)
        c.setSession { sent.add(it) }
        assertTrue(c.sendCurrentClipboard())
    }
}
