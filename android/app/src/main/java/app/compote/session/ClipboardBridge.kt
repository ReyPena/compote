package app.compote.session

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import app.compote.BuildConfig
import app.compote.protocol.gen.Envelope

/**
 * The process-wide seam joining the three actors of bidirectional clipboard sync: the
 * [app.compote.pairing.PairingViewModel] (live session sender + `clipboard` capability state), the
 * Activity lifecycle ([app.compote.MainActivity] foreground/background — the Android-10+ window in
 * which the clipboard may be read/modified), and the UI's "Send clipboard to Mac" action. All logic
 * lives in the injectable [ClipboardController]; this object only wires it to a real
 * `ClipboardManager` + its `OnPrimaryClipChangedListener`.
 *
 * The listener is registered ONLY while foreground AND `clipboard`-enabled AND connected, and
 * unregistered on any of those dropping (and on background) — so it leaks nothing and never fires when
 * it shouldn't. The listener callback + all lifecycle/VM hops are on the main thread (where the OS
 * delivers clip changes). The ONE exception is [applyInbound], invoked on the session-reader thread
 * by the [ClipboardPlugin]; it is MARSHALED to the main looper via [mainPost] so the controller's
 * (non-volatile) loop-guard state is only ever touched on main — no race with the listener, and
 * `setPrimaryClip` runs on main as the OS expects. The controller therefore needs no locking.
 *
 * PRIVACY: holds NO clipboard content — only the transient controller (whose anti-echo memory is
 * in-memory) and a live `ClipboardManager`. Nothing here is logged (the only debug log is a
 * content-free marker under [BuildConfig.DEBUG]) or persisted.
 */
public object ClipboardBridge {
    private const val TAG = "ClipboardSync"

    @Volatile private var clipboardManager: ClipboardManager? = null
    private var controller: ClipboardController? = null
    private var listener: ClipboardManager.OnPrimaryClipChangedListener? = null

    private var capabilityEnabled = false
    private var connected = false
    private var foreground = false

    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }

    /** Posts a block onto the main looper. Overridable in tests (see [initForTest]) so the reader-thread
     *  marshaling of [applyInbound] is verifiable on the JVM without a real Looper. */
    @Volatile private var mainPost: (() -> Unit) -> Unit = { block -> mainHandler.post(block) }

    /**
     * Android-backed [ClipboardAccess]. [currentText] coerces only real TEXT (text-only MVP — a
     * non-text clip reads back null and is skipped); [setText] replaces the primary clip. A `Security
     * Exception` from a background read/modify (Android 10+) is swallowed — best-effort by design.
     */
    private class AndroidClipboardAccess(private val cm: ClipboardManager) : ClipboardAccess {
        override fun currentText(): String? = runCatching {
            val clip = cm.primaryClip ?: return null
            if (clip.itemCount == 0) return null
            clip.getItemAt(0).text?.toString()
        }.getOrNull()

        override fun setText(text: String) {
            runCatching { cm.setPrimaryClip(ClipData.newPlainText("Compote", text)) }
        }
    }

    /** MainActivity.onCreate: bind the process [ClipboardManager] once (idempotent). Main thread. */
    public fun init(context: Context) {
        if (controller != null) return
        val cm = context.applicationContext.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
            ?: return
        clipboardManager = cm
        controller = ClipboardController(AndroidClipboardAccess(cm)).also { it.setEnabled(capabilityEnabled) }
    }

    /** VM: adopt the live session sender on connect, or clear it (null) on disconnect/drop. */
    public fun setSession(send: ((Envelope) -> Unit)?) {
        connected = send != null
        controller?.setSession(send)
        syncListener()
    }

    /** VM: the `clipboard` capability is enabled (toggle on — no OS permission gates it). */
    public fun setCapabilityEnabled(enabled: Boolean) {
        capabilityEnabled = enabled
        controller?.setEnabled(enabled)
        syncListener()
    }

    /** MainActivity.onResume: the read/modify window is open — flush any stashed inbound value. */
    public fun onForeground() {
        foreground = true
        controller?.onForeground()
        syncListener()
    }

    /** MainActivity.onPause: the OS now blocks reads/modifies; stop listening (no leak). */
    public fun onBackground() {
        foreground = false
        controller?.onBackground()
        syncListener()
    }

    /**
     * Plugin: an inbound Mac `Clipboard` → apply it best-effort (or stash for the next foreground).
     * Invoked on the SESSION-READER thread, so it is marshaled to the main looper: the controller's
     * loop-guard state + `setPrimaryClip` must be touched only on main (same thread as the listener),
     * else a just-applied value's suppression might not be visible → a spurious echo.
     */
    public fun applyInbound(envelope: Envelope) {
        mainPost { controller?.onInbound(envelope) }
    }

    /**
     * UI "Send clipboard to Mac": ship the current clip to the Mac (manual path). No-op unless
     * foreground + enabled + connected. Logs only a content-free marker in debug.
     */
    public fun sendCurrentClipboard() {
        val sent = controller?.sendCurrentClipboard() ?: false
        if (BuildConfig.DEBUG) Log.d(TAG, "manual send requested -> sent=$sent")
    }

    /** True iff clipboard sync is currently live (enabled + connected). Drives the UI action's enabled state. */
    public val isActive: Boolean get() = capabilityEnabled && connected

    /**
     * Register the clip listener exactly when foreground + enabled + connected; unregister otherwise.
     * Idempotent. On a device the listener fires only while foreground anyway (Android 10+), but this
     * keeps it off entirely when the capability is off / the session is down.
     */
    private fun syncListener() {
        val cm = clipboardManager ?: return
        val shouldListen = foreground && capabilityEnabled && connected
        if (shouldListen && listener == null) {
            val l = ClipboardManager.OnPrimaryClipChangedListener {
                val sent = controller?.onLocalClipChange() ?: false
                if (BuildConfig.DEBUG) Log.d(TAG, "primary clip changed -> sent=$sent")
            }
            listener = l
            runCatching { cm.addPrimaryClipChangedListener(l) }
        } else if (!shouldListen && listener != null) {
            listener?.let { runCatching { cm.removePrimaryClipChangedListener(it) } }
            listener = null
        }
    }

    /**
     * Test hook: stand the bridge up over a fake [ClipboardAccess] with a controllable [post] (so the
     * reader-thread → main marshaling of [applyInbound] is verifiable on the JVM). Leaves
     * [clipboardManager] null so [syncListener] is a no-op (the OS listener isn't exercised here).
     */
    internal fun initForTest(access: ClipboardAccess, post: (() -> Unit) -> Unit) {
        reset()
        mainPost = post
        controller = ClipboardController(access)
    }

    /** Test hook: the live controller (to drive a listener fire after an inbound apply). */
    internal fun controllerForTest(): ClipboardController? = controller

    /** Test/reset hook. */
    internal fun reset() {
        listener?.let { l -> clipboardManager?.let { runCatching { it.removePrimaryClipChangedListener(l) } } }
        listener = null
        controller?.reset()
        controller = null
        clipboardManager = null
        capabilityEnabled = false
        connected = false
        foreground = false
        mainPost = { block -> mainHandler.post(block) }
    }
}
