package app.compote.pairing

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkAddress
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import app.compote.BuildConfig
import app.compote.session.ConnectionState
import app.compote.session.FileDirection
import app.compote.session.FileStatus
import app.compote.session.FileTransferInfo
import app.compote.ui.theme.CompoteContentMaxWidth
import app.compote.ui.theme.CompoteSasCodeStyle
import app.compote.ui.theme.CompoteTheme
import app.compote.ui.theme.compotePrimaryButtonColors
import java.net.Inet4Address

/** A1 — Welcome / pairing entry (pair before permission asks, §7.3). */
@Composable
fun WelcomeScreen(vm: PairingViewModel, onOpenSettings: () -> Unit = {}) {
    // Task §1 — a lone-control screen on a tall phone: vertically center a width-constrained column so
    // it reads intentional instead of a stranded control floating in a sea of whitespace. The Box
    // centers the column horizontally on wide screens (foldables/tablets); the column's own
    // CenterVertically keeps it balanced top-to-bottom on a tall phone.
    Box(modifier = Modifier.fillMaxSize().padding(24.dp), contentAlignment = Alignment.Center) {
        Column(
            modifier = Modifier.fillMaxWidth().widthIn(max = CompoteContentMaxWidth),
            verticalArrangement = Arrangement.spacedBy(16.dp),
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
            Button(
                onClick = vm::onScanQr,
                modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                colors = compotePrimaryButtonColors(),
            ) {
                Text("Scan QR code")
            }
            TextButton(onClick = vm::onEnterCodeInstead, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                Text("Enter code instead")
            }
            // On-demand entry to the Known Devices list — shown only when a Mac is already remembered
            // (relaunch usually lands on the known-device screen, but this keeps the list reachable
            // from Welcome too, e.g. after a Disconnect that surfaced onboarding).
            if (vm.knownDeviceRows.isNotEmpty()) {
                TextButton(
                    onClick = vm::openKnownDevices,
                    modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                ) { Text("Your devices") }
            }
            TextButton(onClick = onOpenSettings, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
                Text("Settings")
            }
            // Developer affordances ship in DEBUG builds only (loopback + dev scenarios are DEBUG-gated).
            if (BuildConfig.DEBUG) {
                Spacer(Modifier.heightIn(min = 24.dp))
                TextButton(onClick = vm::onOpenSelfTest) { Text("Developer self-tests") }
                TextButton(onClick = vm::onOpenScenarios) { Text("Developer: pairing scenarios") }
            }
        }
    }
}

/**
 * A2 — Camera permission priming (in-context, immediately BEFORE the OS camera dialog). Explains why
 * the camera is needed, then a single Continue fires the system prompt via [rememberLauncherForActivityResult].
 * Grant → A3 scanner. Deny → [PairingViewModel.onCameraDenied] routes gracefully to the SAS path
 * (D1) — never a wall (§7.3). If the permission is already granted, Continue skips straight to A3.
 */
@Composable
fun CameraPrimingScreen(vm: PairingViewModel) {
    val context = LocalContext.current
    val launcher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        if (granted) vm.onCameraGranted() else vm.onCameraDenied()
    }
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("Scan the code on your Mac", style = MaterialTheme.typography.headlineSmall,
            textAlign = TextAlign.Center, modifier = Modifier.semantics { heading() })
        Text(
            "To scan the code on your Mac, Compote needs your camera. It's used only to read the " +
                "pairing code — nothing is recorded or uploaded.",
            textAlign = TextAlign.Center,
        )
        Button(
            onClick = {
                val already = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
                    PackageManager.PERMISSION_GRANTED
                if (already) vm.onCameraGranted() else launcher.launch(Manifest.permission.CAMERA)
            },
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
            colors = compotePrimaryButtonColors(),
        ) { Text("Continue") }
        TextButton(
            onClick = vm::onEnterCodeInstead,
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        ) { Text("Enter code instead") }
        TextButton(onClick = vm::onBackToWelcome) { Text("Back") }
    }
}

