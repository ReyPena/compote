package app.compote.ui.theme

import androidx.compose.material3.Typography
import androidx.compose.ui.text.ExperimentalTextApi
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.Font
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontVariation
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import app.compote.R

/**
 * Compote typography (design system §2). Three roles, all commercially licensable (OFL):
 * Fraunces (display/heading), Hanken Grotesk (body/UI), JetBrains Mono (SAS / tabular technical
 * text). We ship the variable fonts and pin the axes we use via [FontVariation] rather than
 * bundling every static weight. minSdk 26 supports variable fonts.
 *
 * Fraunces is restrained per the doc: optical size high (opsz 72), weight 550–600, SOFT ≈ 40,
 * WONK 0.
 */

@OptIn(ExperimentalTextApi::class)
private fun fraunces(weight: Int) = FontFamily(
    Font(
        resId = R.font.fraunces_variable,
        weight = FontWeight(weight),
        variationSettings = FontVariation.Settings(
            FontVariation.weight(weight),
            FontVariation.Setting("opsz", 72f),
            FontVariation.Setting("SOFT", 40f),
            FontVariation.Setting("WONK", 0f),
        ),
    ),
)

@OptIn(ExperimentalTextApi::class)
private fun hanken(weight: Int) = FontFamily(
    Font(
        resId = R.font.hanken_grotesk_variable,
        weight = FontWeight(weight),
        variationSettings = FontVariation.Settings(FontVariation.weight(weight)),
    ),
)

/** JetBrains Mono 600 — the SAS code face (unambiguous digits, true tabular figures). */
@OptIn(ExperimentalTextApi::class)
internal val JetBrainsMonoFamily = FontFamily(
    Font(
        resId = R.font.jetbrains_mono_variable,
        weight = FontWeight.SemiBold,
        variationSettings = FontVariation.Settings(FontVariation.weight(600)),
    ),
)

private val FrauncesDisplay = fraunces(600)
private val FrauncesHeadline = fraunces(550)
private val HankenTitle = hanken(600)
private val HankenBody = hanken(400)
private val HankenLabel = hanken(500)

val CompoteTypography = Typography(
    displayLarge = TextStyle(
        fontFamily = FrauncesDisplay, fontWeight = FontWeight(600),
        fontSize = 57.sp, lineHeight = 64.sp,
    ),
    displayMedium = TextStyle(
        fontFamily = FrauncesDisplay, fontWeight = FontWeight(600),
        fontSize = 45.sp, lineHeight = 52.sp,
    ),
    displaySmall = TextStyle(
        fontFamily = FrauncesDisplay, fontWeight = FontWeight(600),
        fontSize = 36.sp, lineHeight = 44.sp,
    ),
    headlineLarge = TextStyle(
        fontFamily = FrauncesHeadline, fontWeight = FontWeight(550),
        fontSize = 32.sp, lineHeight = 40.sp,
    ),
    headlineMedium = TextStyle(
        fontFamily = FrauncesHeadline, fontWeight = FontWeight(550),
        fontSize = 28.sp, lineHeight = 36.sp,
    ),
    headlineSmall = TextStyle(
        fontFamily = FrauncesHeadline, fontWeight = FontWeight(550),
        fontSize = 24.sp, lineHeight = 32.sp,
    ),
    titleLarge = TextStyle(
        fontFamily = HankenTitle, fontWeight = FontWeight(600),
        fontSize = 22.sp, lineHeight = 28.sp,
    ),
    titleMedium = TextStyle(
        fontFamily = HankenTitle, fontWeight = FontWeight(600),
        fontSize = 16.sp, lineHeight = 24.sp,
    ),
    titleSmall = TextStyle(
        fontFamily = HankenTitle, fontWeight = FontWeight(600),
        fontSize = 14.sp, lineHeight = 20.sp,
    ),
    bodyLarge = TextStyle(
        fontFamily = HankenBody, fontWeight = FontWeight(400),
        fontSize = 16.sp, lineHeight = 24.sp,
    ),
    bodyMedium = TextStyle(
        fontFamily = HankenBody, fontWeight = FontWeight(400),
        fontSize = 14.sp, lineHeight = 20.sp,
    ),
    bodySmall = TextStyle(
        fontFamily = HankenBody, fontWeight = FontWeight(400),
        fontSize = 12.sp, lineHeight = 16.sp,
    ),
    labelLarge = TextStyle(
        fontFamily = HankenLabel, fontWeight = FontWeight(500),
        fontSize = 14.sp, lineHeight = 20.sp,
    ),
    labelMedium = TextStyle(
        fontFamily = HankenLabel, fontWeight = FontWeight(500),
        fontSize = 12.sp, lineHeight = 16.sp,
    ),
    labelSmall = TextStyle(
        fontFamily = HankenLabel, fontWeight = FontWeight(500),
        fontSize = 11.sp, lineHeight = 16.sp,
    ),
)

/**
 * The SAS 6-digit code style (design §2 type scale): JetBrains Mono 600, 44/48 with +2 tracking,
 * true tabular. Not an M3 role — applied explicitly on the SAS screens so the digits look
 * byte-identical to the Mac during a compare.
 */
val CompoteSasCodeStyle = TextStyle(
    fontFamily = JetBrainsMonoFamily,
    fontWeight = FontWeight(600),
    fontSize = 44.sp,
    lineHeight = 48.sp,
    letterSpacing = 0.045.em,
    textAlign = TextAlign.Center,
)
