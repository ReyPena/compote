package app.compote.transport

import app.compote.protocol.gen.Envelope
import app.compote.protocol.gen.PairingConfirm
import app.compote.protocol.gen.PairingOutcome
import app.compote.protocol.gen.PairingRejectReason
import app.compote.protocol.gen.PairingRequest
import app.compote.protocol.gen.PairingResponse
import com.google.protobuf.ByteString
import java.io.InputStream
import java.io.OutputStream
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.cert.CertificateFactory
import java.security.cert.X509Certificate

/** Final outcome of a pairing attempt (see PROTOCOL.md §5). Only `PINNED` writes the trust store. */
enum class PairingResult {
    PINNED,
    REJECTED_LOCALLY,
    REJECTED_BY_PEER,
    IDENTITY_CHANGED,
    FINGERPRINT_MISMATCH,
    INVALID_TOKEN,
    COMMIT_FAILED,
    RATE_LIMITED,
    PROTOCOL_ERROR,
    TIMEOUT,
}

/** Validates a QR one-time token: exists, unexpired (`QR_TOKEN_TTL`), unused; marks it used. */
fun interface TokenPolicy {
    fun consume(presented: ByteArray): Boolean
}

/** Injectable per-peer pairing rate limit (`PAIRING_RATE_LIMIT`). Return false to reject. */
fun interface RateLimiter {
    fun allow(deviceId: String): Boolean
}

/**
 * A pairing attempt paused for the human decision (SAS path) or already resolved (QR path / early
 * reject). `sasCode` is the grouped 6-digit code to display, or null on the QR path. `confirm()`
 * pins the peer's leaf cert iff the peer also accepts; `reject()` tears down without pinning.
 * Both are no-ops that return the stored `result` when the attempt is already resolved.
 */
class PendingPairing internal constructor(
    val sasCode: String?,
    val result: PairingResult?,
    private val finish: ((Boolean) -> PairingResult)?,
) {
    val isResolved: Boolean get() = result != null

    fun confirm(): PairingResult = result ?: finish!!(true)

    fun reject(): PairingResult = result ?: finish!!(false)
}

/**
 * The §5.1 commit-then-reveal pairing state machine over a frame stream, both roles.
 *
 * Pairing runs after the TLS handshake + `Identity` exchange over an unpinned (or half-open
 * re-pairing) peer. The initiator is the dialer / TLS client; the responder is the accepter.
 * A side pins the peer's presented leaf cert under its `device_id` iff its own decision is ACCEPT
 * and it received the peer's `PairingConfirm{ACCEPT}` (responder additionally after the commit
 * verified). Any reject / commit-fail / drop → no pin. Pinning is strictly two-sided.
 */
object Pairing {
    const val NONCE_LEN: Int = 32
    const val PAIRING_TIMEOUT_MS: Long = 120_000

    private val ACCEPT = PairingOutcome.PAIRING_OUTCOME_ACCEPT
    private val REJECT = PairingOutcome.PAIRING_OUTCOME_REJECT

