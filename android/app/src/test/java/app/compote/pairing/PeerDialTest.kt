package app.compote.pairing

import app.compote.transport.DeviceIdentity
import app.compote.transport.InMemoryTrustStore
import app.compote.transport.PairingResult
import app.compote.transport.QrToken
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.TimeUnit

/**
 * Real-dial pair proof (plan task §4, "Real dial proof without a Mac"): the PRODUCTION initiator
 * [PeerDial] dials a REAL TLS+pairing responder over a real `SSLSocket` on 127.0.0.1 and completes a
 * real pair — NOT the in-process `LoopbackPairing.connectInitiator` shortcut. The responder is the
 * loopback harness's real `SSLServerSocket`; [PeerDial] connects to its bound port exactly as it would
 * to a Mac's listener.
 */
class PeerDialTest {
    private fun phone() = DeviceIdentity.generate(deviceId = "compote-phone-test")

    @Test
    fun sasRealDialCompletesPinWithMatchingSas() {
        val store = InMemoryTrustStore()
        val responder = LoopbackPairing(outcome = LoopbackOutcome.PIN)
        try {
            responder.startResponder()

            val dialer = PeerDial(phone(), store)
            val outcome = dialer.sas("127.0.0.1", responder.boundPort)
            assertTrue("real SAS dial must need a human confirm", outcome is ConnectOutcome.NeedsConfirm)
            val pending = (outcome as ConnectOutcome.NeedsConfirm).pending

            val sas = pending.sasCode
            assertNotNull("real dial must surface a derived SAS", sas)
            assertTrue("SAS must be grouped 'NNN NNN', was $sas", sas!!.matches(Regex("""\d{3} \d{3}""")))

            // Phone confirms first; the responder derives + auto-confirms second.
            val initiatorResult = pending.confirm()
            val responderSas = responder.responderSas.get(10, TimeUnit.SECONDS)
            val responderResult = responder.responderResult.get(10, TimeUnit.SECONDS)

            assertEquals("SAS must match across the real socket", sas, responderSas)
            assertEquals(PairingResult.PINNED, initiatorResult)
            assertEquals(PairingResult.PINNED, responderResult)
            assertNotNull("real dial must pin the peer cert", store.pinned(responder.peerDeviceId))
        } finally {
            responder.close()
        }
    }

    @Test
    fun qrRealDialPinsWithoutDigitCompare() {
        val store = InMemoryTrustStore()
        val responder = LoopbackPairing(outcome = LoopbackOutcome.QR_PIN)
        try {
            responder.startResponder()
            val token = QrToken.parse(responder.qrUri())
            assertEquals("127.0.0.1", token.host)

            val result = PeerDial(phone(), store).qr(token)

            assertEquals(PairingResult.PINNED, result)
            assertNotNull("QR real dial must pin under the scanned device_id", store.pinned(token.deviceId))
        } finally {
            responder.close()
        }
    }

    @Test
    fun qrRealDialFingerprintMismatchFailsClosedNoPin() {
        val store = InMemoryTrustStore()
        val responder = LoopbackPairing(outcome = LoopbackOutcome.QR_FINGERPRINT_MISMATCH)
        try {
            responder.startResponder()
            val token = QrToken.parse(responder.qrUri())

            val result = PeerDial(phone(), store).qr(token)

            assertEquals(PairingResult.FINGERPRINT_MISMATCH, result)
            assertNull("a fingerprint mismatch must NEVER pin over the real socket", store.pinned(token.deviceId))
        } finally {
            responder.close()
        }
    }

    /** Pairing by code with a Mac that is already pinned goes straight to a session over this socket. */
    @Test
    fun sasDialToAnAlreadyPinnedMacKeepsTheSocketForTheSession() {
        val phone = phone()
        val store = InMemoryTrustStore()
        val mac = TestMacResponder().start()
        try {
            val first = PeerDial(phone, store)
            (first.sas("127.0.0.1", mac.port) as ConnectOutcome.NeedsConfirm).pending.confirm()
            first.cancel()

            val again = PeerDial(phone, store)
            assertEquals(ConnectOutcome.Resolved(PairingResult.PINNED), again.sas("127.0.0.1", mac.port))
            val socket = again.detachSocket()!!
            assertFalse("the session needs a live socket", socket.isClosed)
            socket.soTimeout = 100
            socket.close()
        } finally {
            mac.close()
        }
    }

    @Test
    fun cancelBeforeDialUnblocksAndClosesNoLeak() {
        val store = InMemoryTrustStore()
        val responder = LoopbackPairing(outcome = LoopbackOutcome.TIMEOUT)
        try {
            responder.startResponder()
            val dialer = PeerDial(phone(), store)
            val t = Thread { runCatching { dialer.sas("127.0.0.1", responder.boundPort) } }
                .apply { isDaemon = true; start() }
            Thread.sleep(150) // let the dial reach the stalled TLS handshake
            dialer.cancel() // must close the socket and unblock the dial thread
            t.join(2000)
            assertTrue("cancel must unblock the stalled dial thread", !t.isAlive)
        } finally {
            responder.close()
        }
    }
}
