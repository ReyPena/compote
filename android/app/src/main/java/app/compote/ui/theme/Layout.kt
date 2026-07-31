package app.compote.ui.theme

import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/**
 * Shared max width for a lone-control content column (task §1). Screens with a single control in a
 * sea of whitespace on a tall phone (Welcome, Appearance) constrain their column to this width and
 * center it vertically + horizontally, so the layout reads intentional instead of a stranded control
 * floating in dead space. Kept as a plain token (no Compose runtime) so the intent is unit-lockable.
 */
val CompoteContentMaxWidth: Dp = 420.dp
