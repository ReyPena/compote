package app.compote.ui.theme

import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color

/**
 * Compote brand palette (see docs/superpowers/designs/compote-design-system.md §1).
 *
 * The full M3 [androidx.compose.material3.ColorScheme] roles below are the hand-tuned target
 * values from the design system's §1.3 role table — used directly (dynamic color is OFF so every
 * device shows Compote's identity). The Seam / success / warning brand flourishes have no M3 role
 * and live on [CompoteColors] instead, so the tertiary/error reds never collide with the Seam.
 */

// ---- Light roles (§1.3) ------------------------------------------------------------------------
private val LightPrimary = Color(0xFF9A2B54)
private val LightOnPrimary = Color(0xFFFFFFFF)
private val LightPrimaryContainer = Color(0xFFFFD9E1)
private val LightOnPrimaryContainer = Color(0xFF3F0018)
private val LightSecondary = Color(0xFF8F4E1B)
private val LightOnSecondary = Color(0xFFFFFFFF)
private val LightSecondaryContainer = Color(0xFFFFDCC2)
private val LightOnSecondaryContainer = Color(0xFF301400)
private val LightTertiary = Color(0xFF7A4A63)
private val LightOnTertiary = Color(0xFFFFFFFF)
private val LightTertiaryContainer = Color(0xFFFFD8EC)
private val LightOnTertiaryContainer = Color(0xFF2F1123)
private val LightError = Color(0xFFB5372A)
private val LightOnError = Color(0xFFFFFFFF)
private val LightErrorContainer = Color(0xFFFFDAD4)
private val LightOnErrorContainer = Color(0xFF410001)
private val LightSurface = Color(0xFFFBF7F8)
private val LightOnSurface = Color(0xFF231A1D)
private val LightSurfaceVariant = Color(0xFFF1DEE3)
private val LightOnSurfaceVariant = Color(0xFF524148)
private val LightSurfaceContainerLowest = Color(0xFFFFFFFF)
private val LightSurfaceContainerLow = Color(0xFFFBF1F3)
private val LightSurfaceContainer = Color(0xFFF6EBEE)
private val LightSurfaceContainerHigh = Color(0xFFF0E5E8)
private val LightSurfaceContainerHighest = Color(0xFFEADFE2)
private val LightOutline = Color(0xFF847377)
private val LightOutlineVariant = Color(0xFFD6C2C7)
private val LightInverseSurface = Color(0xFF382E31)
private val LightInverseOnSurface = Color(0xFFFEEDEF)
private val LightInversePrimary = Color(0xFFFFB1C4)
private val LightScrim = Color(0xFF000000)

// ---- Dark roles (§1.3) -------------------------------------------------------------------------
private val DarkPrimary = Color(0xFFFFB1C4)
private val DarkOnPrimary = Color(0xFF5E1130)
private val DarkPrimaryContainer = Color(0xFF7C2A49)
private val DarkOnPrimaryContainer = Color(0xFFFFD9E1)
private val DarkSecondary = Color(0xFFF5B877)
private val DarkOnSecondary = Color(0xFF4C2700)
private val DarkSecondaryContainer = Color(0xFF6C3A0B)
private val DarkOnSecondaryContainer = Color(0xFFFFDCC2)
private val DarkTertiary = Color(0xFFE9B3D0)
private val DarkOnTertiary = Color(0xFF46203A)
private val DarkTertiaryContainer = Color(0xFF603751)
private val DarkOnTertiaryContainer = Color(0xFFFFD8EC)
private val DarkError = Color(0xFFFFB4A8)
private val DarkOnError = Color(0xFF5F150B)
private val DarkErrorContainer = Color(0xFF7A2117)
private val DarkOnErrorContainer = Color(0xFFFFDAD4)
private val DarkSurface = Color(0xFF191114)
private val DarkOnSurface = Color(0xFFF0DEE2)
private val DarkSurfaceVariant = Color(0xFF524148)
private val DarkOnSurfaceVariant = Color(0xFFD6C2C7)
private val DarkSurfaceContainerLowest = Color(0xFF130B0E)
private val DarkSurfaceContainerLow = Color(0xFF211519)
private val DarkSurfaceContainer = Color(0xFF251A1E)
private val DarkSurfaceContainerHigh = Color(0xFF302328)
private val DarkSurfaceContainerHighest = Color(0xFF3B2E33)
private val DarkOutline = Color(0xFF9E8B92)
private val DarkOutlineVariant = Color(0xFF524148)
private val DarkInverseSurface = Color(0xFFF0DEE2)
private val DarkInverseOnSurface = Color(0xFF382E31)
private val DarkInversePrimary = Color(0xFF9A2B54)
private val DarkScrim = Color(0xFF000000)