    /**
     * Initiator role (dialer / TLS client). Sends the commitment, reveals its nonce, and drives the
     * human decision. `token` present → QR path (auto-ACCEPT, no SAS shown); the QR path additionally
     * REQUIRES `expectedFingerprint` (the `fp` from the scanned QR, §5.2) — the presented leaf cert's
     * fingerprint must match it, checked constant-time before any auto-pin. A token without a
     * fingerprint, or a mismatch, fails closed (`FINGERPRINT_MISMATCH`, no pin).
     */
    fun initiator(
        input: InputStream,
        output: OutputStream,
        localDevice: DeviceIdentity,
        peerLeafDer: ByteArray,
        peerDeviceId: String,
        trustStore: TrustStore,
        token: ByteArray? = null,
        expectedFingerprint: String? = null,
        random: SecureRandom = SecureRandom(),
    ): PendingPairing {
        val localCertDer: ByteArray = localDevice.certificate.encoded
        val peerCert = certFromDer(peerLeafDer)
        val qrPath = token != null

        // Fail closed: never silently re-TOFU a changed identity (mirrors the responder guard, and
        // is defense-in-depth over the TLS-layer PinningTrustManager rejection).
        if (trustStore.evaluate(peerDeviceId, peerCert) == Trust.CHANGED) {
            return resolved(PairingResult.IDENTITY_CHANGED)
        }
        // QR path has no human SAS fallback, so bind the auto-pin to the scanned fingerprint here —
        // don't rely on the caller having checked. Missing fp (misuse) or a mismatch → no pin.
        if (qrPath && (expectedFingerprint == null || !QrToken.verifyPresentedCert(peerLeafDer, expectedFingerprint))) {
            return resolved(PairingResult.FINGERPRINT_MISMATCH)
        }

        // Step 1: commit.
        val nonceI = ByteArray(NONCE_LEN).also { random.nextBytes(it) }
        val reqB = PairingRequest.newBuilder().setNonceCommit(bs(Sas.commit(nonceI)))
        if (token != null) reqB.setPairingToken(bs(token))
        write(output, Envelope.newBuilder().setPairingRequest(reqB))

        // Step 2: read the responder's reveal / decline.
        val env = read(input) ?: return resolved(PairingResult.PROTOCOL_ERROR)
        if (!env.hasPairingResponse()) return resolved(PairingResult.PROTOCOL_ERROR)
        val resp = env.pairingResponse
        if (resp.outcome != ACCEPT) return resolved(mapReject(resp.rejectReason))
        val nonceR = resp.pairingNonce.toByteArray()
        if (nonceR.size != NONCE_LEN) {
            writeConfirmReject(output, PairingRejectReason.PAIRING_REJECT_REASON_PROTOCOL_INCOMPATIBLE)
            return resolved(PairingResult.PROTOCOL_ERROR)
        }

        val sas = Sas.derive(localCertDer, nonceI, peerLeafDer, nonceR)

        val finish: (Boolean) -> PairingResult = { accept ->
            // Step 3: reveal nonce_i + final decision.
            val cB = PairingConfirm.newBuilder().setOutcome(if (accept) ACCEPT else REJECT)
                .setNonceReveal(bs(nonceI))
            if (!accept) cB.setRejectReason(PairingRejectReason.PAIRING_REJECT_REASON_USER_REJECTED)
            write(output, Envelope.newBuilder().setPairingConfirm(cB))
            if (!accept) {
                PairingResult.REJECTED_LOCALLY
            } else {
                // Step 4: responder's final decision.
                val e2 = read(input)
                when {
                    e2 == null || !e2.hasPairingConfirm() -> PairingResult.PROTOCOL_ERROR
                    e2.pairingConfirm.outcome == ACCEPT -> {
                        trustStore.pin(peerDeviceId, peerCert)
                        PairingResult.PINNED
                    }
                    else -> mapReject(e2.pairingConfirm.rejectReason)
                }
            }
        }

        return if (qrPath) resolved(finish(true)) else PendingPairing(sas, null, finish)
    }

    /**
     * Responder role (accepter). Enforces trust (`IDENTITY_CHANGED`), the QR→SAS downgrade block,
     * token validity, commit verification, and rate limiting before deriving the SAS or pinning.
     * `tokenPolicy` non-null → a QR was displayed (token-bearing requests only). null → SAS mode.
     */
    fun responder(
        input: InputStream,
        output: OutputStream,
        localDevice: DeviceIdentity,
        peerLeafDer: ByteArray,
        peerDeviceId: String,
        trustStore: TrustStore,
        tokenPolicy: TokenPolicy? = null,
        rateLimiter: RateLimiter? = null,
        random: SecureRandom = SecureRandom(),
    ): PendingPairing {
        val localCertDer: ByteArray = localDevice.certificate.encoded
        val peerCert = certFromDer(peerLeafDer)

        if (rateLimiter != null && !rateLimiter.allow(peerDeviceId)) {
            writeResponseReject(output, PairingRejectReason.PAIRING_REJECT_REASON_RATE_LIMITED)
            return resolved(PairingResult.RATE_LIMITED)
        }

        // Step 1: read the commitment.
        val env = read(input) ?: return resolved(PairingResult.PROTOCOL_ERROR)
        if (!env.hasPairingRequest()) return resolved(PairingResult.PROTOCOL_ERROR)
        val req = env.pairingRequest
        val commit = req.nonceCommit.toByteArray()
        if (commit.size != NONCE_LEN) {
            writeResponseReject(output, PairingRejectReason.PAIRING_REJECT_REASON_PROTOCOL_INCOMPATIBLE)
            return resolved(PairingResult.PROTOCOL_ERROR)
        }

        // Trust: pinned+different DER is identity-changed; pinned+matching DER is a re-pair; unknown pairs.
        if (trustStore.evaluate(peerDeviceId, peerCert) == Trust.CHANGED) {
            writeResponseReject(output, PairingRejectReason.PAIRING_REJECT_REASON_IDENTITY_CHANGED)
            return resolved(PairingResult.IDENTITY_CHANGED)
        }

        // QR→SAS downgrade block + token validation.
        val presentedToken = req.pairingToken.toByteArray()
        val hasToken = presentedToken.isNotEmpty()
        val qrPath: Boolean
        if (tokenPolicy != null) {
            if (!hasToken || !tokenPolicy.consume(presentedToken)) {
                writeResponseReject(output, PairingRejectReason.PAIRING_REJECT_REASON_INVALID_TOKEN)
                return resolved(PairingResult.INVALID_TOKEN)
            }
            qrPath = true
        } else {
            if (hasToken) {
                // No QR displayed, so a token cannot be validated → reject rather than silently ignore.
                writeResponseReject(output, PairingRejectReason.PAIRING_REJECT_REASON_INVALID_TOKEN)
                return resolved(PairingResult.INVALID_TOKEN)
            }
            qrPath = false
        }

        // Step 2: reveal nonce_r.
        val nonceR = ByteArray(NONCE_LEN).also { random.nextBytes(it) }
        write(
            output,
            Envelope.newBuilder().setPairingResponse(
                PairingResponse.newBuilder().setOutcome(ACCEPT).setPairingNonce(bs(nonceR)),
            ),
        )

        // Step 3: read the initiator's reveal and verify the commitment BEFORE deriving/pinning.
        val e3 = read(input) ?: return resolved(PairingResult.PROTOCOL_ERROR)
        if (!e3.hasPairingConfirm()) return resolved(PairingResult.PROTOCOL_ERROR)
        val ic = e3.pairingConfirm
        val nonceI = ic.nonceReveal.toByteArray()
        if (nonceI.size != NONCE_LEN || !MessageDigest.isEqual(Sas.commit(nonceI), commit)) {
            writeConfirmReject(output, PairingRejectReason.PAIRING_REJECT_REASON_PROTOCOL_INCOMPATIBLE)
            return resolved(PairingResult.COMMIT_FAILED)
        }
        if (ic.outcome != ACCEPT) return resolved(PairingResult.REJECTED_BY_PEER)

        val sas = Sas.derive(peerLeafDer, nonceI, localCertDer, nonceR)

        val finish: (Boolean) -> PairingResult = { accept ->
            // Step 4: responder's final decision.
            val cB = PairingConfirm.newBuilder().setOutcome(if (accept) ACCEPT else REJECT)
            if (!accept) cB.setRejectReason(PairingRejectReason.PAIRING_REJECT_REASON_USER_REJECTED)
            write(output, Envelope.newBuilder().setPairingConfirm(cB))
            if (accept) {
                trustStore.pin(peerDeviceId, peerCert)
                PairingResult.PINNED
            } else {
                PairingResult.REJECTED_LOCALLY
            }
        }

        return if (qrPath) resolved(finish(true)) else PendingPairing(sas, null, finish)
    }

