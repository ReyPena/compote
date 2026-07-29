package app.compote.transport

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.PairingConfirm
import app.compote.protocol.gen.PairingOutcome
import app.compote.protocol.gen.PairingRejectReason
import app.compote.protocol.gen.PairingRequest
import com.google.protobuf.ByteString
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.Assertions.assertArrayEquals
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertNull
import org.junit.jupiter.api.Assertions.assertNotNull
import java.io.PipedInputStream
import java.io.PipedOutputStream
import java.util.concurrent.CompletableFuture
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread

class PairingTest {
    // dialer/initiator identity + cert; smaller/larger DER handled by canonical ordering in Sas.
    private val initDev = DeviceIdentity.generate(deviceId = "init")
    private val respDev = DeviceIdentity.generate(deviceId = "resp")
    private val initDer = initDev.certificate.encoded
    private val respDer = respDev.certificate.encoded

    /** Two cross-connected pipe pairs: (initiator in/out) and (responder in/out). */
    private class Wire {
        val initIn = PipedInputStream(1 shl 16)
        val respOut = PipedOutputStream(initIn)
        val respIn = PipedInputStream(1 shl 16)
        val initOut = PipedOutputStream(respIn)
    }

    private fun bs(b: ByteArray) = ByteString.copyFrom(b)

    // ---- happy path: SAS, both confirm -> both pin ----
    @Test
    fun sasPathBothConfirmPinsBothSides() {
        val w = Wire()
        val initStore = InMemoryTrustStore()
        val respStore = InMemoryTrustStore()
        val rFut = CompletableFuture<Triple<String?, PairingResult, Boolean>>()
        thread {
            val rp = Pairing.responder(w.respIn, w.respOut, respDev, initDer, "init", respStore)
            val res = rp.confirm()
            rFut.complete(Triple(rp.sasCode, res, respStore.pinned("init") != null))
        }
        val ip = Pairing.initiator(w.initIn, w.initOut, initDev, respDer, "resp", initStore)
        val iRes = ip.confirm()
        val (rSas, rRes, rPinned) = rFut.get(5, TimeUnit.SECONDS)

        assertNotNull(ip.sasCode)
        assertEquals(ip.sasCode, rSas)           // byte-identical SAS both sides
        assertEquals(PairingResult.PINNED, iRes)
        assertEquals(PairingResult.PINNED, rRes)
        assertArrayEquals(respDer, initStore.pinned("resp")!!.encoded)
        assert(rPinned)
    }

    // ---- initiator rejects -> no pin either side ----
    @Test
    fun initiatorRejectDoesNotPin() {
        val w = Wire()
        val initStore = InMemoryTrustStore()
        val respStore = InMemoryTrustStore()
        val rFut = CompletableFuture<PairingResult>()
        thread {
            val rp = Pairing.responder(w.respIn, w.respOut, respDev, initDer, "init", respStore)
            rFut.complete(rp.confirm())
        }
        val ip = Pairing.initiator(w.initIn, w.initOut, initDev, respDer, "resp", initStore)
        val iRes = ip.reject()
        rFut.get(5, TimeUnit.SECONDS)
        assertEquals(PairingResult.REJECTED_LOCALLY, iRes)
        assertNull(initStore.pinned("resp"))
        assertNull(respStore.pinned("init"))
    }

    // ---- responder rejects -> initiator sees REJECTED_BY_PEER, no pin ----
    @Test
    fun responderRejectDoesNotPin() {
        val w = Wire()
        val initStore = InMemoryTrustStore()
        val respStore = InMemoryTrustStore()
        thread {
            val rp = Pairing.responder(w.respIn, w.respOut, respDev, initDer, "init", respStore)
            rp.reject()
        }
        val ip = Pairing.initiator(w.initIn, w.initOut, initDev, respDer, "resp", initStore)
        val iRes = ip.confirm()
        assertEquals(PairingResult.REJECTED_BY_PEER, iRes)
        assertNull(initStore.pinned("resp"))
        assertNull(respStore.pinned("init"))
    }

    // ---- QR path: auto-accept both sides, no SAS shown ----
    @Test
    fun qrPathAutoAcceptsAndPins() {
        val w = Wire()
        val initStore = InMemoryTrustStore()
        val respStore = InMemoryTrustStore()
        val token = ByteArray(16) { 7 }
        val policy = QrTokenPolicy(token, Long.MAX_VALUE)
        val rFut = CompletableFuture<Pair<String?, PairingResult>>()
        thread {
            val rp = Pairing.responder(w.respIn, w.respOut, respDev, initDer, "init", respStore, tokenPolicy = policy)
            rFut.complete(rp.sasCode to rp.result!!)
        }
        val ip = Pairing.initiator(
            w.initIn, w.initOut, initDev, respDer, "resp", initStore,
            token = token, expectedFingerprint = QrToken.fingerprint(respDer),
        )
        val (rSas, rRes) = rFut.get(5, TimeUnit.SECONDS)
        assertNull(ip.sasCode)
        assertNull(rSas)
        assertEquals(PairingResult.PINNED, ip.result)
        assertEquals(PairingResult.PINNED, rRes)
        assertNotNull(initStore.pinned("resp"))
        assertNotNull(respStore.pinned("init"))
    }

