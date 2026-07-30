package app.compote.session

import android.content.Context

/**
 * Persists the user's per-capability TOGGLE INTENT (the on/off choice, independent of whether the OS
 * permission is granted) in a small [android.content.SharedPreferences] file — matching
 * [app.compote.settings.ThemePreferenceStore]; DataStore is overkill for a handful of booleans. The
 * intent is durable across launches and process death; the LIVE granted state is never persisted
 * (it is re-read from the OS on resume via [CapabilityGrants]). Default: every capability OFF —
 * nothing is advertised until the user opts in AND the permission is granted.
 */
class CapabilityPreferenceStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    /** The persisted toggle-intent map (missing keys default to OFF). */
    fun loadIntents(): Map<ToggleableCapability, Boolean> =
        ToggleableCapability.entries.associateWith { prefs.getBoolean(key(it), false) }

    /** Persists one capability's toggle intent. */
    fun setIntent(cap: ToggleableCapability, on: Boolean) {
        prefs.edit().putBoolean(key(cap), on).apply()
    }

    private fun key(cap: ToggleableCapability): String = "cap_intent_${cap.id}"

    private companion object {
        const val PREFS_NAME = "compote_capabilities"
    }
}
