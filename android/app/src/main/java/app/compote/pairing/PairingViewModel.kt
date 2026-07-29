package app.compote.pairing

import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.compote.transport.PairingResult
import app.compote.transport.PendingPairing
import java.util.concurrent.Executors

/** The screens of the pairing flow (plus the debug self-test route). */
enum class PairingScreen { WELCOME, QR_STUB, DISCOVERING, SAS_CONFIRM, WAITING, PAIRED, SELF_TEST }

/** A discovered peer row for D1. */
data class FoundDevice(val name: String, val subtitle: String)

/**
 * Drives the pairing flow against the in-process [LoopbackPairing] responder. All socket / pairing
 * I/O runs on a background executor; Compose state is only mutated back on the main thread. The
 * flow never fakes success: [PairingScreen.PAIRED] is reached only on a real `PINNED` result from
 * both-sided confirmation, reflected via [pairedWith].
 */
class PairingViewModel {
    var screen by mutableStateOf(PairingScreen.WELCOME)
        private set
    var foundDevices by mutableStateOf<List<FoundDevice>>(emptyList())
        private set
    var sasCode by mutableStateOf<String?>(null)
        private set
    var pairedWith by mutableStateOf<String?>(null)
        private set

    private val io = Executors.newSingleThreadExecutor { r -> Thread(r, "pairing-io").apply { isDaemon = true } }
    private val main = Handler(Looper.getMainLooper())

    private var loopback: LoopbackPairing? = null
    private var pending: PendingPairing? = null

    private fun onMain(block: () -> Unit) = main.post(block)

    fun onScanQr() { screen = PairingScreen.QR_STUB }

    fun onEnterCodeInstead() {
        screen = PairingScreen.DISCOVERING
        foundDevices = emptyList()
        val harness = LoopbackPairing()
        loopback = harness
        io.execute {
            harness.startResponder()
            onMain { foundDevices = listOf(FoundDevice(harness.macName, "on this network")) }
        }
    }

    fun onDeviceTapped() {
        val harness = loopback ?: return
        io.execute {
            val p = harness.connectInitiator()
            pending = p
            onMain {
                sasCode = p.sasCode
                screen = PairingScreen.SAS_CONFIRM
            }
        }
    }

    fun onConfirm() {
        val p = pending ?: return
        screen = PairingScreen.WAITING
        io.execute {
            val result = p.confirm()
            onMain {
                if (result == PairingResult.PINNED) {
                    pairedWith = loopback?.macName
                    screen = PairingScreen.PAIRED
                } else {
                    // Task 2 refines the failure states; for now fall back to the entry screen.
                    reset()
                }
            }
        }
    }

    fun onReject() {
        val p = pending
        io.execute { runCatching { p?.reject() } }
        reset()
    }

    fun onContinueFromPaired() = reset()

    fun onOpenSelfTest() { screen = PairingScreen.SELF_TEST }

    fun onBackToWelcome() = reset()

    private fun reset() {
        runCatching { loopback?.close() }
        loopback = null
        pending = null
        sasCode = null
        pairedWith = null
        foundDevices = emptyList()
        screen = PairingScreen.WELCOME
    }
}
