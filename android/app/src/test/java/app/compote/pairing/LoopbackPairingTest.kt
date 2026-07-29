package app.compote.pairing

import app.compote.transport.InMemoryTrustStore
import app.compote.transport.PairingResult
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.TimeUnit

class LoopbackPairingTest {
    /**
     * The SAS shown to the UI is the REAL derived code: the initiator's `sasCode` (surfaced to S1)
     * must equal the responder's independently-derived code, and confirming both sides must PIN
     * (two-sided trust), not a timer.
     */
    @Test
    fun initiatorSasEqualsResponderSasAndBothPin() {
        val harness = LoopbackPairing()
        try {
            harness.startResponder()
            val pending = (harness.connectInitiator() as ConnectOutcome.NeedsConfirm).pending

            val initiatorSas = pending.sasCode
            assertNotNull("initiator must surface a SAS on the first-contact path", initiatorSas)
            assertTrue("SAS must be grouped 6-digit 'NNN NNN', was $initiatorSas",
                initiatorSas!!.matches(Regex("""\d{3} \d{3}""")))

            // User taps Confirm on the phone (initiator confirms FIRST).
            val initiatorResult = pending.confirm()

            // Responder derives + auto-confirms SECOND.
            val responderSas = harness.responderSas.get(10, TimeUnit.SECONDS)
            val responderResult = harness.responderResult.get(10, TimeUnit.SECONDS)

            assertEquals("app-derived SAS must equal responder-derived SAS", initiatorSas, responderSas)
            assertEquals(PairingResult.PINNED, initiatorResult)
            assertEquals(PairingResult.PINNED, responderResult)
            assertTrue("initiator must have pinned the peer cert", harness.initiatorPinned)
        } finally {
            harness.close()
        }
    }

    /**
     * Fix 1: cancelling mid-pairing (close before confirm) must terminate the responder thread and
     * close its accepted socket — no orphaned thread/socket accumulation across repeated
     * D1 -> tap -> cancel -> retry cycles. Exercises every non-NO_PEER outcome mode so the parked
     * TIMEOUT thread and the reject path are covered too.
     */
    @Test
    fun closeAfterCancelLeavesNoLingeringResponderThreads() {
        fun liveResponderThreads() =
            Thread.getAllStackTraces().keys.count { it.name == "loopback-responder" && it.isAlive }

        val baseline = liveResponderThreads()
        val modes = listOf(
            LoopbackOutcome.PIN, LoopbackOutcome.REJECT,
            LoopbackOutcome.TIMEOUT, LoopbackOutcome.IDENTITY_CHANGED,
        )
        repeat(3) {
            for (mode in modes) {
                val harness = LoopbackPairing(outcome = mode)
                harness.startResponder()
                // TIMEOUT never handshakes → connectInitiator() blocks; dial off-thread so close()
                // (which closes the sockets) is what unblocks it, exactly as the VM watchdog does.
                val dialer = Thread { runCatching { harness.connectInitiator() } }.apply { isDaemon = true; start() }
                Thread.sleep(150)  // let the dial reach its decision / stall
                harness.close()    // close() must join/interrupt the responder thread on every path
                dialer.join(2000)
            }
        }
        val deadline = System.currentTimeMillis() + 3_000
        while (liveResponderThreads() > baseline && System.currentTimeMillis() < deadline) {
            Thread.sleep(50)
        }
        assertEquals("responder threads must not accumulate across cancel/retry",
            baseline, liveResponderThreads())
    }

    /** REJECT mode: the phone confirms, the peer rejects → REJECTED_BY_PEER, no pin written. */
    @Test
    fun peerRejectYieldsRejectedByPeerAndNoPin() {
        val harness = LoopbackPairing(outcome = LoopbackOutcome.REJECT)
        try {
            harness.startResponder()
            val pending = (harness.connectInitiator() as ConnectOutcome.NeedsConfirm).pending
            val result = pending.confirm()
            assertEquals(PairingResult.REJECTED_BY_PEER, result)
            assertFalse("a reject must never pin", harness.initiatorPinned)
        } finally {
            harness.close()
        }
    }

    /**
     * IDENTITY_CHANGED mode surfaces the domain outcome (never a raw TLS error), leaves the stale
     * pin untouched, and — the F3 "Forget & pair again" contract — after UNPINNING, a fresh pairing
     * against the same store SUCCEEDS and RE-PINS the new cert.
     */
    @Test
    fun identityChangedThenForgetClearsPinAndRepairSucceeds() {
        val store = InMemoryTrustStore()

        val changed = LoopbackPairing(outcome = LoopbackOutcome.IDENTITY_CHANGED, initiatorStore = store)
        val deviceId = changed.peerDeviceId
        val stalePin = store.pinned(deviceId)
        assertNotNull("IDENTITY_CHANGED must pre-pin a stale cert (the prior pairing)", stalePin)
        try {
            changed.startResponder()
            val outcome = changed.connectInitiator()
            assertEquals(
                ConnectOutcome.Resolved(PairingResult.IDENTITY_CHANGED),
                outcome,
            )
            // No false mutation: the stale pin is still exactly what it was (no silent re-TOFU).
            assertEquals("identity-changed must not touch the pin", stalePin, store.pinned(deviceId))
        } finally {
            changed.close()
        }

        // F3 "Forget & pair again": remove the stale pin, then re-pair against a fresh responder.
        store.unpin(deviceId)
        assertNull("Forget must clear the pin", store.pinned(deviceId))

        val repair = LoopbackPairing(outcome = LoopbackOutcome.PIN, initiatorStore = store)
        try {
            repair.startResponder()
            val pending = (repair.connectInitiator() as ConnectOutcome.NeedsConfirm).pending
            val result = pending.confirm()
            assertEquals(PairingResult.PINNED, result)
            assertNotNull("re-pair must re-pin the fresh cert", store.pinned(repair.peerDeviceId))
        } finally {
            repair.close()
        }
    }
}