    // ---- QR path: presented cert fingerprint != scanned fp (MITM) -> abort, NO pin ----
    @Test
    fun qrFingerprintMismatchAbortsWithoutPin() {
        val w = Wire()
        val initStore = InMemoryTrustStore()
        val token = ByteArray(16) { 7 }
        // Scanned QR was for a DIFFERENT cert than the peer actually presents (respDer).
        val decoyFingerprint = QrToken.fingerprint(DeviceIdentity.generate("x").certificate.encoded)
        val ip = Pairing.initiator(
            w.initIn, w.initOut, initDev, respDer, "resp", initStore,
            token = token, expectedFingerprint = decoyFingerprint,
        )
        // Aborts immediately, before any wire traffic, so no responder is needed.
        assertEquals(PairingResult.FINGERPRINT_MISMATCH, ip.result)
        assertNull(initStore.pinned("resp"))
    }

    // ---- QR path misuse: token but no expected fingerprint -> fail closed, NO pin ----
    @Test
    fun qrTokenWithoutFingerprintFailsClosed() {
        val w = Wire()
        val initStore = InMemoryTrustStore()
        val ip = Pairing.initiator(
            w.initIn, w.initOut, initDev, respDer, "resp", initStore,
            token = ByteArray(16) { 7 }, expectedFingerprint = null,
        )
        assertEquals(PairingResult.FINGERPRINT_MISMATCH, ip.result)
        assertNull(initStore.pinned("resp"))
    }

    // ---- initiator role: peer deviceId pinned but presents a DIFFERENT DER -> no silent re-TOFU ----
    @Test
    fun initiatorPinnedDifferentDerIsIdentityChanged() {
        val w = Wire()
        val impostor = DeviceIdentity.generate(deviceId = "resp")
        val initStore = InMemoryTrustStore().apply { pin("resp", impostor.certificate) }
        val ip = Pairing.initiator(w.initIn, w.initOut, initDev, respDer, "resp", initStore)
        // Fails closed before sending anything; the pinned cert is untouched.
        assertEquals(PairingResult.IDENTITY_CHANGED, ip.result)
        assertArrayEquals(impostor.certificate.encoded, initStore.pinned("resp")!!.encoded)
    }

    // ---- QR->SAS downgrade block: QR displayed, token-less request rejected ----
    @Test
    fun qrDisplayedRejectsTokenlessRequest() {
        val w = Wire()
        val respStore = InMemoryTrustStore()
        val policy = QrTokenPolicy(ByteArray(16) { 7 }, Long.MAX_VALUE)
        val rFut = CompletableFuture<PairingResult>()
        thread {
            val rp = Pairing.responder(w.respIn, w.respOut, respDev, initDer, "init", respStore, tokenPolicy = policy)
            rFut.complete(rp.result!!)
        }
        // initiator sends a token-less (SAS) request
        val ip = Pairing.initiator(w.initIn, w.initOut, initDev, respDer, "resp", InMemoryTrustStore())
        assertEquals(PairingResult.INVALID_TOKEN, ip.result ?: ip.confirm())
        assertEquals(PairingResult.INVALID_TOKEN, rFut.get(5, TimeUnit.SECONDS))
        assertNull(respStore.pinned("init"))
    }

    // ---- identity-changed: pinned deviceId, different DER -> reject, no re-TOFU ----
    @Test
    fun pinnedDifferentDerIsIdentityChanged() {
        val w = Wire()
        val impostor = DeviceIdentity.generate(deviceId = "init")
        val respStore = InMemoryTrustStore().apply { pin("init", impostor.certificate) }
        val rFut = CompletableFuture<PairingResult>()
        thread {
            val rp = Pairing.responder(w.respIn, w.respOut, respDev, initDer, "init", respStore)
            rFut.complete(rp.result!!)
        }
        val ip = Pairing.initiator(w.initIn, w.initOut, initDev, respDer, "resp", InMemoryTrustStore())
        assertEquals(PairingResult.IDENTITY_CHANGED, ip.result ?: ip.confirm())
        assertEquals(PairingResult.IDENTITY_CHANGED, rFut.get(5, TimeUnit.SECONDS))
        // pin unchanged (still the impostor's cert), never silently re-TOFU'd
        assertArrayEquals(impostor.certificate.encoded, respStore.pinned("init")!!.encoded)
    }