/** P — QR pairing in progress. Straight to A7 on success — the QR path has NO digit compare (§5.3). */
@Composable
fun QrPairingScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("Pairing…", style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.semantics { heading() })
        CircularProgressIndicator()
        Text("Matching your Mac's identity from the code you scanned.", textAlign = TextAlign.Center)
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
        if (vm.cameraDeniedNotice) {
            // Graceful camera-denied fallback (A2 → D1, §7.3): a notice, not a wall.
            Text(
                "No camera access — we'll pair with a code instead.",
                style = MaterialTheme.typography.bodyMedium,
                textAlign = TextAlign.Center,
            )
        }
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
                    .clickable { vm.onDeviceTapped(device) }
                    .semantics { contentDescription = "${device.name}, ${device.subtitle}. Tap to pair." },
            ) {
                Column(Modifier.padding(16.dp)) {
                    Text(device.name, style = MaterialTheme.typography.titleMedium)
                    Text("${device.subtitle} · Tap to pair", style = MaterialTheme.typography.bodyMedium)
                }
            }
        }
        if (vm.showTroubleshooterEntry) {
            TextButton(
                onClick = vm::onOpenTroubleshooter,
                modifier = Modifier.heightIn(min = 48.dp),
            ) { Text("Can't see your Mac?") }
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
        // The dominant element: the grouped 6-digit code on its own opaque, high-contrast
        // container (§1.2 — trust UI stays flat and maximally readable; no brand tint, no Seam).
        SasCodeCard(code = code, digitByDigit = digitByDigit)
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
                colors = compotePrimaryButtonColors(),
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
        vm.sasCode?.let { code ->
            // Same opaque SAS treatment as S1, and the digit-by-digit contentDescription TalkBack
            // needs: "8, 2, 2, 6, 4, 6" — spoken as digits, never as one big number.
            val digitByDigit = code.filter { it.isDigit() }.map { it.toString() }.joinToString(", ")
            SasCodeCard(code = code, digitByDigit = digitByDigit)
        }
        CircularProgressIndicator()
        Text("You confirmed on your phone. Now confirm on your Mac to finish.",
            textAlign = TextAlign.Center)
        TextButton(onClick = vm::onBackToWelcome) { Text("Cancel") }
    }
}

/** Generic failure state — unexpected protocol errors (COMMIT_FAILED / PROTOCOL_ERROR / etc.). */
@Composable
fun PairingFailedScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("Pairing failed", style = MaterialTheme.typography.headlineMedium,
            modifier = Modifier.semantics { heading() })
        StatusIndicator(kind = StatusKind.ERROR, label = "Error")
        Text("Something went wrong while pairing. Try again.", textAlign = TextAlign.Center)
        Button(
            onClick = vm::onRetryFromFailed,
            modifier = Modifier.heightIn(min = 48.dp),
            colors = compotePrimaryButtonColors(),
        ) {
            Text("Try again")
        }
    }
}

/**
 * FR — Mismatch / rejected. Reached when the user taps Reject on S1 or the peer rejects. No pin was
 * written on either side. Copy per design §1 (F1/FR failure states).
 */
@Composable
fun MismatchScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("The codes didn't match.", style = MaterialTheme.typography.headlineMedium,
            textAlign = TextAlign.Center, modifier = Modifier.semantics { heading() })
        StatusIndicator(kind = StatusKind.ERROR, label = "Didn't match")
        Text(
            "This can mean you're pairing with the wrong device — or, rarely, that someone else is " +
                "on your network. If you're not sure, stop and try again in a place you trust.",
            textAlign = TextAlign.Center,
        )
        Button(
            onClick = vm::onRetryFromFailed,
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
            colors = compotePrimaryButtonColors(),
        ) {
            Text("Try again")
        }
    }
}

/**
 * F1 — Timeout / code expired. The visible countdown lives on the Mac (the displayer, §6-C); the
 * phone's job here is just a clean retry. No pin was written.
 */
@Composable
fun ExpiredScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("That code expired.", style = MaterialTheme.typography.headlineMedium,
            textAlign = TextAlign.Center, modifier = Modifier.semantics { heading() })
        // A timeout, not a hard failure — amber (degraded/stir), not red.
        StatusIndicator(kind = StatusKind.DEGRADED, label = "Expired")
        Text(
            "Codes are short-lived on purpose. Show a new code on your Mac, then try again.",
            textAlign = TextAlign.Center,
        )
        Button(
            onClick = vm::onRetryFromFailed,
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
            colors = compotePrimaryButtonColors(),
        ) {
            Text("Try again")
        }
    }
}

/**
 * F3 — This device's identity has changed. NEVER a silent re-TOFU and never a raw TLS error
 * (design §5.3/§7.1). "Forget & pair again" is the ONLY action that mutates the trust store, and
 * only by removing the stale pin before re-pairing.
 */
@Composable
fun IdentityChangedScreen(vm: PairingViewModel) {
    val name = vm.identityChangedName ?: "your Mac"
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("This device's identity has changed.", style = MaterialTheme.typography.headlineMedium,
            textAlign = TextAlign.Center, modifier = Modifier.semantics { heading() })
        StatusIndicator(kind = StatusKind.ERROR, label = "Identity changed")
        Text("You paired with $name before.", textAlign = TextAlign.Center)
        Text(
            "This usually happens after the Mac app is reinstalled or the Mac was reset. Rarely, it " +
                "can mean something is impersonating it. Compote won't reconnect automatically — you " +
                "decide.",
            textAlign = TextAlign.Center,
        )
        Button(
            onClick = vm::onForgetAndPairAgain,
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
            colors = compotePrimaryButtonColors(),
        ) { Text("Forget and pair again") }
        OutlinedButton(
            onClick = vm::onBackToWelcome,
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        ) { Text("Not now") }
    }
}

