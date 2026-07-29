package app.compote.pairing

import app.compote.transport.InMemoryTrustStore
import app.compote.transport.PairingResult
import app.compote.transport.QrToken
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test

/**
 * The QR pairing path (design §5.3, the PRIMARY path). Exercises the SAME parse→dial path a real
 * camera scan uses (only the bitmap decode is bypassed): a `compote://pair?...` URI is built from
 * the loopback responder's identity, parsed with [QrToken.parse], and dialed via [QrInitiator].
 *
 * The two invariants that matter for trust: a valid `fp`+token PINS directly with NO digit compare;
 * a WRONG `fp` fails closed (`FINGERPRINT_MISMATCH`) and leaves the trust store UNCHANGED (no pin).
 */
class QrPairingTest {
    @Test
    fun validInjectedQrPinsWithoutDigitCompare() {
        val store = InMemoryTrustStore()
        val harness = LoopbackPairing(outcome = LoopbackOutcome.QR_PIN)
        try {
            harness.startResponder()
            val parsed = QrToken.parse(harness.qrUri())
            // The QR endpoint is the loopback responder; fp is the responder's real leaf.
            assertEquals("127.0.0.1", parsed.host)

            val result = QrInitiator.dial(parsed, store)

            assertEquals(PairingResult.PINNED, result)
            assertNotNull("QR happy path must pin the peer under the scanned device_id",
                store.pinned(parsed.deviceId))
        } finally {
            harness.close()
        }
    }

    @Test
    fun wrongFingerprintFailsClosedAndLeavesTrustStoreUnchanged() {
        val store = InMemoryTrustStore()
        val harness = LoopbackPairing(outcome = LoopbackOutcome.QR_FINGERPRINT_MISMATCH)
        try {
            harness.startResponder()
            val parsed = QrToken.parse(harness.qrUri())

            val result = QrInitiator.dial(parsed, store)

            assertEquals(PairingResult.FINGERPRINT_MISMATCH, result)
            assertNull("a fingerprint mismatch must NEVER pin (no false trust)",
                store.pinned(parsed.deviceId))
        } finally {
            harness.close()
        }
    }
}
