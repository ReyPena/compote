package app.compote.settings

import android.content.Context

/**
 * The user-facing appearance preference (design §6): Light / Dark / System, default [SYSTEM].
 * Resolved to a boolean at the Compose root and passed to
 * [app.compote.ui.theme.CompoteTheme]'s `darkTheme`.
 */
enum class ThemePref {
    LIGHT,
    DARK,
    SYSTEM,
}

/**
 * Persists [ThemePref] in a small [android.content.SharedPreferences] file (no extra dependency;
 * DataStore is overkill for a single enum). Reads/writes are synchronous and cheap — the value is
 * loaded once at the Compose root and applied immediately on change.
 */
class ThemePreferenceStore(context: Context) {
    private val prefs = context.applicationContext
        .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun load(): ThemePref =
        prefs.getString(KEY_THEME, null)
            ?.let { runCatching { ThemePref.valueOf(it) }.getOrNull() }
            ?: ThemePref.SYSTEM

    fun save(pref: ThemePref) {
        prefs.edit().putString(KEY_THEME, pref.name).apply()
    }

    private companion object {
        const val PREFS_NAME = "compote_settings"
        const val KEY_THEME = "theme_pref"
    }
}