/**
 * "Connect over USB" affordance. Detects USB-tethering state (re-checked on every ON_RESUME, so
 * toggling it in Settings and returning updates the card + arms the phone's inbound listener). When
 * NOT tethered it deep-links to the OS USB-tethering setting with an HONEST one-liner — Android gives
 * apps no API to enable tethering, so we can only open the setting, never flip it. When tethered it is
 * purely informational (the Mac can now dial the phone over the cable).
 */
@Composable
private fun UsbConnectCard(vm: PairingViewModel) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current
    var state by remember { mutableStateOf<UsbTetherState>(UsbTetherState.Inactive) }

    // Re-detect on ON_RESUME (returning from Settings) and arm/disarm the inbound listener.
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                state = runCatching { detectUsbTether(scanInterfaces()) }.getOrDefault(UsbTetherState.Inactive)
                vm.refreshUsbListener()
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val affordance = usbAffordance(state)
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(affordance.title, style = MaterialTheme.typography.titleMedium)
            Text(affordance.body)
            if (affordance.deepLinkToSettings && affordance.actionLabel != null) {
                Button(
                    onClick = {
                        // Best-effort deep-link: the direct AOSP component first, then the wireless-
                        // settings fallback (OEMs move the toggle around); never crash if neither exists.
                        val opened = runCatching { context.startActivity(tetherSettingsIntent()) }.isSuccess
                        if (!opened) {
                            runCatching { context.startActivity(tetherSettingsFallbackIntent()) }
                        }
                    },
                    modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                ) { Text(affordance.actionLabel) }
            }
        }
    }
}

/** A phone-side network diagnosis for the troubleshooter — what the phone can detect about itself. */
private data class NetDiagnosis(val subnet: String?, val vpnActive: Boolean)

private fun diagnoseNetwork(context: Context): NetDiagnosis {
    val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        ?: return NetDiagnosis(null, false)
    val net = cm.activeNetwork ?: return NetDiagnosis(null, false)
    val caps = cm.getNetworkCapabilities(net)
    val vpn = caps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
    val props = cm.getLinkProperties(net)
    val v4: LinkAddress? = props?.linkAddresses?.firstOrNull { it.address is Inet4Address }
    val subnet = v4?.let {
        val octets = it.address.hostAddress?.split(".") ?: return@let null
        if (octets.size == 4) "${octets[0]}.${octets[1]}.${octets[2]}.x" else it.address.hostAddress
    }
    return NetDiagnosis(subnet, vpn)
}

/**
 * T — Device-not-found troubleshooter. A progressive ladder of DETECTED conditions (§7.1 + the
 * connection doctor §5.7): same-network (shows the phone's detected subnet), VPN detected (only when
 * a VPN transport is up), AP/guest isolation (informational), and add-by-IP as the always-available
 * last rung. QR short-circuits this entire ladder (a scanned endpoint needs no discovery).
 */
@Composable
fun TroubleshooterScreen(vm: PairingViewModel) {
    val context = LocalContext.current
    val diag = remember { diagnoseNetwork(context) }
    var ip by remember { mutableStateOf("") }

    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp).verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Text("Can't see your Mac?", style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.semantics { heading() })

        // Rung 1 — same-network (auto, shows the detected subnet).
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text("Same Wi-Fi network", style = MaterialTheme.typography.titleMedium)
                Text(
                    diag.subnet?.let {
                        "You're on $it. Your Mac must be on the same Wi-Fi — not a different network " +
                            "or Ethernet on another subnet."
                    } ?: "Your phone and Mac must be on the same Wi-Fi network.",
                )
            }
        }

        // Rung 2 — VPN detected (auto, only when a VPN transport is up).
        if (diag.vpnActive) {
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text("A VPN is active", style = MaterialTheme.typography.titleMedium)
                    Text("VPNs usually hide local devices. Turn it off on both devices and retry.")
                    Button(onClick = vm::onTroubleshooterRetry, modifier = Modifier.heightIn(min = 48.dp)) {
                        Text("Retry after disabling")
                    }
                }
            }
        }

        // Rung 3 — Connect over USB (a wired path that works with NO Wi-Fi / on hostile networks).
        UsbConnectCard(vm)

        // Rung 4 — AP / guest isolation (explain).
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Text("Guest or public Wi-Fi", style = MaterialTheme.typography.titleMedium)
                Text(
                    "Some networks — guest Wi-Fi, hotels, offices — stop devices from seeing each " +
                        "other. Try a home network, or use the code from the same room.",
                )
            }
        }

        // Rung 4 — add by IP (last rung; always-available manual path §5.2/§5.5).
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Still stuck? Add by address", style = MaterialTheme.typography.titleMedium)
                Text("Type your Mac's address (shown on the Mac's onboarding window).")
                OutlinedTextField(
                    value = ip,
                    onValueChange = { ip = it },
                    label = { Text("IP address[:port]") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Button(
                    onClick = { vm.onConnectByAddress(ip) },
                    enabled = ip.isNotBlank(),
                    modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                    colors = compotePrimaryButtonColors(),
                ) { Text("Connect") }
            }
        }

        Text("Tip: if you can scan the QR on your Mac, that skips all of this.",
            style = MaterialTheme.typography.bodySmall)
        TextButton(onClick = vm::onBackToWelcome) { Text("Back") }
    }
}

