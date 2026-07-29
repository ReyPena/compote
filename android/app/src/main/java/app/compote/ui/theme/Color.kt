package app.compote.ui.theme

import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color

/**
 * Compote FULLY-NEUTRAL glass palette (see
 * docs/superpowers/designs/compote-glass-direction.md — final "DECISION (FULLY-NEUTRAL…)" section).
 *
 * The warm-jewel Mulberry brand is dropped entirely: the CTA is a neutral slate/ink, and surfaces
 * are cool-neutral frosted-glass-style tonal fills. Material 3 has no true glass primitive, so glass
 * is evoked with neutral `surfaceContainer*` tonal fills plus subtle elevation and 1px hairline
 * borders drawn at the call site — never a faked blur. Dynamic color stays OFF so every device shows
 * Compote's fixed neutral identity.
 *
 * Status (connected/offline/connecting/degraded/error = green/gray/amber/red) has no M3 role and
 * lives on [CompoteStatusColors] instead, so status never collides with the neutral brand or the M3
 * `error` role.
 *
 * Contrast (WCAG, verified against the composited page surface):
 *  - slate CTA `#2B3440` with white on-color ≈ 12.6:1 (light); light-slate CTA `#C4CDD9` with
 *    ink on-color ≈ 9.6:1 (dark); CTA fill vs page bg ≥ 11:1 (dark) — all ≥ AA.
 *  - onSurface ink on surface ≈ 15.5:1 (light) / 16.9:1 (dark).
 */

// ---- Light roles (neutral frosted glass) -------------------------------------------------------
private val LightPrimary = Color(0xFF2B3440) // slate CTA
private val LightOnPrimary = Color(0xFFFFFFFF)
private val LightPrimaryContainer = Color(0xFFDCE1E8)
private val LightOnPrimaryContainer = Color(0xFF232C36)
private val LightSecondary = Color(0xFF4A5560) // ink-2 slate
private val LightOnSecondary = Color(0xFFFFFFFF)
private val LightSecondaryContainer = Color(0xFFD8DEE6)
private val LightOnSecondaryContainer = Color(0xFF1A222C)
private val LightTertiary = Color(0xFF3D4753)
private val LightOnTertiary = Color(0xFFFFFFFF)
private val LightTertiaryContainer = Color(0xFFDCE1E8)
private val LightOnTertiaryContainer = Color(0xFF1A222C)
private val LightError = Color(0xFFC0392B) // unified on the status red
private val LightOnError = Color(0xFFFFFFFF)
private val LightErrorContainer = Color(0xFFF7D9D5)
private val LightOnErrorContainer = Color(0xFF5A160E)
private val LightSurface = Color(0xFFEEF1F5) // page.bg
private val LightOnSurface = Color(0xFF141A21) // ink
private val LightSurfaceVariant = Color(0xFFE2E7EE) // gray frost
private val LightOnSurfaceVariant = Color(0xFF4A5560) // ink-2
private val LightSurfaceContainerLowest = Color(0xFFFFFFFF) // trust backer (opaque)
private val LightSurfaceContainerLow = Color(0xFFF7F9FB)
private val LightSurfaceContainer = Color(0xFFF1F4F8) // white-frost primary surface
private val LightSurfaceContainerHigh = Color(0xFFE8ECF2)
private val LightSurfaceContainerHighest = Color(0xFFE2E7EE) // gray-frost recessive surface
private val LightOutline = Color(0xFF6B7683) // ink-3
private val LightOutlineVariant = Color(0xFFC4CCD6)
private val LightInverseSurface = Color(0xFF2A333E)
private val LightInverseOnSurface = Color(0xFFEEF2F7)
private val LightInversePrimary = Color(0xFFC4CDD9)
private val LightScrim = Color(0xFF000000)

// ---- Dark roles (neutral frosted glass) --------------------------------------------------------
private val DarkPrimary = Color(0xFFC4CDD9) // light-slate CTA
private val DarkOnPrimary = Color(0xFF1B2530)
private val DarkPrimaryContainer = Color(0xFF333D49)
private val DarkOnPrimaryContainer = Color(0xFFDCE1E8)
private val DarkSecondary = Color(0xFFB7C0CC) // ink-2
private val DarkOnSecondary = Color(0xFF20272F)
private val DarkSecondaryContainer = Color(0xFF333D49)
private val DarkOnSecondaryContainer = Color(0xFFDCE1E8)
private val DarkTertiary = Color(0xFFB7C0CC)
private val DarkOnTertiary = Color(0xFF20272F)
private val DarkTertiaryContainer = Color(0xFF333D49)
private val DarkOnTertiaryContainer = Color(0xFFDCE1E8)
private val DarkError = Color(0xFFFF8A7D) // status red (dark)
private val DarkOnError = Color(0xFF5A160E)
private val DarkErrorContainer = Color(0xFF5C241C)
private val DarkOnErrorContainer = Color(0xFFFFD9D2)
private val DarkSurface = Color(0xFF0E1116) // page.bg
private val DarkOnSurface = Color(0xFFEEF2F7) // ink
private val DarkSurfaceVariant = Color(0xFF2A333E) // gray frost
private val DarkOnSurfaceVariant = Color(0xFFB7C0CC) // ink-2
private val DarkSurfaceContainerLowest = Color(0xFF0A0D11)
private val DarkSurfaceContainerLow = Color(0xFF161B22) // trust backer (opaque)
private val DarkSurfaceContainer = Color(0xFF1B222B) // gray-frost primary surface
private val DarkSurfaceContainerHigh = Color(0xFF222A34)
private val DarkSurfaceContainerHighest = Color(0xFF2A333E)
private val DarkOutline = Color(0xFF8B95A2) // ink-3
private val DarkOutlineVariant = Color(0xFF3A434F)
private val DarkInverseSurface = Color(0xFFEEF2F7)
private val DarkInverseOnSurface = Color(0xFF1B2530)
private val DarkInversePrimary = Color(0xFF2B3440)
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
