import Foundation
import CompoteProtocol

/// Result of the pairing-aware post-TLS handshake (`Connection.establishOrPair`).
/// A pinned, matching peer is `.ready` (the existing reconnect path); an unpinned (or
/// identity-changed) peer is `.needsPairing`, carrying a `PendingPairing` for the caller to drive.
/// Mirrors the JVM `Established` sealed interface.
public enum Established: Sendable {
    case ready(Session)
    case needsPairing(peer: CompoteIdentity, negotiated: Set<String>, pending: PendingPairing)
}

public enum ConnectionError: Error, Equatable, Sendable {
    case peerClosedBeforeIdentity
    case unexpectedBody(String)
}

/// Pairing-aware establishment (PROTOCOL.md §5–§6) over an already-established mutual-TLS
/// `FrameTransport`. The Swift analogue of the JVM `Connection.establishOrPair`.
public enum Connection {
    /// Exchanges `Identity`, evaluates the peer's presented leaf cert under its `device_id`, and:
    /// - **pinned & DER matches** → `.ready` (existing reconnect path, no pairing).
    /// - **unpinned** or **pinned & DER differs** → `.needsPairing`; the caller drives
    ///   `pending.confirm()` / `pending.reject()`. The dialer (TLS client) is the pairing initiator,
    ///   the accepter is the responder. An identity-changed responder rejects with `IDENTITY_CHANGED`.
    ///
    /// `presentedLeafDER` is the peer's leaf cert DER exactly as observed on this TLS connection
    /// (the caller supplies it from the TLS layer). `token` + `expectedFingerprint` (QR path,
    /// initiator side — the scanned token and `fp`; the fingerprint is verified against the
    /// presented leaf before any auto-pin), `tokenPolicy` (QR displayed, responder side) and
    /// `rateLimiter` are forwarded to `Pairing`.
    public static func establishOrPair(
        transport: FrameTransport,
        localDevice: DeviceIdentity,
        localIdentity: CompoteIdentity,
        presentedLeafDER: [UInt8],
        trustStore: TrustStore,
        isInitiator: Bool,
        token: Data? = nil,
        expectedFingerprint: String? = nil,
        tokenPolicy: TokenPolicy? = nil,
        rateLimiter: RateLimiter? = nil,
        allowSasFallback: Bool = false
    ) throws -> Established {
        // Identity exchange (mirrors JVM Handshake.exchange): send ours, read the peer's.
        var identityEnv = CompoteEnvelope()
        identityEnv.protocolVersion = 1
        identityEnv.identity = localIdentity
        try transport.writeFrame(identityEnv)

        guard let peerEnv = try transport.readFrame() else {
            throw ConnectionError.peerClosedBeforeIdentity
        }
        guard case .identity(let peer)? = peerEnv.body else {
            throw ConnectionError.unexpectedBody(String(describing: peerEnv.body))
        }

        let negotiated = Negotiation.negotiate(local: localIdentity, peer: peer)
        let trust = trustStore.evaluate(deviceID: peer.deviceID, presentedDER: presentedLeafDER)
        if trust == .trusted {
            return .ready(Session(peer: peer, negotiated: negotiated, trust: trust))
        }

        let pending: PendingPairing
        if isInitiator {
            pending = Pairing.initiator(
                transport: transport,
                localDevice: localDevice,
                peerLeafDER: presentedLeafDER,
                peerDeviceID: peer.deviceID,
                trustStore: trustStore,
                token: token,
                expectedFingerprint: expectedFingerprint
            )
        } else {
            pending = Pairing.responder(
                transport: transport,
                localDevice: localDevice,
                peerLeafDER: presentedLeafDER,
                peerDeviceID: peer.deviceID,
                trustStore: trustStore,
                tokenPolicy: tokenPolicy,
                rateLimiter: rateLimiter,
                allowSasFallback: allowSasFallback
            )
        }
        return .needsPairing(peer: peer, negotiated: negotiated, pending: pending)
    }
}