/** DEBUG route: pick a loopback outcome to drive a specific failure/recovery path on-device. */
@Composable
fun DevScenariosScreen(vm: PairingViewModel) {
    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp).verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text("Developer: pairing scenarios", style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.semantics { heading() })
        Text("Drives the in-process loopback responder into each failure/recovery path.",
            style = MaterialTheme.typography.bodyMedium)
        // QR path scenarios: a valid `compote://pair?...` is built from the responder's identity and
        // fed to the SAME parse→dial path as a real scan (only the camera bitmap decode is bypassed).
        Button(
            onClick = { vm.startQrScenario(mismatch = false) },
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        ) { Text("Scenario: QR happy path") }
        Button(
            onClick = { vm.startQrScenario(mismatch = true) },
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        ) { Text("Scenario: QR fingerprint mismatch") }
        Button(
            onClick = { vm.startScenario(LoopbackOutcome.REJECT) },
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        ) { Text("Scenario: peer rejects (FR)") }
        Button(
            onClick = { vm.startScenario(LoopbackOutcome.TIMEOUT) },
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        ) { Text("Scenario: timeout (F1)") }
        Button(
            onClick = { vm.startScenario(LoopbackOutcome.IDENTITY_CHANGED) },
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        ) { Text("Scenario: identity changed (F3)") }
        Button(
            onClick = { vm.startScenario(LoopbackOutcome.NO_PEER) },
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        ) { Text("Scenario: no peer (T)") }
        TextButton(onClick = vm::onBackToWelcome) { Text("Back") }
    }
}

/** A7 — Paired! Just pinned: shows the LIVE state, Continue (→ permission hub), Disconnect, Forget. */
@Composable
fun PairedScreen(vm: PairingViewModel) = ConnectedDeviceScreen(vm, showContinue = true)

/**
 * Known-device / relaunch landing (task §1). Reached WITHOUT re-running onboarding when a device is
 * already remembered; the VM has kicked an auto-reconnect (discover → `.ready`-dial). Shows the
 * remembered device immediately (offline until the reconnect lands), plus Reconnect (when offline),
 * Disconnect (while live), and Forget. No "Continue" — the permission hub is a first-pair step.
 */
@Composable
fun KnownDeviceScreen(vm: PairingViewModel) = ConnectedDeviceScreen(vm, showContinue = false)

/**
 * Shared connected-device body for the post-pair (A7) and relaunch known-device screens. Live status
 * (CONNECTED → "Connected"; CONNECTING → "Reconnecting"; else "Paired · offline"), never color-alone
 * (§3). Steady-state affordances (task §3): **Disconnect** (live-link only, keeps the pin) and
 * **Reconnect** (offline only) are mutually exclusive by state; **Forget this device** is always
 * available and is the ONLY action that unpairs (confirm dialog → unpin + clear roster → onboarding).
 */
