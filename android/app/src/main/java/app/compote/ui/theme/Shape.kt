package app.compote.ui.theme

import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Shapes
import androidx.compose.ui.unit.dp

/**
 * Compote corner-radius scale (design §3.1). Preserve is soft, so the family leans rounded — but
 * with a *scale*, so hierarchy reads through radius (a 12 button inside a 16 card inside a bigger
 * sheet), not one flat radius on everything.
 *
 * M3 [Shapes] slots map: extraSmall=xs(4), small=sm(8) fields, medium=md(12) buttons,
 * large=lg(16) cards, extraLarge=xl(20) the QR/SAS containers. Pills (full/999) are applied
 * directly where needed (status chips, primary CTA).
 */
val CompoteShapes = Shapes(
    extraSmall = RoundedCornerShape(4.dp),
    small = RoundedCornerShape(8.dp),
    medium = RoundedCornerShape(12.dp),
    large = RoundedCornerShape(16.dp),
    extraLarge = RoundedCornerShape(20.dp),
)
