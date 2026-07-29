package app.compote.pairing

import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.ViewModel
import app.compote.transport.PairingResult
import app.compote.transport.PendingPairing
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** The screens of the pairing flow (plus the debug self-test route). */
enum class PairingScreen { WELCOME, QR_STUB, DISCOVERING, SAS_CONFIRM, WAITING, PAIRED, FAILED, SELF_TEST }

/** A discovered peer row for D1. */
data class FoundDevice(val name: String, val subtitle: String)

/**
 * Drives the pairing flow against the in-process [LoopbackPairing] responder. All socket / pairing
 * I/O runs on a single-thread background executor; Compose state is only mutated back on the main
 * thread. The single-thread executor also SERIALIZES pairing work and teardown so a socket is never
 * used and closed concurrently (reject/cancel writes complete or are cleanly abandoned before
 * `close()` runs). The flow never fakes success: [PairingScreen.PAIRED] is reached only on a real
 * `PINNED` result; any thrown exception or non-PINNED result routes to [PairingScreen.FAILED].
 *
 * Owned by the Android lifecycle: [onCleared] shuts the executor down and tears the loopback harness
 * down, so a rotation-recreated VM never orphans a background pairing or leaks the harness.
 */
class PairingViewModel : ViewModel() {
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

    private fun failToFailed() = onMain { screen = PairingScreen.FAILED }

    fun onScanQr() { screen = PairingScreen.QR_STUB }

    fun onEnterCodeInstead() {
        screen = PairingScreen.DISCOVERING
        foundDevices = emptyList()
        val harness = LoopbackPairing()
        loopback = harness
        io.execute {
            try {
                harness.startResponder()
                onMain { foundDevices = listOf(FoundDevice(harness.macName, "on this network")) }
            } catch (t: Throwable) {
                failToFailed()
            }
        }
    }

    fun onDeviceTapped() {
        val harness = loopback ?: return
        io.execute {
            try {
                val p = harness.connectInitiator()
                pending = p
                onMain {
                    sasCode = p.sasCode
                    screen = PairingScreen.SAS_CONFIRM
                }
            } catch (t: Throwable) {
                failToFailed()
            }
        }
    }

    fun onConfirm() {
        val p = pending ?: return
        screen = PairingScreen.WAITING
        io.execute {
            try {
                val result = p.confirm()
                onMain {
                    if (result == PairingResult.PINNED) {
                        pairedWith = loopback?.macName
                        screen = PairingScreen.PAIRED
                    } else {
                        // Non-PINNED (peer rejected / protocol error). Task 2 refines F1/FR/F3.
                        screen = PairingScreen.FAILED
                    }
                }
            } catch (t: Throwable) {
                failToFailed()
            }
        }
    }

    /** User rejected on S1: send the reject, THEN tear down — on the same io thread (serialized). */
    fun onReject() {
        val p = pending
        val h = loopback
        loopback = null
        pending = null
        resetStateToWelcome()
        io.execute {
            runCatching { p?.reject() } // write reject before closing the socket underneath it
            runCatching { h?.close() }
        }
    }

    /** Cancel from D1 / S2 / QR stub: tear down on the io thread AFTER any in-flight work drains. */
    fun onBackToWelcome() {
        val h = loopback
        loopback = null
        pending = null
        resetStateToWelcome()
        io.execute { runCatching { h?.close() } }
    }

    fun onContinueFromPaired() = onBackToWelcome()

    fun onRetryFromFailed() = onBackToWelcome()

    fun onOpenSelfTest() { screen = PairingScreen.SELF_TEST }

    private fun resetStateToWelcome() {
        sasCode = null
        pairedWith = null
        foundDevices = emptyList()
        screen = PairingScreen.WELCOME
    }

    override fun onCleared() {
        val h = loopback
        loopback = null
        pending = null
        // Drain any in-flight pairing work, then close, then stop the executor.
        io.execute { runCatching { h?.close() } }
        io.shutdown()
        runCatching { io.awaitTermination(3, TimeUnit.SECONDS) }
        io.shutdownNow()
    }
}