@Composable
private fun ConnectedDeviceScreen(vm: PairingViewModel, showContinue: Boolean) {
    val peer = vm.pairedWith ?: "your Mac"
    var confirmDisconnect by remember { mutableStateOf(false) }
    var confirmForget by remember { mutableStateOf(false) }
    val connected = vm.connectionState == ConnectionState.CONNECTED
    val connecting = vm.connectionState == ConnectionState.CONNECTING
    val offline = showReconnect(vm.connectionState)

    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Text("Paired", style = MaterialTheme.typography.headlineMedium,
            modifier = Modifier.semantics { heading() })
        // The locked status system (task §2): green CONNECTED, amber CONNECTING/reconnecting, gray
        // OFFLINE — via [StatusIndicator]'s glyph + color + text label (never color-alone).
        val kind = when {
            connected -> StatusKind.CONNECTED
            connecting -> StatusKind.CONNECTING
            else -> StatusKind.OFFLINE
        }
        val statusLabel = when {
            connected -> "Connected"
            connecting -> "Reconnecting"
            // Post-pair keeps the generic "Paired · offline"; the relaunch known-device screen names
            // the remembered device ("<name> · offline", task §1). Both mean paired-but-not-connected.
            showContinue -> "Paired · offline"
            else -> "$peer · offline"
        }
        StatusIndicator(kind = kind, label = statusLabel)
        // State-aware body copy so a non-technical user understands each state (task §2).
        Text(connectedBodyCopy(kind, peer), textAlign = TextAlign.Center)
        if (showContinue) {
            Button(
                onClick = vm::onContinueFromPaired,
                modifier = Modifier.heightIn(min = 48.dp),
                colors = compotePrimaryButtonColors(),
            ) {
                Text("Continue")
            }
        }
        // Reconnect: re-run the discover→`.ready`-dial reconnect. Offered only when offline.
        if (offline) {
            Button(
                onClick = vm::onReconnect,
                modifier = Modifier.heightIn(min = 48.dp),
                colors = compotePrimaryButtonColors(),
            ) {
                Text("Reconnect")
            }
        }
        // Send clipboard to Mac — the manual (always-works-while-foreground) path for Android's
        // foreground-only clipboard limit. Offered only while connected AND clipboard is enabled.
        if (vm.clipboardShareAvailable) {
            Button(
                onClick = vm::sendClipboardToMac,
                modifier = Modifier.heightIn(min = 48.dp),
            ) { Text("Send clipboard to Mac") }
        }
        // Send file to Mac — an ACTION_OPEN_DOCUMENT pick streamed over the session. Offered only while
        // connected AND the Files capability is enabled. (The app is also a share target; see
        // ShareReceiverActivity.) The result URI is handed to the VM which offers + streams it off-main.
        val filePicker = rememberLauncherForActivityResult(
            ActivityResultContracts.OpenDocument(),
        ) { uri -> if (uri != null) vm.sendFileToMac(uri) }
        if (vm.filesShareAvailable) {
            Button(
                onClick = { runCatching { filePicker.launch(arrayOf("*/*")) } },
                modifier = Modifier.heightIn(min = 48.dp),
            ) { Text("Send file to Mac") }
        }
        // Live transfer progress (incoming + outgoing) with a per-row cancel.
        FileTransfersList(
            transfers = vm.fileTransfers,
            onCancel = vm::cancelFileTransfer,
            onClearFinished = vm::clearFinishedTransfers,
        )
        // Disconnect ends the live session but STAYS paired (distinct from Forget). Live-link only.
        if (connected || connecting) {
            OutlinedButton(
                onClick = { confirmDisconnect = true },
                modifier = Modifier.heightIn(min = 48.dp),
            ) { Text("Disconnect") }
        }
        // Devices — the on-demand Known Devices list (mirrors the Mac's always-visible device view).
        TextButton(
            onClick = vm::openKnownDevices,
            modifier = Modifier.heightIn(min = 48.dp),
        ) { Text("Devices") }
        // Features & Permissions — the per-capability control center (also in Settings).
        TextButton(
            onClick = vm::openFeatures,
            modifier = Modifier.heightIn(min = 48.dp),
        ) { Text("Features & Permissions") }
        // Forget unpairs (removes the pin + roster). Always available; the destructive last resort.
        TextButton(
            onClick = { confirmForget = true },
            modifier = Modifier.heightIn(min = 48.dp),
        ) { Text("Forget this device") }
    }

    if (confirmDisconnect) {
        AlertDialog(
            onDismissRequest = { confirmDisconnect = false },
            title = { Text("Disconnect from $peer?") },
            text = {
                Text("This ends the live connection but keeps $peer paired — you can reconnect " +
                    "without pairing again.")
            },
            confirmButton = {
                TextButton(onClick = { confirmDisconnect = false; vm.onDisconnect() }) {
                    Text("Disconnect")
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmDisconnect = false }) { Text("Cancel") }
            },
        )
    }

    if (confirmForget) {
        AlertDialog(
            onDismissRequest = { confirmForget = false },
            title = { Text("Forget $peer?") },
            text = {
                Text("This unpairs $peer and removes its saved trust from this phone. You'll have to " +
                    "pair again to reconnect.")
            },
            confirmButton = {
                TextButton(onClick = { confirmForget = false; vm.onForget() }) { Text("Forget") }
            },
            dismissButton = {
                TextButton(onClick = { confirmForget = false }) { Text("Cancel") }
            },
        )
    }
}

/**
 * The live file-transfer list on the Connected screen: one row per transfer with a direction label, a
 * byte-count progress bar, a text status, and a Cancel affordance while [FileStatus.ACTIVE]. Finished
 * rows stay until "Clear finished" so the user sees the outcome. Empty → renders nothing.
 */
