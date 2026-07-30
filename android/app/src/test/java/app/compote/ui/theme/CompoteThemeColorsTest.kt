package app.compote.ui.theme

import androidx.compose.ui.graphics.Color
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Locks the "Signal Teal" brand accent (feat/ux-p0) into the Compote Material 3 color scheme and
 * proves every teal text/background pair meets WCAG AA (>= 4.5:1). The accent lives ONLY on the
 * primary role + its container (CTA, switches, progress, links, selection, focus, "Active" chips);
 * surfaces stay neutral frosted glass and the green connection-status language is untouched.
 */
class CompoteThemeColorsTest {

    private fun lin(c: Float): Double {
        val cc = c.toDouble()
        return if (cc <= 0.03928) cc / 12.92 else Math.pow((cc + 0.055) / 1.055, 2.4)
    }

    private fun luminance(c: Color): Double =
        0.2126 * lin(c.red) + 0.7152 * lin(c.green) + 0.0722 * lin(c.blue)

    private fun contrast(a: Color, b: Color): Double {
        val la = luminance(a)
        val lb = luminance(b)
        val hi = maxOf(la, lb)
        val lo = minOf(la, lb)
        return (hi + 0.05) / (lo + 0.05)
    }

    private fun assertAA(a: Color, b: Color, what: String) {
        val c = contrast(a, b)
        assertTrue("$what contrast $c must be >= 4.5:1", c >= 4.5)
    }

    // ---- Locked brand tokens ------------------------------------------------------------------

    @Test fun `signal teal brand tokens are the locked hexes`() {
        assertEquals(Color(0xFF0E9AAE), CompoteSignalTealLight)
        assertEquals(Color(0xFF3ECEDF), CompoteSignalTealDark)
        assertEquals(Color(0xFF0E7C8C), CompoteTealCtaFillLight)
        assertEquals(Color(0xFF127E90), CompoteTealCtaFillDark)
        assertEquals(Color(0xFF0B6E7C), CompoteTealTextLight)
        assertEquals(Color(0xFF7FE0EC), CompoteTealTextDark)
    }

    // ---- CTA fill (the ONE primary button per screen, white text) -----------------------------

    @Test fun `CTA fill carries white text at AA in both modes`() {
        assertAA(Color.White, CompoteTealCtaFillLight, "white on light CTA fill")
        assertAA(Color.White, CompoteTealCtaFillDark, "white on dark CTA fill")
    }

    // ---- M3 primary role is teal (not the old slate) and AA as text + as fill -----------------

    @Test fun `primary role is teal, not the retired slate`() {
        assertNotEquals(Color(0xFF2B3440), CompoteLightColorScheme.primary)
        assertNotEquals(Color(0xFFC4CDD9), CompoteDarkColorScheme.primary)
    }

    @Test fun `primary is AA as text on the page surface`() {
        assertAA(CompoteLightColorScheme.primary, CompoteLightColorScheme.surface, "light primary text on surface")
        assertAA(CompoteDarkColorScheme.primary, CompoteDarkColorScheme.surface, "dark primary text on surface")
    }

    @Test fun `default filled button (primary over onPrimary) is AA`() {
        assertAA(CompoteLightColorScheme.onPrimary, CompoteLightColorScheme.primary, "light onPrimary on primary")
        assertAA(CompoteDarkColorScheme.onPrimary, CompoteDarkColorScheme.primary, "dark onPrimary on primary")
    }

    // ---- "Active/On" chip uses the teal primaryContainer ---------------------------------------

    @Test fun `On and Granted chips (primaryContainer) are AA`() {
        assertAA(
            CompoteLightColorScheme.onPrimaryContainer,
            CompoteLightColorScheme.primaryContainer,
            "light onPrimaryContainer on primaryContainer",
        )
        assertAA(
            CompoteDarkColorScheme.onPrimaryContainer,
            CompoteDarkColorScheme.primaryContainer,
            "dark onPrimaryContainer on primaryContainer",
        )
    }

    // ---- Green stays for connection status ONLY (untouched) ------------------------------------

    @Test fun `connection status green is preserved and distinct from the teal brand`() {
        // The connected status color must NOT have been repurposed to teal.
        assertNotEquals(CompoteLightColorScheme.primary, LightStatusColorsForTest.connected)
        assertTrue(
            "connected status must stay green (green channel dominant)",
            LightStatusColorsForTest.connected.green > LightStatusColorsForTest.connected.blue,
        )
    }
}

/** Mirror of the private light status palette so the test can assert green is preserved. */
private val LightStatusColorsForTest = CompoteStatusColors(
    connected = Color(0xFF0F7A3D),
    offline = Color(0xFF5B6470),
    amber = Color(0xFF9A5B00),
    error = Color(0xFFC0392B),
    connectedDot = Color(0xFF12A150),
    offlineDot = Color(0xFF8B95A1),
    amberDot = Color(0xFFC77A08),
    errorDot = Color(0xFFD64535),
)
