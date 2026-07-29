import Foundation
import Network
import Security

public enum TlsEndpointError: Error, CustomStringConvertible {
    case identityCreationFailed(String)
    case listenerCreationFailed(String)

    public var description: String {
        switch self {
        case .identityCreationFailed(let m): return "TLS local identity creation failed: \(m)"
        case .listenerCreationFailed(let m): return "NWListener creation failed: \(m)"
        }
    }
}

/// Builds Network.framework TLS 1.3 endpoints (listener + connection) that present a local
/// `SecIdentity` and enforce cert-DER pinning through a `sec_protocol_options_set_verify_block`.
public enum TlsEndpoint {

    // MARK: - TLS options with pin verify block

    /// Builds the shared TLS options: local identity, TLS 1.3 pinned both ends, and the pin verify block.
    private static func makeTLSOptions(
        identity: DeviceIdentity,
        trustStore: TrustStore,
        expectedDeviceID: String?,
        isServer: Bool
    ) throws -> NWProtocolTLS.Options {
        let secIdentity = try SecIdentityFactory.makeSecIdentity(from: identity)
        guard let secIdentityRef = sec_identity_create(secIdentity) else {
            throw TlsEndpointError.identityCreationFailed("sec_identity_create returned nil")
        }

        let tlsOptions = NWProtocolTLS.Options()
        let sec = tlsOptions.securityProtocolOptions

        sec_protocol_options_set_local_identity(sec, secIdentityRef)
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv13)

        if isServer {
            // Mutual auth: require and request the client certificate.
            sec_protocol_options_set_peer_authentication_required(sec, true)
        }

        // Capture only Sendable values for the verify block.
        let store = trustStore
        let expected = expectedDeviceID

        sec_protocol_options_set_verify_block(sec, { (_ metadata: sec_protocol_metadata_t,
                                                      _ secTrust: sec_trust_t,
                                                      _ complete: @escaping sec_protocol_verify_complete_t) in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()

            // Extract the presented leaf certificate DER.
            guard let leafDER = Self.leafCertificateDER(from: trust) else {
                // No presentable leaf -> cannot verify a pin. Reject when a pin is expected;
                // for incoming (expected == nil) there is nothing to compare, still reject a
                // handshake that presents no cert at all under mutual auth.
                complete(false)
                return
            }

            if let expectedID = expected {
                // Outgoing / pin-enforced side: proceed unless the pin says the cert CHANGED.
                let verdict = store.evaluate(deviceID: expectedID, presentedDER: leafDER)
                complete(verdict != .changed)
            } else {
                // Incoming side: accept at TLS; the app layer evaluates trust after the
                // identity exchange (device_id is not yet known at this point).
                complete(true)
            }
        }, DispatchQueue.global())

        return tlsOptions
    }

    /// Returns the DER bytes of the leaf certificate (index 0) of a SecTrust, or nil.
    private static func leafCertificateDER(from trust: SecTrust) -> [UInt8]? {
        if #available(macOS 12.0, *) {
            guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = chain.first else { return nil }
            return [UInt8](SecCertificateCopyData(leaf) as Data)
        } else {
            guard let leaf = SecTrustGetCertificateAtIndex(trust, 0) else { return nil }
            return [UInt8](SecCertificateCopyData(leaf) as Data)
        }
    }

    // MARK: - Listener

    /// Binds a mutual-TLS `NWListener`. Pass `service` to additionally advertise the listener's
    /// bound port over Bonjour (so real peers can discover it); pass `stateHandler` to observe the
    /// full listener lifecycle (e.g. the app layer detecting a Local-Network `PolicyDenied` from a
    /// `.waiting`/`.failed` transition — `ready` alone only signals a successful bind). `queue`
    /// governs the listener's own callbacks (state + `newConnectionHandler`).
    public static func listen(
        identity: DeviceIdentity,
        trustStore: TrustStore,
        expectedDeviceID: String?,
        on port: UInt16,
        service: NWListener.Service? = nil,
        queue: DispatchQueue = .global(),
        stateHandler: ((NWListener.State) -> Void)? = nil,
        ready: @escaping (UInt16) -> Void,
        onConnection: @escaping (NWConnection) -> Void
    ) throws -> NWListener {
        let tls = try makeTLSOptions(identity: identity, trustStore: trustStore,
                                     expectedDeviceID: expectedDeviceID, isServer: true)
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        params.allowLocalEndpointReuse = true
        if service != nil { params.includePeerToPeer = true }

        let listener: NWListener
        do {
            if let nwPort = NWEndpoint.Port(rawValue: port) {
                listener = try NWListener(using: params, on: nwPort)
            } else {
                listener = try NWListener(using: params)
            }
        } catch {
            throw TlsEndpointError.listenerCreationFailed(String(describing: error))
        }

        // Advertising the service over Bonjour is what surfaces the macOS Local-Network prompt on
        // first use; the listener still serves real application traffic on its bound port.
        if let service { listener.service = service }

        listener.stateUpdateHandler = { state in
            stateHandler?(state)
            if case .ready = state {
                let actual = listener.port?.rawValue ?? port
                ready(actual)
            }
        }
        listener.newConnectionHandler = onConnection
        listener.start(queue: queue)
        return listener
    }

    // MARK: - Connection

    public static func connect(
        identity: DeviceIdentity,
        trustStore: TrustStore,
        expectedDeviceID: String?,
        host: String,
        port: UInt16
    ) -> NWConnection {
        let tls: NWProtocolTLS.Options
        do {
            tls = try makeTLSOptions(identity: identity, trustStore: trustStore,
                                     expectedDeviceID: expectedDeviceID, isServer: false)
        } catch {
            // Surface the failure through a connection that will fail fast rather than crashing.
            // Callers observe .failed via the state update handler.
            let params = NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options())
            return NWConnection(host: NWEndpoint.Host(host),
                                port: NWEndpoint.Port(rawValue: port) ?? .any,
                                using: params)
        }
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        return NWConnection(host: NWEndpoint.Host(host),
                            port: NWEndpoint.Port(rawValue: port) ?? .any,
                            using: params)
    }
}