@Composable
private fun FileTransfersList(
    transfers: List<FileTransferInfo>,
    onCancel: (String) -> Unit,
    onClearFinished: () -> Unit,
) {
    if (transfers.isEmpty()) return
    Column(
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        transfers.forEach { t ->
            val dir = if (t.direction == FileDirection.INCOMING) "Receiving" else "Sending"
            val statusLabel = when (t.status) {
                FileStatus.ACTIVE -> "$dir…"
                FileStatus.COMPLETED -> if (t.direction == FileDirection.INCOMING) "Saved to Downloads" else "Sent"
                FileStatus.CANCELLED -> "Cancelled"
                FileStatus.FAILED -> "Failed"
            }
            Card(Modifier.fillMaxWidth()) {
                Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(t.name, style = MaterialTheme.typography.titleSmall)
                    if (t.status == FileStatus.ACTIVE && t.total > 0) {
                        val fraction = (t.bytes.toFloat() / t.total.toFloat()).coerceIn(0f, 1f)
                        LinearProgressIndicator(
                            progress = { fraction },
                            modifier = Modifier.fillMaxWidth(),
                        )
                    }
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            "$statusLabel  ${formatBytes(t.bytes)} / ${formatBytes(t.total)}",
                            style = MaterialTheme.typography.bodySmall,
                            modifier = Modifier.weight(1f),
                        )
                        if (t.status == FileStatus.ACTIVE) {
                            TextButton(
                                onClick = { onCancel(t.id) },
                                modifier = Modifier.heightIn(min = 48.dp),
                            ) { Text("Cancel") }
                        }
                    }
                }
            }
        }
        if (transfers.any { it.status != FileStatus.ACTIVE }) {
            TextButton(onClick = onClearFinished, modifier = Modifier.heightIn(min = 48.dp)) {
                Text("Clear finished")
            }
        }
    }
}

/** Human-readable byte count (B / KB / MB / GB), 1 decimal above KB. Display-only. */
private fun formatBytes(bytes: Long): String {
    if (bytes < 1024) return "$bytes B"
    val units = listOf("KB", "MB", "GB", "TB")
    var value = bytes.toDouble() / 1024
    var i = 0
    while (value >= 1024 && i < units.size - 1) { value /= 1024; i++ }
    return String.format("%.1f %s", value, units[i])
}

/**
 * The SAS 6-digit code on its own OPAQUE, high-contrast container (design §1.2): brand color never
 * tints it, the Seam is forbidden here, and text is `onSurface` (~15:1). Light uses
 * `surfaceContainerLowest`, dark a raised opaque `surfaceContainerHigh`. JetBrains Mono tabular so
 * the digits read byte-identical to the Mac during a compare.
 */
@Composable
private fun SasCodeCard(code: String, digitByDigit: String) {
    val scheme = MaterialTheme.colorScheme
    val container = if (isSystemInDarkTheme()) scheme.surfaceContainerHigh else scheme.surfaceContainerLowest
    Surface(
        color = container,
        contentColor = scheme.onSurface,
        shape = RoundedCornerShape(20.dp), // xl — the SAS/QR container radius (§3.1)
    ) {
        Text(
            code,
            style = CompoteSasCodeStyle,
            color = scheme.onSurface,
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 24.dp, vertical = 24.dp)
                .semantics { contentDescription = digitByDigit },
        )
    }
}

/** The connection/pairing status states (design "DECISION" §3). Each ships a distinct glyph. */
enum class StatusKind { CONNECTED, OFFLINE, CONNECTING, DEGRADED, ERROR }

/**
 * State-aware body copy for the connected / known-device screen (task §2). The status glyph + color
 * (green connected / amber reconnecting / gray offline) carry the state visually; this gives each
 * state a distinct, honest sentence a non-technical user can read — connected reassures it stays
 * automatic, reconnecting names the attempt, and offline is honest and points at the Reconnect
 * button. Pure so the per-state copy is unit-lockable.
 */
internal fun connectedBodyCopy(kind: StatusKind, peer: String): String = when (kind) {
    StatusKind.CONNECTED ->
        "Paired with $peer. From now on they'll reconnect automatically — you won't have to do this again."
    StatusKind.CONNECTING ->
        "Reconnecting to $peer…"
    StatusKind.OFFLINE ->
        "Right now $peer is offline. Compote reconnects automatically when it's back — or tap Reconnect to try now."
    StatusKind.DEGRADED, StatusKind.ERROR ->
        "Paired with $peer."
}

/**
 * A status indicator in the fully-neutral glass language: a distinct **glyph** (shape) + a colored
 * dot + a **text label**, so the state is never signalled by color alone (design §3 "never
 * color-alone"). Colors come from [CompoteTheme.status] (green/gray/amber/red, contrast-checked per
 * theme). The whole indicator merges into one a11y node reading the label.
 */
@Composable
internal fun StatusIndicator(kind: StatusKind, label: String) {
    val status = CompoteTheme.status
    val (color, dot) = when (kind) {
        StatusKind.CONNECTED -> status.connected to status.connectedDot
        StatusKind.OFFLINE -> status.offline to status.offlineDot
        StatusKind.CONNECTING -> status.amber to status.amberDot
        StatusKind.DEGRADED -> status.amber to status.amberDot
        StatusKind.ERROR -> status.error to status.errorDot
    }
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        modifier = Modifier.semantics(mergeDescendants = true) { contentDescription = label },
    ) {
        Canvas(Modifier.size(22.dp)) { drawStatusGlyph(kind, color, dot) }
        Text(label, style = MaterialTheme.typography.titleMedium, color = color)
    }
}

