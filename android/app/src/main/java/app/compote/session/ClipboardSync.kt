package app.compote.session

import app.compote.protocol.gen.Clipboard
import app.compote.protocol.gen.Envelope

/**
 * Soft cap on clipboard text (PROTOCOL.md §8.6): a value larger than this (UTF-8 bytes) is skipped
 * rather than shipped over the session. Text-only MVP — images/rich content are never mirrored.
 */
public const val CLIPBOARD_MAX_BYTES: Int = 100 * 1024

/** Builds a `Clipboard` [Envelope] carrying [text] captured at [atMs]. Pure/Android-free. */
public fun clipboardEnvelope(text: String, atMs: Long): Envelope =
    Envelope.newBuilder()
        .setProtocolVersion(1)
        .setClipboard(Clipboard.newBuilder().setText(text).setAtMs(atMs))
        .build()

/**
 * The loop-guard decision for an OUTBOUND local clipboard change (PROTOCOL.md §8.6). Send iff the
 * text is non-empty, within the [CLIPBOARD_MAX_BYTES] cap, and is neither the value we just APPLIED
 * from the Mac ([lastApplied] — echoing it back would loop) nor the value we last SENT ([lastSent] —
 * a duplicate the listener re-observed). Pure so the anti-echo logic is unit-testable without a device.
 */
public fun shouldSendClipboard(text: String?, lastApplied: String?, lastSent: String?): Boolean {
    if (text.isNullOrEmpty()) return false
    if (text.toByteArray(Charsets.UTF_8).size > CLIPBOARD_MAX_BYTES) return false
    if (text == lastApplied) return false
    if (text == lastSent) return false
    return true
}

/**
 * The narrow seam over Android's `ClipboardManager`, lifted to an interface so the [ClipboardController]
 * state machine is fully JVM-testable with a fake. [currentText] returns the primary clip's text (or
 * null for a non-text / empty clip — text-only MVP); [setText] replaces the primary clip.
 */
public interface ClipboardAccess {
    public fun currentText(): String?
    public fun setText(text: String)
}

/**
 * The bidirectional clipboard state machine — the entire testable core of the phone plugin. Owns the
 * loop-prevention (a value we just APPLIED from the Mac must never be re-sent) and the Android-10+
 * foreground reality: inbound applies are BEST-EFFORT (a background modify is silently blocked by the
 * OS, so we stash the pending value and apply it on the next foreground); the outbound listener only
 * fires foreground anyway.
 *
 * Gating: sends require BOTH the `clipboard` capability ([setEnabled]) AND a live session
 * ([setSession] non-null). Inbound applies require the capability. Turning either off stops the flow.
 *
 * PRIVACY: clipboard text lives here only transiently ([lastApplied]/[lastSent]/[pending] are in-memory
 * only, cleared when the session ends); nothing is logged or persisted.
 *
 * Threading: [access], [setSession], [setEnabled], [onForeground]/[onBackground] and the two send
 * paths are all expected on the main thread (the clip listener + Activity lifecycle both deliver there).
 */
public class ClipboardController(
    private val access: ClipboardAccess,
    private val now: () -> Long = System::currentTimeMillis,
) {
    private var sender: ((Envelope) -> Unit)? = null
    private var enabled: Boolean = false
    private var foreground: Boolean = false

    // Transient anti-echo memory + the stash for a deferred inbound apply. Never persisted.
    private var lastApplied: String? = null
    private var lastSent: String? = null
    private var pending: String? = null

    /**
     * Adopt the live session sender on connect, or clear it (null) on disconnect/drop. A disconnect
     * also drops any stashed inbound value: the session that delivered it is gone, so it must not
     * silently land on a future foreground under a different (or no) connection. The echo guard goes
     * with it: it may hold a one-time code, and there is no peer left to echo to.
     */
    public fun setSession(send: ((Envelope) -> Unit)?) {
        sender = send
        if (send == null) {
            pending = null
            lastApplied = null
            lastSent = null
        }
    }

    /**
     * The `clipboard` capability is enabled (toggle on — no OS permission gates it). Turning it OFF
     * drops any stashed inbound value so a deferred apply can't run after the user revoked clipboard.
     */
    public fun setEnabled(on: Boolean) {
        enabled = on
        if (!on) pending = null
    }

    private fun canSend(): Boolean = enabled && sender != null

    /**
     * Inbound Mac `Clipboard` → apply BEST-EFFORT. Foreground: set the clip now. Background (Android
     * 10+ blocks the modify): stash it and apply on the next [onForeground]. Records the value as
     * [lastApplied] so the outbound listener does NOT echo it straight back to the Mac.
     */
    public fun onInbound(envelope: Envelope) {
        if (!envelope.hasClipboard()) return
        if (!enabled) return
        val text = envelope.clipboard.text
        // Cap inbound too (defense against a buggy/foreign peer) — apply nothing over the soft limit.
        if (text.isEmpty() || text.toByteArray(Charsets.UTF_8).size > CLIPBOARD_MAX_BYTES) return
        lastApplied = text
        if (foreground) {
            pending = null
            access.setText(text)
        } else {
            pending = text // deferred — applied when the app next comes to the foreground
        }
    }

    /**
     * App came to the foreground: flush any stashed inbound value (best-effort apply now succeeds).
     * Re-checks [enabled]: a value stashed while enabled, then the capability turned off while
     * backgrounded, is dropped rather than applied.
     */
    public fun onForeground() {
        foreground = true
        val p = pending ?: return
        pending = null
        if (!enabled) return // capability was turned off while backgrounded — drop the deferred value
        lastApplied = p
        access.setText(p)
    }

    /** App went to the background: modifies/reads are now OS-blocked; the listener won't fire. */
    public fun onBackground() {
        foreground = false
    }

    /**
     * A local primary-clip change (the `OnPrimaryClipChangedListener` fires only while foreground on
     * Android 10+). Sends the new text to the Mac iff gated on + it passes [shouldSendClipboard] (the
     * anti-echo guard). Returns true iff a send actually happened (for a NON-PII debug marker).
     */
    public fun onLocalClipChange(): Boolean {
        if (!canSend()) return false
        val text = access.currentText()
        if (!shouldSendClipboard(text, lastApplied, lastSent)) return false
        return send(text!!)
    }

    /**
     * The visible "Send clipboard to Mac" action — the manual path (works whenever foreground). Sends
     * the current clip text if gated on, non-empty, within the cap, and not the value we just APPLIED
     * from the Mac (no immediate echo). Unlike [onLocalClipChange] it deliberately IGNORES the
     * [lastSent] dedupe: a user tapping the button means "send it again". Returns true iff sent.
     */
    public fun sendCurrentClipboard(): Boolean {
        if (!canSend()) return false
        val text = access.currentText() ?: return false
        if (text.isEmpty()) return false
        if (text.toByteArray(Charsets.UTF_8).size > CLIPBOARD_MAX_BYTES) return false
        if (text == lastApplied) return false
        return send(text)
    }

    private fun send(text: String): Boolean {
        val s = sender ?: return false
        lastSent = text
        s(clipboardEnvelope(text, now()))
        return true
    }

    /** Test/reset hook: clear the transient anti-echo memory + stash + gates. */
    internal fun reset() {
        sender = null
        enabled = false
        foreground = false
        lastApplied = null
        lastSent = null
        pending = null
    }
}
