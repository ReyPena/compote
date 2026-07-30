package app.compote.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ButtonColors
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color

/**
 * Connection/pairing status colors — the fully-neutral glass status language
 * (design "DECISION (FULLY-NEUTRAL…)"): green = connected, gray = offline/idle (NOT an error),
 * amber = connecting/degraded, red = error only. These have no Material 3 role and live here so
 * status never collides with the neutral slate brand or the M3 `error` role.
 *
 * Two layers per state: a **text/icon** color that passes WCAG AA on the composited surface (used
 * for labels and glyph strokes), and a brighter **dot** fill that is decorative graphic only
 * (reinforced by shape + label, so it need not meet text contrast). Color is always redundant —
 * every state also ships a distinct icon/shape + a text label (never color-alone).
 */
@Immutable
data class CompoteStatusColors(
    val connected: Color,
    val offline: Color,
    val amber: Color,
    val error: Color,
    val connectedDot: Color,
    val offlineDot: Color,
    val amberDot: Color,
    val errorDot: Color,
)

private val LightStatusColors = CompoteStatusColors(
    connected = Color(0xFF0F7A3D), // ~5.0:1 AA on light surface
    offline = Color(0xFF5B6470), // ~5.4:1 AA
    amber = Color(0xFF9A5B00), // ~4.7:1 AA
    error = Color(0xFFC0392B), // ~4.9:1 AA
    connectedDot = Color(0xFF12A150),
    offlineDot = Color(0xFF8B95A1),
    amberDot = Color(0xFFC77A08),
    errorDot = Color(0xFFD64535),
)

private val DarkStatusColors = CompoteStatusColors(
    connected = Color(0xFF5FD98A), // ~8.4:1 AAA on dark surface
    offline = Color(0xFF9BA4B0), // ~6.0:1 AA
    amber = Color(0xFFF5C451), // ~10:1 AAA
    error = Color(0xFFFF8A7D), // ~6.6:1 AA
    connectedDot = Color(0xFF4ECB7C),
    offlineDot = Color(0xFF7D8896),
    amberDot = Color(0xFFE7B23C),
    errorDot = Color(0xFFF5695A),
)

private val LocalCompoteStatusColors = staticCompositionLocalOf { LightStatusColors }

/** True inside a dark [CompoteTheme] — resolved from the caller's theme choice, not the OS setting. */
private val LocalCompoteIsDark = staticCompositionLocalOf { false }

/** Access the Compote connection/pairing status colors inside the theme. */
object CompoteTheme {
    val status: CompoteStatusColors
        @Composable @ReadOnlyComposable
        get() = LocalCompoteStatusColors.current

    /** Whether the active theme is dark (honors the LIGHT/DARK/SYSTEM preference, not `isSystemInDarkTheme`). */
    val isDark: Boolean
        @Composable @ReadOnlyComposable
        get() = LocalCompoteIsDark.current
}

/**
 * The Signal Teal CTA fill (feat/ux-p0) for the ONE primary button per screen: teal `#0E7C8C`
 * (light) / `#127E90` (dark) with WHITE text (AA 4.91:1 / 4.76:1). Decoupled from the M3 `primary`
 * role — `primary` carries the AA teal text/tint (links, switches, progress, selection, focus),
 * which must be light in dark mode to stay readable and so cannot double as a white-text fill.
 */
@Composable
fun compotePrimaryButtonColors(): ButtonColors {
    val dark = CompoteTheme.isDark
    return ButtonDefaults.buttonColors(
        containerColor = if (dark) CompoteTealCtaFillDark else CompoteTealCtaFillLight,
        contentColor = Color.White,
    )
}

/**
 * The Compote Material 3 theme (fully-neutral glass direction). Dynamic (wallpaper) color is
 * deliberately OFF — every device shows Compote's fixed neutral light/dark scheme. Typography is
 * Fraunces/Hanken/JetBrains Mono (unchanged); shapes follow the radius scale. Light/Dark/System is
 * resolved by the caller (see [app.compote.settings.ThemePref]) and passed in as [darkTheme].
 */
@Composable
fun CompoteTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit,
) {
    val colorScheme = if (darkTheme) CompoteDarkColorScheme else CompoteLightColorScheme
    val statusColors = if (darkTheme) DarkStatusColors else LightStatusColors
    CompositionLocalProvider(
        LocalCompoteStatusColors provides statusColors,
        LocalCompoteIsDark provides darkTheme,
    ) {
        MaterialTheme(
            colorScheme = colorScheme,
            typography = CompoteTypography,
            shapes = CompoteShapes,
            content = content,
        )
    }
}
