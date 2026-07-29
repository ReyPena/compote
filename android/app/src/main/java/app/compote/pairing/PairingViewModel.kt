package app.compote.pairing

import android.os.Handler
import android.os.Looper
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.ViewModel
import app.compote.transport.InMemoryTrustStore
import app.compote.transport.Pairing
import app.compote.transport.PairingResult
import app.compote.transport.PendingPairing
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

/** The screens of the pairing flow (plus the debug routes). */
enum class PairingScreen {
    WELCOME,
    QR_STUB,
    DISCOVERING,
    SAS_CONFIRM,
    WAITING,
    PAIRED,
    TROUBLESHOOTER, // T  — device-not-found ladder
    FAILED_MISMATCH, // FR — codes didn't match / rejected
    FAILED_EXPIRED, // F1 — code expired / timeout
    FAILED_IDENTITY, // F3 — this device's identity has changed
    FAILED, // generic (unexpected protocol errors)
    SELF_TEST,
    DEV_SCENARIOS, // debug: pick a failure outcome to drive on-device
}

/** A discovered peer row for D1. */
data class FoundDevice(val name: String, val subtitle: String)

/**
 * Pure mapping from a completed [PairingResult] to the screen it should land on. Extracted so the
 * VM's state machine can be unit-tested on the JVM without an Android [Looper]. The identity-changed
 * and reject paths NEVER pin (only the [PairingResult.PINNED] happy path writes the trust store);
 * this function only chooses a screen and mutates nothing.
 */
internal fun screenForResult(result: PairingResult): PairingScreen = when (result) {
    PairingResult.PINNED -> PairingScreen.PAIRED
    PairingResult.REJECTED_LOCALLY,
    PairingResult.REJECTED_BY_PEER,
    PairingResult.FINGERPRINT_MISMATCH,
    -> PairingScreen.FAILED_MISMATCH
    PairingResult.IDENTITY_CHANGED -> PairingScreen.FAILED_IDENTITY
    PairingResult.TIMEOUT -> PairingScreen.FAILED_EXPIRED
    PairingResult.INVALID_TOKEN,
    PairingResult.COMMIT_FAILED,
    PairingResult.RATE_LIMITED,
    PairingResult.PROTOCOL_ERROR,
    -> PairingScreen.FAILED
}

/** Default discovery-empty delay before surfacing the troubleshooter entry (design D1: ~10–15s). */
private const val DISCOVERY_TIMEOUT_MS_DEFAULT = 12_000L