    private fun resolved(result: PairingResult) = PendingPairing(null, result, null)

    private fun mapReject(reason: PairingRejectReason): PairingResult = when (reason) {
        PairingRejectReason.PAIRING_REJECT_REASON_IDENTITY_CHANGED -> PairingResult.IDENTITY_CHANGED
        PairingRejectReason.PAIRING_REJECT_REASON_INVALID_TOKEN -> PairingResult.INVALID_TOKEN
        PairingRejectReason.PAIRING_REJECT_REASON_RATE_LIMITED -> PairingResult.RATE_LIMITED
        PairingRejectReason.PAIRING_REJECT_REASON_TIMEOUT -> PairingResult.TIMEOUT
        PairingRejectReason.PAIRING_REJECT_REASON_USER_REJECTED -> PairingResult.REJECTED_BY_PEER
        PairingRejectReason.PAIRING_REJECT_REASON_PROTOCOL_INCOMPATIBLE -> PairingResult.PROTOCOL_ERROR
        else -> PairingResult.REJECTED_BY_PEER
    }

    private fun bs(b: ByteArray): ByteString = ByteString.copyFrom(b)

    private fun write(out: OutputStream, env: Envelope.Builder) =
        FrameStream.write(out, env.setProtocolVersion(1).build())

    private fun read(input: InputStream): Envelope? = FrameStream.read(input)

    private fun writeResponseReject(out: OutputStream, reason: PairingRejectReason) = write(
        out,
        Envelope.newBuilder().setPairingResponse(
            PairingResponse.newBuilder().setOutcome(REJECT).setRejectReason(reason),
        ),
    )

    private fun writeConfirmReject(out: OutputStream, reason: PairingRejectReason) = write(
        out,
        Envelope.newBuilder().setPairingConfirm(
            PairingConfirm.newBuilder().setOutcome(REJECT).setRejectReason(reason),
        ),
    )

    private fun certFromDer(der: ByteArray): X509Certificate =
        CertificateFactory.getInstance("X.509")
            .generateCertificate(der.inputStream()) as X509Certificate
}

/**
 * A single-use, TTL-bounded QR token validator (`QR_TOKEN_TTL`). Constructed by the displaying
 * side when it renders a QR; consumed once by the matching `PairingRequest`.
 */
class QrTokenPolicy(
    private val token: ByteArray,
    private val expiresAtEpochMs: Long,
    private val now: () -> Long = System::currentTimeMillis,
) : TokenPolicy {
    private var used = false

    @Synchronized
    override fun consume(presented: ByteArray): Boolean {
        if (used || now() > expiresAtEpochMs) return false
        if (!MessageDigest.isEqual(presented, token)) return false
        used = true
        return true
    }
}
