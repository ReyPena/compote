package app.compote

import android.os.Bundle
import android.util.Log
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import app.compote.ui.theme.CompoteTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.lifecycle.viewmodel.compose.viewModel
import app.compote.session.ClipboardBridge
import app.compote.session.ContactsBridge
import app.compote.session.FileTransferBridge
import app.compote.session.PhotoBridge
import app.compote.session.smsSupport
import app.compote.settings.AppearanceScreen
import app.compote.settings.FeaturesScreen
import app.compote.settings.SettingsMenuScreen
import app.compote.settings.ThemePref
import app.compote.settings.ThemePreferenceStore
import app.compote.pairing.CameraPrimingScreen
import app.compote.pairing.DevScenariosScreen
import app.compote.pairing.DiscoveringScreen
import app.compote.pairing.ExpiredScreen
import app.compote.pairing.IdentityChangedScreen
import app.compote.pairing.KnownDeviceScreen
import app.compote.pairing.KnownDevicesScreen
import app.compote.pairing.MismatchScreen
import app.compote.pairing.PairedScreen
import app.compote.pairing.PairingFailedScreen
import app.compote.pairing.PairingScreen
import app.compote.pairing.PermissionHubScreen
import app.compote.pairing.PairingViewModel
import app.compote.pairing.QrPairingScreen
import app.compote.pairing.QrScannerScreen
import app.compote.pairing.SasConfirmScreen
import app.compote.pairing.TroubleshooterScreen
import app.compote.pairing.WaitingScreen
import app.compote.pairing.WelcomeScreen
import kotlin.concurrent.thread

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Bind the clipboard bridge to the process ClipboardManager once. Foreground/background below
        // drive the Android-10+ read/modify window (best-effort inbound apply + the clip listener).
        ClipboardBridge.init(this)
        // Build the file-transfer controller (staging dir in app cache + MediaStore/Downloads store)
        // before the VM is created so it can subscribe to progress snapshots and route inbound offers.
        FileTransferBridge.init(this)
        // Build the photos controller (MediaStore source; originals reuse the file engine) before the
        // VM is created so it can route inbound library/thumbnail/download requests.
        PhotoBridge.init(this)
        // Build the contacts controller (ContactsContract source) before the VM is created so it can
        // route inbound browse/search/detail requests. Read-only; not flavor-gated (READ_CONTACTS is
        // not a Play-restricted permission), so it ships in both flavors.
        ContactsBridge.init(this)
        // Build the SMS controller/bridge (content://sms + SmsManager) via the flavor seam before the VM
        // is created so it can register the plugin + route inbound Sms* requests. A no-op in `play`.
        smsSupport.init(this)
        setContent {
            val context = LocalContext.current
            val store = remember { ThemePreferenceStore(context) }
            var themePref by remember { mutableStateOf(store.load()) }
            var showSettings by remember { mutableStateOf(false) }
            var showAppearance by remember { mutableStateOf(false) }
            val darkTheme = when (themePref) {
                ThemePref.LIGHT -> false
                ThemePref.DARK -> true
                ThemePref.SYSTEM -> isSystemInDarkTheme()
            }
            CompoteTheme(darkTheme = darkTheme) {
                Surface(modifier = Modifier.fillMaxSize()) {
                    val vm: PairingViewModel = viewModel()
                    when {
                        showAppearance -> AppearanceScreen(
                            current = themePref,
                            onSelect = { pref -> themePref = pref; store.save(pref) },
                            onBack = { showAppearance = false },
                        )
                        // Known Devices: the on-demand list of the saved/paired Mac(s) + live state,
                        // reachable from Welcome (when remembered) and the connected / known-device
                        // screen. Tapping a row opens the existing known-device detail (returns here).
                        vm.showKnownDevices -> KnownDevicesScreen(
                            vm,
                            onBack = { vm.closeKnownDevices() },
                            onOpenDevice = { vm.closeKnownDevices() },
                        )
                        // Features & Permissions: reachable from Settings, the Connected screen, and a
                        // Mac-triggered CapabilityRequest (vm.showFeatures). Back returns to origin.
                        vm.showFeatures -> FeaturesScreen(vm, onBack = { vm.closeFeatures() })
                        // Settings-menu papercut fix: KEEP showSettings set when opening Appearance /
                        // Features so their Back (which clears only their own flag) falls back to the
                        // Settings menu — not all the way to Welcome. Appearance + vm.showFeatures both
                        // take precedence over showSettings in this `when`, so the sub-screen shows on
                        // top and closing it reveals the menu again.
                        showSettings -> SettingsMenuScreen(
                            onAppearance = { showAppearance = true },
                            onFeatures = { vm.openFeatures() },
                            onBack = { showSettings = false },
                        )
                        else -> {
                        when (vm.screen) {
                            PairingScreen.WELCOME -> WelcomeScreen(vm, onOpenSettings = { showSettings = true })
                            PairingScreen.CAMERA_PRIMING -> CameraPrimingScreen(vm)
                            PairingScreen.QR_SCANNER -> QrScannerScreen(vm)
                            PairingScreen.QR_PAIRING -> QrPairingScreen(vm)
                            PairingScreen.DISCOVERING -> DiscoveringScreen(vm)
                            PairingScreen.SAS_CONFIRM -> SasConfirmScreen(vm)
                            PairingScreen.WAITING -> WaitingScreen(vm)
                            PairingScreen.PAIRED -> PairedScreen(vm)
                            PairingScreen.KNOWN_DEVICE -> KnownDeviceScreen(vm)
                            PairingScreen.PERMISSION_HUB -> PermissionHubScreen(vm)
                            PairingScreen.TROUBLESHOOTER -> TroubleshooterScreen(vm)
                            PairingScreen.FAILED_MISMATCH -> MismatchScreen(vm)
                            PairingScreen.FAILED_EXPIRED -> ExpiredScreen(vm)
                            PairingScreen.FAILED_IDENTITY -> IdentityChangedScreen(vm)
                            PairingScreen.FAILED -> PairingFailedScreen(vm)
                            PairingScreen.DEV_SCENARIOS -> DevScenariosScreen(vm)
                            PairingScreen.SELF_TEST -> SelfTestScreen(onBack = vm::onBackToWelcome)
                        }
                        }
                    }
                }
            }
        }
    }

    // Clipboard on Android 10+ may only be read/modified while foreground: flush any stashed inbound
    // value and (subject to the capability + connection gate) start the outbound clip listener here.
    override fun onResume() {
        super.onResume()
        ClipboardBridge.onForeground()
    }

    override fun onPause() {
        super.onPause()
        ClipboardBridge.onBackground()
    }
}