    // ---- half-open re-pair: pinned deviceId, MATCHING DER -> proceed, re-pin idempotently ----
    @Test
    fun pinnedMatchingDerIsRepair() {
        val w = Wire()
        val initStore = InMemoryTrustStore()
        val respStore = InMemoryTrustStore().apply { pin("init", initDev.certificate) }
        val rFut = CompletableFuture<PairingResult>()
        thread {
            val rp = Pairing.responder(w.respIn, w.respOut, respDev, initDer, "init", respStore)
            rFut.complete(rp.confirm())
        }
        val ip = Pairing.initiator(w.initIn, w.initOut, initDev, respDer, "resp", initStore)
        assertEquals(PairingResult.PINNED, ip.confirm())
        assertEquals(PairingResult.PINNED, rFut.get(5, TimeUnit.SECONDS))
    }

    // ---- malformed commit length -> responder rejects PROTOCOL_INCOMPATIBLE, no pin ----
    @Test
    fun malformedCommitLengthRejected() {
        val w = Wire()
        val respStore = InMemoryTrustStore()
        val rFut = CompletableFuture<PairingResult>()
        thread {
            val rp = Pairing.responder(w.respIn, w.respOut, respDev, initDer, "init", respStore)
            rFut.complete(rp.result!!)
        }
        // Hand-craft a request with a 16-byte (wrong-length) commit.
        FrameStream.write(
            w.initOut,
            Envelope.newBuilder().setProtocolVersion(1)
                .setPairingRequest(PairingRequest.newBuilder().setNonceCommit(bs(ByteArray(16)))).build(),
        )
        val resp = FrameStream.read(w.initIn)!!
        assert(resp.hasPairingResponse())
        assertEquals(PairingOutcome.PAIRING_OUTCOME_REJECT, resp.pairingResponse.outcome)
        assertEquals(PairingRejectReason.PAIRING_REJECT_REASON_PROTOCOL_INCOMPATIBLE, resp.pairingResponse.rejectReason)
        assertEquals(PairingResult.PROTOCOL_ERROR, rFut.get(5, TimeUnit.SECONDS))
        assertNull(respStore.pinned("init"))
    }

    // ---- commit mismatch: revealed nonce doesn't hash to commit -> COMMIT_FAILED, no pin ----
    @Test
    fun commitMismatchRejectedBeforePin() {
        val w = Wire()
        val respStore = InMemoryTrustStore()
        val rFut = CompletableFuture<PairingResult>()
        thread {
            val rp = Pairing.responder(w.respIn, w.respOut, respDev, initDer, "init", respStore)
            rFut.complete(rp.result!!)
        }
        val realNonce = ByteArray(32) { 1 }
        val commit = Sas.commit(realNonce)
        FrameStream.write(
            w.initOut,
            Envelope.newBuilder().setProtocolVersion(1)
                .setPairingRequest(PairingRequest.newBuilder().setNonceCommit(bs(commit))).build(),
        )
        val resp = FrameStream.read(w.initIn)!!
        assertEquals(PairingOutcome.PAIRING_OUTCOME_ACCEPT, resp.pairingResponse.outcome)
        // reveal a DIFFERENT nonce (does not hash to the commit)
        FrameStream.write(
            w.initOut,
            Envelope.newBuilder().setProtocolVersion(1)
                .setPairingConfirm(
                    PairingConfirm.newBuilder()
                        .setOutcome(PairingOutcome.PAIRING_OUTCOME_ACCEPT)
                        .setNonceReveal(bs(ByteArray(32) { 2 })),
                ).build(),
        )
        val confirm = FrameStream.read(w.initIn)!!
        assert(confirm.hasPairingConfirm())
        assertEquals(PairingOutcome.PAIRING_OUTCOME_REJECT, confirm.pairingConfirm.outcome)
        assertEquals(PairingRejectReason.PAIRING_REJECT_REASON_PROTOCOL_INCOMPATIBLE, confirm.pairingConfirm.rejectReason)
        assertEquals(PairingResult.COMMIT_FAILED, rFut.get(5, TimeUnit.SECONDS))
        assertNull(respStore.pinned("init"))
    }

    // ---- rate limit -> responder rejects RATE_LIMITED ----
    @Test
    fun rateLimitedRejected() {
        val w = Wire()
        val respStore = InMemoryTrustStore()
        val rFut = CompletableFuture<PairingResult>()
        thread {
            val rp = Pairing.responder(
                w.respIn, w.respOut, respDev, initDer, "init", respStore,
                rateLimiter = { false },
            )
            rFut.complete(rp.result!!)
        }
        val ip = Pairing.initiator(w.initIn, w.initOut, initDev, respDer, "resp", InMemoryTrustStore())
        assertEquals(PairingResult.RATE_LIMITED, ip.result ?: ip.confirm())
        assertEquals(PairingResult.RATE_LIMITED, rFut.get(5, TimeUnit.SECONDS))
    }
}
