package app.compote.ui.theme

import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.ui.graphics.Color

/**
 * Compote NEUTRAL glass palette with the "Signal Teal" brand ACCENT (feat/ux-p0 — see
 * docs/superpowers/plans/2026-07-30-ux-brand-refresh.md "Locked design decisions" and
 * docs/superpowers/designs/2026-07-30-ux-branding-proposal.md Part B).
 *
 * Surfaces stay the cool-neutral frosted-glass tonal fills (unchanged — accent only, NEVER a
 * repaint) and the Fraunces serif display is kept. What changes: the retired slate CTA is replaced
 * by teal on the M3 `primary` role, so the ONE primary button per screen, switches, progress, links,
 * selection, focus rings and the "On/Active" chips all read as the brand's single interactive color.
 * Material 3 has no true glass primitive, so glass is still evoked with neutral `surfaceContainer*`
 * tonal fills plus subtle elevation and 1px hairline borders drawn at the call site. Dynamic color
 * stays OFF so every device shows Compote's fixed teal-on-neutral identity.
 *
 * Teal-vs-green rule: **green = connection state ONLY** (Connected pill, success checks — on
 * [CompoteStatusColors]); **teal = brand + interaction** (this file). Status has no M3 role so it
 * never collides with the brand or the M3 `error` role.
 *
 * Signal Teal tokens (all WCAG-verified against the composited page surface):
 *  - CTA fill `#0E7C8C` (light) / `#127E90` (dark), WHITE text — 4.91:1 / 4.76:1 ✓ (the primary
 *    button fill; applied via [app.compote.ui.theme.compotePrimaryButtonColors]).
 *  - M3 `primary` (text/tint role) `#0B6E7C` (light) / `#3ECEDF` (dark) — 5.2:1 / 10:1 as text ✓
 *    (text-buttons/links, switch/progress tint, selection, focus); as a filled container with
 *    `onPrimary` it is ≥ AA too.
 *  - `primaryContainer` pale/deep teal with `onPrimaryContainer` — 9.2:1 / 8.7:1 ✓ (the "On" /
 *    "Granted" capability chips, moved off green onto the teal brand).
 *  - onSurface ink on surface ≈ 15.5:1 (light) / 16.9:1 (dark) — unchanged.
 */

// ---- Signal Teal brand tokens (feat/ux-p0) -----------------------------------------------------
/** Brand "Signal Teal" — brand fills/rings (non-text), selection. */
internal val CompoteSignalTealLight = Color(0xFF0E9AAE)
internal val CompoteSignalTealDark = Color(0xFF3ECEDF)

/** CTA fill — the ONE primary button per screen, WHITE text (4.91:1 / 4.76:1). */
internal val CompoteTealCtaFillLight = Color(0xFF0E7C8C)
internal val CompoteTealCtaFillDark = Color(0xFF127E90)

/** Teal text / small glyphs — "Active" labels, links, icon glyphs (AA as text: 5.2:1 / 12:1). */
internal val CompoteTealTextLight = Color(0xFF0B6E7C)
internal val CompoteTealTextDark = Color(0xFF7FE0EC)

// ---- Light roles (neutral frosted glass + Signal Teal primary accent) --------------------------
private val LightPrimary = CompoteTealTextLight // teal text/tint role (#0B6E7C) — AA as text 5.2:1
private val LightOnPrimary = Color(0xFFFFFFFF)
private val LightPrimaryContainer = Color(0xFFCBE9EE) // pale teal — "On/Active" chip fill
private val LightOnPrimaryContainer = Color(0xFF063E46) // deep teal ink on pale teal (9.2:1)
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
private val LightInversePrimary = CompoteTealTextDark // light teal on the dark inverse surface
private val LightScrim = Color(0xFF000000)

// ---- Dark roles (neutral frosted glass + Signal Teal primary accent) ---------------------------
private val DarkPrimary = CompoteSignalTealDark // light teal (#3ECEDF) — AA as text 10:1
private val DarkOnPrimary = Color(0xFF04333A) // deep teal ink on the light-teal filled surface
private val DarkPrimaryContainer = Color(0xFF0F4750) // deep teal — "On/Active" chip fill
private val DarkOnPrimaryContainer = Color(0xFFBFF0F7) // pale teal ink on deep teal (8.7:1)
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
private val DarkInversePrimary = CompoteTealCtaFillLight // deep teal on the light inverse surface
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