private const val TRANSPORT_LOG_TAG = "TransportSelfTest"

@Composable
fun SelfTestScreen(onBack: () -> Unit) {
    var result by remember { mutableStateOf<SelfTestResult?>(null) }
    var transportResult by remember { mutableStateOf<TransportSelfTestResult?>(null) }
    var transportRunning by remember { mutableStateOf(false) }

    Column(
        modifier = Modifier.fillMaxSize().padding(24.dp).verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(text = "Compote Self-Test", style = MaterialTheme.typography.headlineSmall)
        Button(onClick = { result = SelfTest.run() }) {
            Text("Run self-test")
        }
        result?.let { r ->
            Text(text = if (r.passed) "SELF-TEST: PASS" else "SELF-TEST: FAIL",
                 style = MaterialTheme.typography.titleMedium)
            r.lines.forEach { line -> Text(text = line) }
        }

        Button(
            enabled = !transportRunning,
            onClick = {
                transportRunning = true
                // Real socket I/O (TLS handshake) — must run off the main thread or
                // NetworkOnMainThreadException is thrown.
                thread(name = "transport-selftest-ui-trigger") {
                    val r = TransportSelfTest.run()
                    Log.i(TRANSPORT_LOG_TAG, if (r.passed) "TRANSPORT: PASS" else "TRANSPORT: FAIL")
                    r.lines.forEach { line -> Log.i(TRANSPORT_LOG_TAG, line) }
                    transportResult = r
                    transportRunning = false
                }
            },
        ) {
            Text(if (transportRunning) "Running transport self-test..." else "Run transport self-test")
        }
        transportResult?.let { r ->
            Text(text = if (r.passed) "TRANSPORT: PASS" else "TRANSPORT: FAIL",
                 style = MaterialTheme.typography.titleMedium)
            r.lines.forEach { line -> Text(text = line) }
        }
        TextButton(onClick = onBack) { Text("Back to pairing") }
    }
}