/**
 * Drives the pairing flow against the in-process [LoopbackPairing] responder. All socket / pairing
 * I/O runs on a single-thread background executor; Compose state is only mutated back on the main
 * thread and only for the CURRENT attempt (a monotonically-increasing [generation] fences out stale
 * callbacks after a cancel / timeout / scenario switch, so a late socket result never overwrites a
 * freshly-shown screen). The flow never fakes success: [PairingScreen.PAIRED] is reached only on a
 * real `PINNED` result; every other [PairingResult] and injected condition maps to its specific
 * failure screen via [screenForResult].
 *
 * Trust discipline: F1/FR/F3 all leave the trust store UNPINNED; only F3 "Forget & pair again"
 * mutates the store, and only by REMOVING the stale pin before re-pairing.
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
    var identityChangedName by mutableStateOf<String?>(null)
        private set

    /** D1: becomes true after [discoveryTimeoutMs] of empty discovery → shows "Can't see your Mac?" */
    var showTroubleshooterEntry by mutableStateOf(false)
        private set

    private val io = Executors.newSingleThreadExecutor { r -> Thread(r, "pairing-io").apply { isDaemon = true } }
    private val main = Handler(Looper.getMainLooper())

    // Injectable timeouts so debug scenarios (and Maestro) don't wait the real 120s / 12s.
    private var pairingTimeoutMs: Long = Pairing.PAIRING_TIMEOUT_MS
    private var discoveryTimeoutMs: Long = DISCOVERY_TIMEOUT_MS_DEFAULT

    private var loopback: LoopbackPairing? = null
    private var pending: PendingPairing? = null

    // The trust store backing the current attempt/scenario. Retained across F3 "Forget & pair
    // again" so the unpin + re-pair operate on the SAME store the stale pin lived in.
    private var scenarioStore: InMemoryTrustStore = InMemoryTrustStore()
    private var lastPeerDeviceId: String? = null

    // Fences stale background callbacks; bumped on every new attempt and on teardown.
    private var generation = 0

    private var pairingWatchdog: Runnable? = null
    private var discoveryWatchdog: Runnable? = null

    private fun onMain(block: () -> Unit) = main.post(block)

    private fun onMainIfCurrent(gen: Int, block: () -> Unit) = onMain { if (gen == generation) block() }

    // ---- Entry points (production / happy path) ------------------------------------------------

    fun onScanQr() { screen = PairingScreen.QR_STUB }

    /** Production SAS path: pristine happy-path outcome + production timeouts. */
    fun onEnterCodeInstead() {
        pairingTimeoutMs = Pairing.PAIRING_TIMEOUT_MS
        discoveryTimeoutMs = DISCOVERY_TIMEOUT_MS_DEFAULT
        scenarioStore = InMemoryTrustStore()
        beginDiscovery(LoopbackOutcome.PIN)
    }

    // ---- Debug scenario affordance -------------------------------------------------------------

    fun onOpenScenarios() { screen = PairingScreen.DEV_SCENARIOS }

    /**
     * DEBUG only (reached from the "pairing scenarios" route): drive a specific failure/recovery
     * path against the loopback responder. Uses short injected timeouts so the TIMEOUT / NO_PEER
     * rungs are fast enough for on-device Maestro.
     */
    fun startScenario(outcome: LoopbackOutcome) {
        pairingTimeoutMs = if (outcome == LoopbackOutcome.TIMEOUT) 3_000L else Pairing.PAIRING_TIMEOUT_MS
        discoveryTimeoutMs = if (outcome == LoopbackOutcome.NO_PEER) 2_000L else DISCOVERY_TIMEOUT_MS_DEFAULT
        scenarioStore = InMemoryTrustStore()
        beginDiscovery(outcome)
    }

    // ---- Discovery -----------------------------------------------------------------------------

    private fun beginDiscovery(outcome: LoopbackOutcome) {
        cancelPairingWatchdog()
        cancelDiscoveryWatchdog()
        // New attempt: fence out any stale callback and tear down a prior harness off the main thread.
        val prior = loopback
        loopback = null
        pending = null
        generation++
        val gen = generation
        if (prior != null) thread(name = "pairing-teardown", isDaemon = true) { runCatching { prior.close() } }

        sasCode = null
        pairedWith = null
        foundDevices = emptyList()
        showTroubleshooterEntry = false
        screen = PairingScreen.DISCOVERING

        armDiscoveryWatchdog(gen)

        if (outcome == LoopbackOutcome.NO_PEER) {
            // Never start a responder → discovery stays empty → troubleshooter (T).
            return
        }

        val harness = LoopbackPairing(outcome = outcome, initiatorStore = scenarioStore)
        loopback = harness
        lastPeerDeviceId = harness.peerDeviceId
        io.execute {
            try {
                harness.startResponder()
                onMainIfCurrent(gen) { foundDevices = listOf(FoundDevice(harness.macName, "on this network")) }
            } catch (t: Throwable) {
                onMainIfCurrent(gen) { screen = PairingScreen.FAILED }
            }
        }
    }

    fun onDeviceTapped() {
        val harness = loopback ?: return
        // Stay on D1 until the SAS surfaces; stop nagging the troubleshooter, start the stall timer.
        cancelDiscoveryWatchdog()
        armPairingWatchdog(generation)
        val gen = generation
        io.execute {
            try {
                when (val oc = harness.connectInitiator()) {
                    is ConnectOutcome.NeedsConfirm -> {
                        pending = oc.pending
                        onMainIfCurrent(gen) {
                            sasCode = oc.pending.sasCode
                            screen = PairingScreen.SAS_CONFIRM
                        }
                    }
                    is ConnectOutcome.Resolved ->
                        onMainIfCurrent(gen) { resolveResult(oc.result, harness.macName) }
                }
            } catch (t: Throwable) {
                onMainIfCurrent(gen) {
                    cancelPairingWatchdog()
                    screen = PairingScreen.FAILED
                }
            }
        }
    }

    // ---- SAS decision --------------------------------------------------------------------------

    fun onConfirm() {
        val p = pending ?: return
        val macName = loopback?.macName ?: "your Mac"
        screen = PairingScreen.WAITING
        val gen = generation
        io.execute {
            try {
                val result = p.confirm()
                onMainIfCurrent(gen) { resolveResult(result, macName) }
            } catch (t: Throwable) {
                onMainIfCurrent(gen) {
                    cancelPairingWatchdog()
                    screen = PairingScreen.FAILED
                }
            }
        }
    }

    /** User rejected on S1 → FR. Send the reject THEN tear down on the io thread (serialized). */
    fun onReject() {
        cancelPairingWatchdog()
        val p = pending
        val h = loopback
        loopback = null
        pending = null
        generation++
        sasCode = null
        screen = PairingScreen.FAILED_MISMATCH
        io.execute {
            runCatching { p?.reject() } // write reject before closing the socket underneath it
            runCatching { h?.close() }
        }
    }

    /** Terminal mapping for a completed result. Only PINNED keeps the harness through to A7. */
    private fun resolveResult(result: PairingResult, macName: String) {
        cancelPairingWatchdog()
        when (val target = screenForResult(result)) {
            PairingScreen.PAIRED -> {
                pairedWith = macName
                screen = PairingScreen.PAIRED
                teardownHarnessKeepStore()
            }
            PairingScreen.FAILED_IDENTITY -> {
                identityChangedName = macName
                screen = PairingScreen.FAILED_IDENTITY
                teardownHarnessKeepStore() // no pin written; only "Forget" mutates the store (removes).
            }
            else -> {
                screen = target
                teardownHarnessKeepStore()
            }
        }
    }

    // ---- Recovery actions ----------------------------------------------------------------------

    /**
     * F3 recovery. Clears the stale pin from the trust store (the ONLY store mutation in the whole
     * flow, and it only REMOVES), then restarts pairing against a fresh responder reusing the same
     * store — which now evaluates the fresh cert as UNKNOWN → pairs → re-pins.
     */
    fun onForgetAndPairAgain() {
        lastPeerDeviceId?.let { scenarioStore.unpin(it) }
        identityChangedName = null
        pairingTimeoutMs = Pairing.PAIRING_TIMEOUT_MS
        discoveryTimeoutMs = DISCOVERY_TIMEOUT_MS_DEFAULT
        beginDiscovery(LoopbackOutcome.PIN) // reuses scenarioStore (now unpinned)
    }

    fun onOpenTroubleshooter() { screen = PairingScreen.TROUBLESHOOTER }

    /** Troubleshooter retry / add-by-IP escape → re-run discovery (informational stub rungs). */
    fun onTroubleshooterRetry() = onEnterCodeInstead()

    // ---- Cancels / navigation ------------------------------------------------------------------

    /** Cancel from D1 / S2 / QR stub / troubleshooter: tear down after any in-flight work drains. */
    fun onBackToWelcome() {
        cancelPairingWatchdog()
        cancelDiscoveryWatchdog()
        val h = loopback
        loopback = null
        pending = null
        generation++
        resetStateToWelcome()
        io.execute { runCatching { h?.close() } }
    }

    fun onContinueFromPaired() = onBackToWelcome()

    fun onRetryFromFailed() = onBackToWelcome()

    fun onOpenSelfTest() { screen = PairingScreen.SELF_TEST }

    private fun resetStateToWelcome() {
        sasCode = null
        pairedWith = null
        identityChangedName = null
        foundDevices = emptyList()
        showTroubleshooterEntry = false
        screen = PairingScreen.WELCOME
    }

    private fun teardownHarnessKeepStore() {
        val h = loopback
        loopback = null
        pending = null
        io.execute { runCatching { h?.close() } }
    }

    // ---- Watchdogs -----------------------------------------------------------------------------

    private fun armPairingWatchdog(gen: Int) {
        cancelPairingWatchdog()
        val r = Runnable {
            if (gen != generation) return@Runnable
            pairingWatchdog = null
            onPairingTimeout()
        }
        pairingWatchdog = r
        main.postDelayed(r, pairingTimeoutMs)
    }

    private fun cancelPairingWatchdog() {
        pairingWatchdog?.let { main.removeCallbacks(it) }
        pairingWatchdog = null
    }

    private fun onPairingTimeout() {
        // The attempt stalled past PAIRING_TIMEOUT → F1. Fence the in-flight io callback and tear
        // the harness down on a SEPARATE thread (the io thread may be blocked in connectInitiator;
        // closing the sockets from here is what unblocks it). Leaves the store UNPINNED.
        val h = loopback
        loopback = null
        pending = null
        generation++
        sasCode = null
        foundDevices = emptyList()
        screen = PairingScreen.FAILED_EXPIRED
        if (h != null) thread(name = "pairing-timeout-close", isDaemon = true) { runCatching { h.close() } }
    }

    private fun armDiscoveryWatchdog(gen: Int) {
        cancelDiscoveryWatchdog()
        val r = Runnable {
            if (gen != generation) return@Runnable
            discoveryWatchdog = null
            if (screen == PairingScreen.DISCOVERING) showTroubleshooterEntry = true
        }
        discoveryWatchdog = r
        main.postDelayed(r, discoveryTimeoutMs)
    }

    private fun cancelDiscoveryWatchdog() {
        discoveryWatchdog?.let { main.removeCallbacks(it) }
        discoveryWatchdog = null
    }

    override fun onCleared() {
        cancelPairingWatchdog()
        cancelDiscoveryWatchdog()
        val h = loopback
        loopback = null
        pending = null
        generation++
        // Drain any in-flight pairing work, then close, then stop the executor.
        io.execute { runCatching { h?.close() } }
        io.shutdown()
        runCatching { io.awaitTermination(3, TimeUnit.SECONDS) }
        io.shutdownNow()
    }
}
