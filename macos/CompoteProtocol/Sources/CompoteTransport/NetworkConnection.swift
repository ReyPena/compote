import Foundation
import Network
import Security
import CompoteProtocol

public enum NetworkConnectionError: Error, CustomStringConvertible, Sendable {
    /// The connection entered `.waiting(error)` before reaching `.ready`.
    ///
    /// CARRIED-FORWARD FIX: on macOS Ventura+, a pin-rejected (or otherwise failed) TLS
    /// handshake surfaces as `NWConnection.state == .waiting(error)`, not `.failed`. Treating
    /// `.waiting` during the handshake phase as an indefinite "keep waiting" state would hang
    /// forever on a rejected handshake instead of failing loud. See Apple forum thread 719427.
    case handshakeWaitingFailed(String)
    case handshakeFailed(String)
    case connectionCancelledBeforeReady
    case peerClosedBeforeIdentity
    case unexpectedBody(String)
    /// The connection reached `.ready` but its TLS metadata did not yield a peer certificate.
    /// This should not happen for a completed mutual-TLS handshake; surfaced rather than
    /// silently treating the peer as untrusted.
    case peerCertificateUnavailable

    public var description: String {
        switch self {
        case .handshakeWaitingFailed(let m): return "TLS handshake failed (.waiting): \(m)"
        case .handshakeFailed(let m): return "TLS handshake failed: \(m)"
        case .connectionCancelledBeforeReady: return "connection was cancelled before the TLS handshake completed"
        case .peerClosedBeforeIdentity: return "peer closed the connection before sending its Identity"
        case .unexpectedBody(let d): return "expected an Identity envelope, got \(d)"
        case .peerCertificateUnavailable: return "peer TLS certificate metadata unavailable after handshake"
        }
    }
}

/// Runs the post-TLS handshake over an established mutual-TLS `NWConnection` and evaluates trust.
/// Mirrors the JVM `Connection.establish` contract exactly.
public enum NetworkConnection {

    /// Runs the post-TLS handshake over an established mutual-TLS socket and evaluates trust.
    /// Ensures the TLS handshake has completed (so the peer cert is available), exchanges Identity,
    /// then evaluates the presented leaf cert against the trust store under the peer's device_id.
    ///
    /// For incoming connections the returned Session may carry `trust == .changed` or `.unknown`.
    /// The caller MUST drop the connection when `trust == .changed`, and MUST NOT act on an
    /// `.unknown` peer until it has been paired/pinned. `establish` deliberately does not reject
    /// these itself.
    ///
    /// `connection` must not have been started yet (`establish` owns setting the state-update
    /// handler and calling `start`, on a dedicated serial `DispatchQueue`).
    public static func establish(
        connection: NWConnection,
        localIdentity: CompoteIdentity,
        trustStore: TrustStore,
        completion: @escaping (Result<Session, Error>) -> Void
    ) {
        let finishLock = NSLock()
        var finished = false
        let finish: (Result<Session, Error>) -> Void = { result in
            finishLock.lock()
            let alreadyFinished = finished
            finished = true
            finishLock.unlock()
            guard !alreadyFinished else { return }
            completion(result)
        }

        // Per Task 2's fix: NWConnections used by this layer run on their own serial queue.
        let queue = DispatchQueue(label: "compote.network-connection.\(UUID().uuidString)")

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                // Detach: further state churn (post-identity-exchange) is not this call's concern;
                // I/O errors from here on are surfaced through FramedConnection's own completions.
                connection.stateUpdateHandler = { _ in }
                exchangeIdentityAndEvaluateTrust(
                    connection: connection,
                    localIdentity: localIdentity,
                    trustStore: trustStore,
                    finish: finish
                )
            case .waiting(let error):
                // CARRIED-FORWARD FIX: `.waiting` during the handshake phase is a hard failure,
                // not an indefinite wait — see `NetworkConnectionError.handshakeWaitingFailed`.
                finish(.failure(NetworkConnectionError.handshakeWaitingFailed(String(describing: error))))
            case .failed(let error):
                finish(.failure(NetworkConnectionError.handshakeFailed(String(describing: error))))
            case .cancelled:
                finish(.failure(NetworkConnectionError.connectionCancelledBeforeReady))
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private static func exchangeIdentityAndEvaluateTrust(
        connection: NWConnection,
        localIdentity: CompoteIdentity,
        trustStore: TrustStore,
        finish: @escaping (Result<Session, Error>) -> Void
    ) {
        let framed = FramedConnection(connection: connection)

        var envelope = CompoteEnvelope()
        envelope.protocolVersion = 1
        envelope.identity = localIdentity

        framed.send(envelope) { sendError in
            if let sendError = sendError {
                finish(.failure(sendError))
                return
            }
            framed.receiveOne { result in
                switch result {
                case .failure(let error):
                    finish(.failure(error))
                case .success(let peerEnvelope):
                    guard case .identity(let peer)? = peerEnvelope.body else {
                        finish(.failure(NetworkConnectionError.unexpectedBody(String(describing: peerEnvelope.body))))
                        return
                    }
                    completeSession(
                        connection: connection,
                        localIdentity: localIdentity,
                        peer: peer,
                        trustStore: trustStore,
                        finish: finish
                    )
                }
            }
        }
    }

    private static func completeSession(
        connection: NWConnection,
        localIdentity: CompoteIdentity,
        peer: CompoteIdentity,
        trustStore: TrustStore,
        finish: @escaping (Result<Session, Error>) -> Void
    ) {
        guard let presentedDER = presentedPeerLeafCertificateDER(connection: connection) else {
            finish(.failure(NetworkConnectionError.peerCertificateUnavailable))
            return
        }
        let trust = trustStore.evaluate(deviceID: peer.deviceID, presentedDER: presentedDER)
        let negotiated = Negotiation.negotiate(local: localIdentity, peer: peer)
        finish(.success(Session(peer: peer, negotiated: negotiated, trust: trust)))
    }

    /// Obtains the DER of the leaf certificate the peer presented during the TLS handshake.
    ///
    /// This reads directly from the connection's own established TLS metadata
    /// (`NWConnection.metadata(definition:)` → `NWProtocolTLS.Metadata.securityProtocolMetadata`
    /// → `sec_protocol_metadata_access_peer_certificate_chain`), which is the *same*
    /// `sec_protocol_metadata_t` the Task-1 verify block observed during the handshake for this
    /// exact connection. No plumbing through `TlsEndpoint`'s verify block is required or added:
    /// this API is available (macOS 10.14+) precisely so the app layer can retrieve the peer
    /// certificate chain of an already-established connection without re-deriving or threading
    /// it through the verify callback.
    private static func presentedPeerLeafCertificateDER(connection: NWConnection) -> [UInt8]? {
        guard let tlsMetadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        var leafDER: [UInt8]?
        let ok = sec_protocol_metadata_access_peer_certificate_chain(tlsMetadata.securityProtocolMetadata) { certificate in
            if leafDER == nil {
                let secCertificate = sec_certificate_copy_ref(certificate).takeRetainedValue()
                leafDER = [UInt8](SecCertificateCopyData(secCertificate) as Data)
            }
        }
        guard ok, let der = leafDER else { return nil }
        return der
    }
}
