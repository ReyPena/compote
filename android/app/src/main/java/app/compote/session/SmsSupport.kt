package app.compote.session

/**
 * Flavor seam for the Messages / SMS capability.
 *
 * `READ_SMS`/`RECEIVE_SMS`/`SEND_SMS` are Google-Play-restricted permissions, so SMS ships in the
 * sideload/`full` product flavor ONLY (PROTOCOL.md §8.9). This interface lets shared (`src/main`)
 * code compile in BOTH flavors without referencing any SMS class directly: the `full` flavor
 * provides an [available] implementation (the real `SmsPlugin` arrives in Task 2 under `src/full`),
 * while the `play` flavor provides an unavailable stub. The Play merged manifest therefore carries
 * ZERO SMS permissions — the permissions live only in `src/full/AndroidManifest.xml`.
 */
public interface SmsSupport {
    /** True only in a build that declares the SMS permissions (the `full`/sideload flavor). */
    public val available: Boolean
}

/**
 * The flavor-provided SMS seam. Each product flavor supplies its own top-level `smsSupport` in its
 * source set (`src/full` → available, `src/play` → unavailable). Because flavor source sets are
 * merged with `src/main` at compile time, shared code can reference [smsSupport] directly and it
 * resolves to the current flavor's value; it MUST NOT be defined in `src/main`.
 */