internal val CompoteLightColorScheme = lightColorScheme(
    primary = LightPrimary,
    onPrimary = LightOnPrimary,
    primaryContainer = LightPrimaryContainer,
    onPrimaryContainer = LightOnPrimaryContainer,
    secondary = LightSecondary,
    onSecondary = LightOnSecondary,
    secondaryContainer = LightSecondaryContainer,
    onSecondaryContainer = LightOnSecondaryContainer,
    tertiary = LightTertiary,
    onTertiary = LightOnTertiary,
    tertiaryContainer = LightTertiaryContainer,
    onTertiaryContainer = LightOnTertiaryContainer,
    error = LightError,
    onError = LightOnError,
    errorContainer = LightErrorContainer,
    onErrorContainer = LightOnErrorContainer,
    surface = LightSurface,
    onSurface = LightOnSurface,
    surfaceVariant = LightSurfaceVariant,
    onSurfaceVariant = LightOnSurfaceVariant,
    surfaceContainerLowest = LightSurfaceContainerLowest,
    surfaceContainerLow = LightSurfaceContainerLow,
    surfaceContainer = LightSurfaceContainer,
    surfaceContainerHigh = LightSurfaceContainerHigh,
    surfaceContainerHighest = LightSurfaceContainerHighest,
    outline = LightOutline,
    outlineVariant = LightOutlineVariant,
    inverseSurface = LightInverseSurface,
    inverseOnSurface = LightInverseOnSurface,
    inversePrimary = LightInversePrimary,
    scrim = LightScrim,
)

internal val CompoteDarkColorScheme = darkColorScheme(
    primary = DarkPrimary,
    onPrimary = DarkOnPrimary,
    primaryContainer = DarkPrimaryContainer,
    onPrimaryContainer = DarkOnPrimaryContainer,
    secondary = DarkSecondary,
    onSecondary = DarkOnSecondary,
    secondaryContainer = DarkSecondaryContainer,
    onSecondaryContainer = DarkOnSecondaryContainer,
    tertiary = DarkTertiary,
    onTertiary = DarkOnTertiary,
    tertiaryContainer = DarkTertiaryContainer,
    onTertiaryContainer = DarkOnTertiaryContainer,
    error = DarkError,
    onError = DarkOnError,
    errorContainer = DarkErrorContainer,
    onErrorContainer = DarkOnErrorContainer,
    surface = DarkSurface,
    onSurface = DarkOnSurface,
    surfaceVariant = DarkSurfaceVariant,
    onSurfaceVariant = DarkOnSurfaceVariant,
    surfaceContainerLowest = DarkSurfaceContainerLowest,
    surfaceContainerLow = DarkSurfaceContainerLow,
    surfaceContainer = DarkSurfaceContainer,
    surfaceContainerHigh = DarkSurfaceContainerHigh,
    surfaceContainerHighest = DarkSurfaceContainerHighest,
    outline = DarkOutline,
    outlineVariant = DarkOutlineVariant,
    inverseSurface = DarkInverseSurface,
    inverseOnSurface = DarkInverseOnSurface,
    inversePrimary = DarkInversePrimary,
    scrim = DarkScrim,
)
