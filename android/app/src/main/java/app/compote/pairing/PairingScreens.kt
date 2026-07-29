package app.compote.pairing

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp

/** A1 — Welcome / pairing entry (pair before permission asks, §7.3). */
@Composable
fun WelcomeScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(
            "Connect your Mac.",
            style = MaterialTheme.typography.headlineMedium,
            textAlign = TextAlign.Center,
            modifier = Modifier.semantics { heading() },
        )
        Text(
            "Point your phone at the code on your Mac to pair. Everything stays on your " +
                "local network — no account, no cloud.",
            style = MaterialTheme.typography.bodyLarge,
            textAlign = TextAlign.Center,
        )
        Spacer(Modifier.heightIn(min = 8.dp))
        Button(onClick = vm::onScanQr, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
            Text("Scan QR code")
        }
        TextButton(onClick = vm::onEnterCodeInstead, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
            Text("Enter code instead")
        }
        Spacer(Modifier.heightIn(min = 24.dp))
        TextButton(onClick = vm::onOpenSelfTest) { Text("Developer self-tests") }
    }
}

/** QR path stub — the scanner arrives in Task 3. */
@Composable
fun QrStubScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("QR scanning", style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.semantics { heading() })
        Text("The camera scanner is coming in Task 3. Use \"Enter code instead\" to pair now.",
            textAlign = TextAlign.Center)
        Button(onClick = vm::onEnterCodeInstead, modifier = Modifier.heightIn(min = 48.dp)) {
            Text("Enter code instead")
        }
        TextButton(onClick = vm::onBackToWelcome) { Text("Back") }
    }
}

/** D1 — Discovering your Mac (SAS path). The loopback peer appears as a tappable row. */
@Composable
fun DiscoveringScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("Looking for your Mac…", style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.semantics { heading() })
        if (vm.foundDevices.isEmpty()) {
            CircularProgressIndicator()
            Text("Make sure Compote is open on your Mac and it's showing a code.",
                textAlign = TextAlign.Center)
        }
        vm.foundDevices.forEach { device ->
            Card(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 48.dp)
                    .clickable { vm.onDeviceTapped() }
                    .semantics { contentDescription = "${device.name}, ${device.subtitle}. Tap to pair." },
            ) {
                Column(Modifier.padding(16.dp)) {
                    Text(device.name, style = MaterialTheme.typography.titleMedium)
                    Text("${device.subtitle} · Tap to pair", style = MaterialTheme.typography.bodyMedium)
                }
            }
        }
        TextButton(onClick = vm::onBackToWelcome) { Text("Cancel") }
    }
}

/** S1 — SAS confirm (phone = initiator, confirms FIRST). §7.9 a11y treatment. */
@Composable
fun SasConfirmScreen(vm: PairingViewModel) {
    val code = vm.sasCode ?: ""
    // Digit-by-digit for TalkBack: "8, 2, 2, 6, 4, 6" — spoken as digits, never as a big number.
    val digitByDigit = code.filter { it.isDigit() }.map { it.toString() }.joinToString(", ")

    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(20.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text(
            "Does this match the code on your Mac?",
            style = MaterialTheme.typography.headlineSmall,
            textAlign = TextAlign.Center,
            modifier = Modifier.semantics { heading() },
        )
        // The dominant element: the grouped 6-digit code.
        Text(
            code,
            style = MaterialTheme.typography.displayLarge,
            textAlign = TextAlign.Center,
            modifier = Modifier.semantics { contentDescription = digitByDigit },
        )
        Text("This same code should be on your Mac's screen.", textAlign = TextAlign.Center)
        // Equal-weight, text-labeled actions (never color alone).
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            OutlinedButton(
                onClick = vm::onReject,
                modifier = Modifier.weight(1f).heightIn(min = 48.dp)
                    .semantics { contentDescription = "Reject, the codes don't match" },
            ) { Text("Don't match — Reject") }
            Button(
                onClick = vm::onConfirm,
                modifier = Modifier.weight(1f).heightIn(min = 48.dp)
                    .semantics { contentDescription = "Confirm, the codes match" },
            ) { Text("Codes match — Confirm") }
        }
    }
}

/** S2 — Waiting for your Mac (the hand-off half of the choreography). */
@Composable
fun WaitingScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("Waiting for your Mac", style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.semantics { heading() })
        vm.sasCode?.let { Text(it, style = MaterialTheme.typography.headlineMedium) }
        CircularProgressIndicator()
        Text("You confirmed on your phone. Now confirm on your Mac to finish.",
            textAlign = TextAlign.Center)
        TextButton(onClick = vm::onBackToWelcome) { Text("Cancel") }
    }
}

/** Generic failure state. Task 2 refines this into F1 (expired) / FR (mismatch) / F3 (identity). */
@Composable
fun PairingFailedScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("Pairing failed", style = MaterialTheme.typography.headlineMedium,
            modifier = Modifier.semantics { heading() })
        Text("Something went wrong while pairing. Try again.", textAlign = TextAlign.Center)
        Button(onClick = vm::onRetryFromFailed, modifier = Modifier.heightIn(min = 48.dp)) {
            Text("Try again")
        }
    }
}

/** A7 — Paired! */
@Composable
fun PairedScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("Paired", style = MaterialTheme.typography.headlineMedium,
            modifier = Modifier.semantics { heading() })
        Text("Paired with ${vm.pairedWith ?: "your Mac"}. From now on they'll reconnect " +
            "automatically — you won't have to do this again.", textAlign = TextAlign.Center)
        Button(onClick = vm::onContinueFromPaired, modifier = Modifier.heightIn(min = 48.dp)) {
            Text("Continue")
        }
    }
}
