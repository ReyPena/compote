package app.compote.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color

/**
 * Brand flourishes that have no Material 3 role (design §1.3 "Custom tokens"). The Seam is a brand
 * signature, deliberately NOT mapped to `tertiary`, so the tertiary/error reds never collide with
 * it. Success/warning are kept separate from the brand accents so status is never confused with
 * brand (§1.1).
 */
@Immutable
data class CompoteColors(
    val seamCoral: Color,
    val onSeamCoral: Color,
    val success: Color,
    val onSuccess: Color,
    val successContainer: Color,
    val warning: Color,
    val onWarning: Color,
    val warningContainer: Color,
)

private val LightCompoteColors = CompoteColors(
    seamCoral = Color(0xFFD2553F),
    onSeamCoral = Color(0xFFFFFFFF),
    success = Color(0xFF2F7D57),
    onSuccess = Color(0xFFFFFFFF),
    successContainer = Color(0xFFB8F0CF),
    warning = Color(0xFF8A5A00),
    onWarning = Color(0xFFFFFFFF),
    warningContainer = Color(0xFFFFDEA6),
)

private val DarkCompoteColors = CompoteColors(
    seamCoral = Color(0xFFFFB59F),
    onSeamCoral = Color(0xFF5E1600),
    success = Color(0xFF7FD6A6),
    onSuccess = Color(0xFF00391F),
    successContainer = Color(0xFF15522F),
    warning = Color(0xFFF3C14B),
    onWarning = Color(0xFF3E2E00),
    warningContainer = Color(0xFF684E00),
)

private val LocalCompoteColors = staticCompositionLocalOf { LightCompoteColors }

/** Access the Compote brand-flourish colors (Seam / success / warning) inside the theme. */
object CompoteTheme {
    val colors: CompoteColors
        @Composable @ReadOnlyComposable
        get() = LocalCompoteColors.current
}

/**
 * The Compote Material 3 theme. Dynamic (wallpaper) color is deliberately OFF — the brand is the
 * brand, so every device shows Compote's fixed light/dark scheme (design §3.2). Typography is
 * Fraunces/Hanken/JetBrains Mono (§2); shapes follow the §3.1 radius scale.
 */
@Composable
fun CompoteTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit,
) {
    val colorScheme = if (darkTheme) CompoteDarkColorScheme else CompoteLightColorScheme
    val compoteColors = if (darkTheme) DarkCompoteColors else LightCompoteColors
    CompositionLocalProvider(LocalCompoteColors provides compoteColors) {
        MaterialTheme(
            colorScheme = colorScheme,
            typography = CompoteTypography,
            shapes = CompoteShapes,
            content = content,
        )
    }
}