/** Draws the distinct per-state glyph (check / pause / arc / triangle / cross). */
private fun androidx.compose.ui.graphics.drawscope.DrawScope.drawStatusGlyph(
    kind: StatusKind,
    color: Color,
    dot: Color,
) {
    val s = size.minDimension
    val stroke = Stroke(width = s * 0.11f, cap = StrokeCap.Round, join = StrokeJoin.Round)
    when (kind) {
        StatusKind.CONNECTED -> {
            drawCircle(color = dot, radius = s / 2f)
            val check = Path().apply {
                moveTo(s * 0.28f, s * 0.52f)
                lineTo(s * 0.44f, s * 0.68f)
                lineTo(s * 0.74f, s * 0.34f)
            }
            drawPath(check, color = Color.White, style = stroke)
        }
        StatusKind.OFFLINE -> {
            drawCircle(color = color, radius = s / 2f - s * 0.055f, style = stroke)
            drawRoundRect(
                color = color,
                topLeft = Offset(s * 0.36f, s * 0.34f),
                size = Size(s * 0.09f, s * 0.32f),
            )
            drawRoundRect(
                color = color,
                topLeft = Offset(s * 0.55f, s * 0.34f),
                size = Size(s * 0.09f, s * 0.32f),
            )
        }
        StatusKind.CONNECTING -> {
            drawArc(
                color = color,
                startAngle = -90f,
                sweepAngle = 270f,
                useCenter = false,
                topLeft = Offset(s * 0.12f, s * 0.12f),
                size = Size(s * 0.76f, s * 0.76f),
                style = stroke,
            )
        }
        StatusKind.DEGRADED -> {
            val tri = Path().apply {
                moveTo(s * 0.5f, s * 0.16f)
                lineTo(s * 0.86f, s * 0.82f)
                lineTo(s * 0.14f, s * 0.82f)
                close()
            }
            drawPath(tri, color = color, style = stroke)
            drawRoundRect(
                color = color,
                topLeft = Offset(s * 0.455f, s * 0.42f),
                size = Size(s * 0.09f, s * 0.20f),
            )
            drawCircle(color = color, radius = s * 0.05f, center = Offset(s * 0.5f, s * 0.70f))
        }
        StatusKind.ERROR -> {
            drawCircle(color = dot, radius = s / 2f)
            drawLine(
                color = Color.White,
                start = Offset(s * 0.34f, s * 0.34f),
                end = Offset(s * 0.66f, s * 0.66f),
                strokeWidth = s * 0.11f,
                cap = StrokeCap.Round,
            )
            drawLine(
                color = Color.White,
                start = Offset(s * 0.66f, s * 0.34f),
                end = Offset(s * 0.34f, s * 0.66f),
                strokeWidth = s * 0.11f,
                cap = StrokeCap.Round,
            )
        }
    }
}

// ---- A8 permission status hub ------------------------------------------------------------------

/** Live system read: are notifications (POST_NOTIFICATIONS on 13+) currently enabled for this app? */
private fun notificationsEnabled(context: Context): Boolean =
    NotificationManagerCompat.from(context).areNotificationsEnabled()

/** Live system read: is the app exempt from battery optimization (the "reliability" opt-in)? */
private fun ignoringBatteryOptimizations(context: Context): Boolean {
    val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return false
    return pm.isIgnoringBatteryOptimizations(context.packageName)
}

/** Opens this app's system notification settings (pre-13, or to recover a revoked grant). */
private fun openAppNotificationSettings(context: Context) {
    val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
        .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
    runCatching { context.startActivity(intent) }.onFailure { openAppDetails(context) }
}

/** Opens the battery-optimization settings list so the user can exempt Compote (optional, §7.4). */
private fun openBatteryOptimizationSettings(context: Context) {
    val intent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
    try {
        context.startActivity(intent)
    } catch (e: ActivityNotFoundException) {
        openAppDetails(context)
    }
}

private fun openAppDetails(context: Context) {
    runCatching {
        context.startActivity(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${context.packageName}")),
        )
    }
}

private fun statusLabel(status: PermStatus): String = when (status) {
    PermStatus.GRANTED -> "Granted"
    PermStatus.NOT_YET -> "Not yet"
    PermStatus.OPTIONAL -> "Optional"
    PermStatus.REVOKED -> "Revoked"
}

