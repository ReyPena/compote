package app.compote.ui.theme

import androidx.compose.ui.unit.dp
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Locks the shared content-column max width (task §1). Lone-control screens (Welcome, Appearance)
 * constrain their column to this width and center it so a tall phone doesn't leave a sea of dead
 * whitespace. The value must stay in a sensible phone-column band — wide enough to read, narrow
 * enough that the layout reads intentional rather than edge-to-edge.
 */
class ContentLayoutTest {
    @Test fun `content max width is a sensible phone-column band`() {
        assertTrue(
            "content max width $CompoteContentMaxWidth must be a readable phone column (320..560dp)",
            CompoteContentMaxWidth >= 320.dp && CompoteContentMaxWidth <= 560.dp,
        )
    }
}
