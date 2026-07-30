package app.compote.session

import android.content.Context
import app.compote.protocol.gen.Envelope

/**
 * Flavor seam for the Messages / SMS capability.
 *
 * `READ_SMS`/`RECEIVE_SMS`/`SEND_SMS` are Google-Play-restricted permissions, so SMS ships in the
 * sideload/`full` product flavor ONLY (PROTOCOL.md §8.9). This interface lets shared (`src/main`)
 * code compile in BOTH flavors without referencing any SMS class directly: the `full` flavor provides
 * an [available] implementation that wires the real `SmsPlugin` + `SmsBridge` (both under `src/full`),
 * while the `play` flavor provides an unavailable stub whose lifecycle hooks are no-ops. The Play
 * merged manifest therefore carries ZERO SMS permissions — the permissions and every SMS class live
 * only in `src/full`.
 *
 * The lifecycle hooks default to no-ops so the Play stub only needs to report [available] = false;
 * shared code (MainActivity / PairingViewModel) calls them unconditionally and they resolve to the
 * current flavor's implementation.
 */
public interface SmsSupport {
    /** True only in a build that declares the SMS permissions (the `full`/sideload flavor). */
    public val available: Boolean

    /** MainActivity.onCreate: stand up the SMS controller/bridge over the app context (`full` only). */
    public fun init(context: Context) {}

    /** Register the SMS plugin into the live [PluginRegistry] so it OWNS the Sms* body cases (`full`). */
    public fun registerInto(registry: PluginRegistry) {}

    /** Adopt the live session sender on connect, or clear it (null) on disconnect/drop/teardown. */
    public fun setSession(send: ((Envelope) -> Unit)?) {}

    /** The `messages` capability is enabled (toggle on AND SMS permissions granted). Drives the receiver. */
    public fun setCapabilityEnabled(enabled: Boolean) {}
}

/**
 * The flavor-provided SMS seam. Each product flavor supplies its own top-level `smsSupport` in its
 * source set (`src/full` → available, `src/play` → unavailable). Because flavor source sets are
 * merged with `src/main` at compile time, shared code can reference [smsSupport] directly and it
 * resolves to the current flavor's value; it MUST NOT be defined in `src/main`.
 */

