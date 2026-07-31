package app.compote.pairing

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import app.compote.ui.theme.CompoteContentMaxWidth
import app.compote.ui.theme.compotePrimaryButtonColors

/**
 * Known Devices — the on-demand list of the phone's saved/paired Mac(s) + each one's LIVE connection
 * state. Mirrors the Mac side's always-visible connected-device presentation: reachable at any time
 * (from Welcome when a device is remembered, and via a "Devices" affordance on the connected /
 * known-device screen), not just as the launch destination.
 *
 * The roster is single-device by design, so this renders 0 or 1 rows (empty state when none). Each row
 * uses the SAME status system as [ConnectedDeviceScreen] ([StatusIndicator]: glyph + color + label,
 * never color-alone) and the SAME steady-state actions — Reconnect (offline), Disconnect (live), Forget
 * (confirm dialog, the only unpair). Tapping a row opens the existing known-device detail via
 * [onOpenDevice] (the [ConnectedDeviceScreen] body is REUSED, never duplicated here). The list/state
 * mapping itself is the pure [knownDeviceRows] (unit-locked in KnownDevicesTest).
 */
@Composable
fun KnownDevicesScreen(
    vm: PairingViewModel,
    onBack: () -> Unit,
    onOpenDevice: () -> Unit,
) {
    val rows = vm.knownDeviceRows
    var confirmForget by remember { mutableStateOf<KnownDeviceRow?>(null) }

    Box(modifier = Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.TopCenter) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .widthIn(max = CompoteContentMaxWidth)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Text(
                "Your devices",
                style = MaterialTheme.typography.headlineMedium,
                modifier = Modifier.semantics { heading() },
            )

            if (rows.isEmpty()) {
                // Empty state — no roster yet (e.g. after Forget). Honest, not a dead end: point back
                // at pairing. Kept simple; pairing lives on the Welcome screen this returns to.
                Text(
                    "No paired devices yet. Pair your Mac to see it here.",
                    style = MaterialTheme.typography.bodyLarge,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.fillMaxWidth(),
                )
            } else {
                rows.forEach { row ->
                    KnownDeviceCard(
                        row = row,
                        onOpen = onOpenDevice,
                        onReconnect = vm::onReconnect,
                        onDisconnect = vm::onDisconnect,
                        onForget = { confirmForget = row },
                    )
                }
            }

            TextButton(onClick = onBack, modifier = Modifier.heightIn(min = 48.dp)) { Text("Back") }
        }
    }

    confirmForget?.let { row ->
        AlertDialog(
            onDismissRequest = { confirmForget = null },
            title = { Text("Forget ${row.displayName}?") },
            text = {
                Text(
                    "This unpairs ${row.displayName} and removes its saved trust from this phone. " +
                        "You'll have to pair again to reconnect.",
                )
            },
            confirmButton = {
                TextButton(onClick = {
                    confirmForget = null
                    vm.onForget() // unpins + clears the roster → underlying screen returns to onboarding
                    onBack() // drop this overlay so the (now-empty) list doesn't linger over Welcome
                }) { Text("Forget") }
            },
            dismissButton = {
                TextButton(onClick = { confirmForget = null }) { Text("Cancel") }
            },
        )
    }
}

/**
 * One Known Devices row: name, model (when known), the live [StatusIndicator], and the state-appropriate
 * actions. The whole card is tappable to open the full known-device detail; the action buttons stop that
 * tap from also opening the detail by handling their own clicks.
 */
@Composable
private fun KnownDeviceCard(
    row: KnownDeviceRow,
    onOpen: () -> Unit,
    onReconnect: () -> Unit,
    onDisconnect: () -> Unit,
    onForget: () -> Unit,
) {
    Card(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(onClick = onOpen)
            .semantics { contentDescription = "${row.displayName}, ${row.statusLabel}. Tap to open." },
    ) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(row.displayName, style = MaterialTheme.typography.titleMedium)
            row.model?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
            StatusIndicator(kind = row.statusKind, label = row.statusLabel)
            if (KnownDeviceAction.RECONNECT in row.actions) {
                Button(
                    onClick = onReconnect,
                    modifier = Modifier.heightIn(min = 48.dp),
                    colors = compotePrimaryButtonColors(),
                ) { Text("Reconnect") }
            }
            if (KnownDeviceAction.DISCONNECT in row.actions) {
                OutlinedButton(
                    onClick = onDisconnect,
                    modifier = Modifier.heightIn(min = 48.dp),
                ) { Text("Disconnect") }
            }
            if (KnownDeviceAction.FORGET in row.actions) {
                TextButton(
                    onClick = onForget,
                    modifier = Modifier.heightIn(min = 48.dp),
                ) { Text("Forget this device") }
            }
        }
    }
}
