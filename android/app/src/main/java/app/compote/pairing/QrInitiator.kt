package app.compote.pairing

import app.compote.protocol.gen.DeviceType
import app.compote.protocol.gen.Identity
import app.compote.transport.Connection
import app.compote.transport.DeviceIdentity
import app.compote.transport.Established
import app.compote.transport.PairingResult
import app.compote.transport.PinningTrustManager
import app.compote.transport.QrToken
import app.compote.transport.Tls
import app.compote.transport.TrustStore
import javax.net.ssl.SSLSocket

/**
 * The QR pairing path, initiator side (PROTOCOL.md §5.2 / design §5.3). Given a parsed
 * [QrToken] — from a real camera scan or the dev inject, identical downstream — it dials the
 * encoded endpoint over mutual TLS and runs [Connection.establishOrPair] with the scanned `token`
 * and `expectedFingerprint`. The transport fails closed: the presented leaf cert's SHA-256 MUST
 * equal the QR `fp` or the attempt resolves `FINGERPRINT_MISMATCH` before any pin is written, so the
 * QR path pins DIRECTLY with no digit compare and never false-pins a mismatched identity.
 *
 * Runs blocking socket I/O; MUST be called off the main thread. The socket is always closed before
 * returning, on every path, so a scan/inject cycle leaks no socket.
 */
object QrInitiator {
    private fun identity(deviceId: String): Identity =
        Identity.newBuilder()
            .setDeviceId(deviceId)
            .setDeviceType(DeviceType.DEVICE_TYPE_PHONE)
            .setProtocolVersion(1)
            .addAllIncomingCapabilities(listOf("compote.pairing"))
            .addAllOutgoingCapabilities(listOf("compote.pairing"))
            .build()

    /**
     * Dials [token]'s endpoint and drives the QR pairing exchange to a terminal [PairingResult].
     * [phone] is the local initiator identity; [store] is the trust store that is pinned to iff the
     * fingerprint matches AND both sides accept. Pinning under `token.deviceId` — the identity the
     * QR asserted — is left entirely to the transport (`establishOrPair`).
     */
    fun dial(
        token: QrToken,
        store: TrustStore,
        phone: DeviceIdentity = DeviceIdentity.generate(deviceId = "compote-phone"),
    ): PairingResult {
        val ctx = Tls.sslContext(phone, PinningTrustManager(store, expectedDeviceId = token.deviceId))
        val socket = (ctx.socketFactory.createSocket(token.host, token.port) as SSLSocket).apply {
            enabledProtocols = arrayOf("TLSv1.3")
        }
        return try {
            val est = Connection.establishOrPair(
                socket, phone, identity(phone.deviceId), store,
                token = token.token, expectedFingerprint = token.fingerprint,
            )
            // The QR path resolves synchronously inside the transport (no human SAS step): the
            // pending is already resolved with the terminal result.
            val pending = (est as Established.NeedsPairing).pending
            pending.result ?: pending.confirm()
        } finally {
            runCatching { socket.close() }
        }
    }
}