/** A text-labeled status chip (never color alone, §7.9): the label itself carries the meaning. */
@Composable
private fun StatusChip(status: PermStatus) {
    val scheme = MaterialTheme.colorScheme
    val (bg, fg) = when (status) {
        PermStatus.GRANTED -> scheme.primaryContainer to scheme.onPrimaryContainer
        PermStatus.REVOKED -> scheme.errorContainer to scheme.onErrorContainer
        PermStatus.NOT_YET, PermStatus.OPTIONAL -> scheme.surfaceVariant to scheme.onSurfaceVariant
    }
    Surface(color = bg, contentColor = fg, shape = RoundedCornerShape(50)) {
        Text(
            statusLabel(status),
            style = MaterialTheme.typography.labelMedium,
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp),
        )
    }
}

/** One feature row: title, subtitle, live status chip, and (when actionable) a "Turn on" affordance. */
@Composable
private fun FeatureRow(
    title: String,
    subtitle: String,
    status: PermStatus,
    onAction: (() -> Unit)? = null,
) {
    Card(Modifier.fillMaxWidth().semantics { contentDescription = "$title, ${statusLabel(status)}" }) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(title, style = MaterialTheme.typography.titleMedium, modifier = Modifier.weight(1f))
                StatusChip(status)
            }
            Text(subtitle, style = MaterialTheme.typography.bodyMedium)
            if (onAction != null && status != PermStatus.GRANTED) {
                OutlinedButton(
                    onClick = onAction,
                    modifier = Modifier.heightIn(min = 48.dp),
                ) { Text("Turn on") }
            }
        }
    }
}

/**
 * A8 — Permission status hub (resumable grant-at-first-use, §7.3/§7.4). A HUB, not a gate: everything
 * is skippable ("Done for now"), and each row's chip reflects the LIVE system grant state — re-read
 * on every ON_RESUME via [LocalLifecycleOwner], so a revoke made in system settings surfaces as
 * REVOKED (or NOT_YET) the moment the user returns. Discipline: only the notifications row front-loads
 * a real runtime ask; SMS is status-only (grant-at-first-use later); battery/ping is already granted;
 * reliability is an optional deep-link. No scary permission is requested here that pairing didn't need.
 */
@Composable
fun PermissionHubScreen(vm: PairingViewModel) {
    val context = LocalContext.current
    val lifecycleOwner = LocalLifecycleOwner.current

    // Live, re-checkable system state. Seeded now and refreshed on every ON_RESUME below.
    var notifEnabled by remember { mutableStateOf(notificationsEnabled(context)) }
    var batteryExempt by remember { mutableStateOf(ignoringBatteryOptimizations(context)) }

    val notifLauncher = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        vm.noteNotificationsGranted(granted)
        notifEnabled = notificationsEnabled(context)
    }

    // Re-check-on-resume: returning from a system-settings revoke/grant flips the chips live.
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_RESUME) {
                notifEnabled = notificationsEnabled(context)
                batteryExempt = ignoringBatteryOptimizations(context)
                // Sticky-remember an observed grant so a later revoke reads back as REVOKED, not NOT_YET.
                vm.noteNotificationsGranted(notifEnabled)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    val notifStatus = notificationStatus(notifEnabled, vm.notificationsEverGranted)
    val batteryStatus = batteryOptStatus(batteryExempt)

    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp).verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Text("You're connected", style = MaterialTheme.typography.headlineMedium,
            modifier = Modifier.semantics { heading() })
        Text("Turn on features when you want them.", style = MaterialTheme.typography.bodyLarge)

        // Notifications on Mac — the ONLY row that front-loads a real runtime ask (POST_NOTIFICATIONS,
        // 13+). Revoked / pre-13 recovery routes to the app's notification settings instead.
        FeatureRow(
            title = "Notifications on Mac",
            subtitle = "Shown only on your paired Mac, LAN-only.",
            status = notifStatus,
            onAction = {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                    notifStatus == PermStatus.NOT_YET
                ) {
                    notifLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                } else {
                    openAppNotificationSettings(context)
                }
            },
        )

        // Messages (SMS) — status-only. NOT requested here; it's grant-at-first-use later (§7.3).
        FeatureRow(
            title = "Messages (SMS)",
            subtitle = "Set up when first used.",
            status = PermStatus.NOT_YET,
            onAction = null,
        )

        // Battery & ping — no runtime permission; always granted.
        FeatureRow(
            title = "Battery & ping",
            subtitle = "See your phone's battery on the Mac. No extra permission needed.",
            status = PermStatus.GRANTED,
            onAction = null,
        )

        // Reliability (battery optimization) — optional deep-link; never blocks.
        FeatureRow(
            title = "Reliability",
            subtitle = "Exempt Compote from battery optimization so it stays connected in the background.",
            status = batteryStatus,
            onAction = { openBatteryOptimizationSettings(context) },
        )

        Button(
            onClick = vm::onDonePermissionHub,
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
            colors = compotePrimaryButtonColors(),
        ) { Text("Done for now") }
    }
}
