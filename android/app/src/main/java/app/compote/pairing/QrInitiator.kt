package app.compote.pairing

import app.compote.transport.DeviceIdentity
import app.compote.transport.PairingResult
import app.compote.transport.QrToken
import app.compote.transport.TrustStore

/**
 * The QR pairing path, initiator side (PROTOCOL.md §5.2 / design §5.3). Thin adapter over the real
 * [PeerDial]: given a parsed [QrToken] it dials the encoded endpoint over mutual TLS and runs the
 * token+fingerprint exchange. The transport fails closed — the presented leaf's SHA-256 MUST equal
 * the QR `fp` or the attempt resolves `FINGERPRINT_MISMATCH` before any pin — so the QR path pins
 * DIRECTLY with no digit compare and never false-pins a mismatched identity.
 *
 * Runs blocking socket I/O; MUST be called off the main thread. The socket is always closed before
 * returning (see [PeerDial.qr]).
 */
object QrInitiator {
    fun dial(
        token: QrToken,
        store: TrustStore,
        phone: DeviceIdentity = DeviceIdentity.generate(deviceId = "compote-phone"),
    ): PairingResult = PeerDial(phone, store).qr(token)
}
