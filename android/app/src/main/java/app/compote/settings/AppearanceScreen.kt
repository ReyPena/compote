package app.compote.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import app.compote.ui.theme.CompoteContentMaxWidth

/**
 * Settings › Appearance — the Light / Dark / System theme preference (design §6). A three-option
 * radio group (System default), text-labeled so the choice is never color-alone. Selecting an
 * option persists it and applies immediately (the Compose root re-resolves `darkTheme`).
 */
@Composable
fun AppearanceScreen(
    current: ThemePref,
    onSelect: (ThemePref) -> Unit,
    onBack: () -> Unit,
) {
    // Task §1 — a lone radio group on a tall phone: vertically center a width-constrained column so
    // it reads intentional instead of a card stranded at the top over a sea of whitespace.
    Box(modifier = Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
        Column(
            modifier = Modifier.fillMaxWidth().widthIn(max = CompoteContentMaxWidth),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Text(
                "Appearance",
                style = MaterialTheme.typography.headlineMedium,
                modifier = Modifier.semantics { heading() },
            )
            Text(
                "Choose how Compote looks. System follows your phone's light or dark setting.",
                style = MaterialTheme.typography.bodyLarge,
            )
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.selectableGroup()) {
                    ThemeOptionRow("System default", ThemePref.SYSTEM, current, onSelect)
                    ThemeOptionRow("Light", ThemePref.LIGHT, current, onSelect)
                    ThemeOptionRow("Dark", ThemePref.DARK, current, onSelect)
                }
            }
            TextButton(onClick = onBack, modifier = Modifier.heightIn(min = 48.dp)) { Text("Back") }
        }
    }
}

@Composable
private fun ThemeOptionRow(
    label: String,
    value: ThemePref,
    current: ThemePref,
    onSelect: (ThemePref) -> Unit,
) {
    val selected = value == current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .selectable(
                selected = selected,
                onClick = { onSelect(value) },
                role = Role.RadioButton,
            )
            // Collapse the row into ONE accessible node carrying both the label and the selected
            // state, so screen readers announce "Dark, selected, radio button" as a single target
            // and UI tests can match the label and read its checked state on the same node. (The
            // pointer-input tap from selectable still fires; only the semantics tree is flattened.)
            .clearAndSetSemantics {
                contentDescription = label
                this.selected = selected
                role = Role.RadioButton
            }
            .padding(horizontal = 16.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        // null onClick: the whole row is the selectable target (avoids a double a11y node).
        RadioButton(selected = selected, onClick = null)
        Text(label, style = MaterialTheme.typography.bodyLarge)
    }
}
