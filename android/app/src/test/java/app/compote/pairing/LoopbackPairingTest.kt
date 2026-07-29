package app.compote.pairing

import app.compote.transport.PairingResult
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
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
            val pending = harness.connectInitiator()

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
     * D1 -> tap -> cancel -> retry cycles.
     */
    @Test
    fun closeAfterCancelLeavesNoLingeringResponderThreads() {
        fun liveResponderThreads() =
            Thread.getAllStackTraces().keys.count { it.name == "loopback-responder" && it.isAlive }

        val baseline = liveResponderThreads()
        repeat(5) {
            val harness = LoopbackPairing()
            harness.startResponder()
            harness.connectInitiator() // reach S1 (SAS available) but DO NOT confirm
            harness.close()            // simulate Cancel: close() must join the responder thread
        }
        // close() joins with a 2s bound; give any tail a brief grace, then assert no accumulation.
        val deadline = System.currentTimeMillis() + 3_000
        while (liveResponderThreads() > baseline && System.currentTimeMillis() < deadline) {
            Thread.sleep(50)
        }
        assertEquals("responder threads must not accumulate across cancel/retry",
            baseline, liveResponderThreads())
    }
}
