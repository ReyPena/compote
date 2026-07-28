import Foundation
import Network

/// Advertises and browses Compote peers over mDNS/Bonjour via Network.framework, behind the
/// same `Discovery` contract the JVM side (`UdpBeacon`) implements.
///
/// Uses its own service type `_compote._tcp` (never `_kdeconnect._*`) with a TXT record carrying
/// the advertising device's `deviceID` under the `did` key.
///
/// NOTE: On macOS 15+, resolving/browsing Bonjour services can trigger the Local Network privacy
/// (TCC) prompt. A headless/non-interactive test run may not be able to grant that prompt, in
/// which case browsing silently yields no results. Manual add-by-IP (`TlsEndpoint.connect`)
/// remains the always-available fallback and does not depend on Bonjour/TCC at all.
public final class BonjourDiscovery: Discovery, @unchecked Sendable {

    /// Compote's own Bonjour service type. Intentionally distinct from `_kdeconnect._*`.
    public static let serviceType = "_compote._tcp"

    private static let deviceIDTXTKey = "did"

    private let queue: DispatchQueue

    public init(queueLabel: String = "app.compote.transport.bonjour") {
        self.queue = DispatchQueue(label: queueLabel)
    }

    // MARK: - Advertise

    /// Advertises `deviceID` on `tcpPort` over Bonjour. Returns a handle whose `cancel()` stops
    /// advertising and tears down the underlying `NWListener`.
    ///
    /// `allowLocalEndpointReuse` is set so this advertisement-only listener can share `tcpPort`
    /// with the real TCP/TLS listener (`TlsEndpoint.listen`) that is presumably already bound
    /// there in production; this component does not itself serve application traffic.
    public func advertise(deviceID: String, tcpPort: UInt16) -> DiscoveryHandle {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true

        let nwPort = NWEndpoint.Port(rawValue: tcpPort) ?? .any

        let listener: NWListener
        do {
            listener = try NWListener(using: params, on: nwPort)
        } catch {
            // Nothing to advertise; return a no-op handle rather than crashing the caller.
            return DiscoveryHandle(onCancel: {})
        }

        var txt = NWTXTRecord()
        txt[Self.deviceIDTXTKey] = deviceID
        listener.service = NWListener.Service(name: deviceID, type: Self.serviceType, txtRecord: txt)

        // This listener exists only to register the Bonjour service; it carries no application
        // traffic, so any incoming connection on it is dropped immediately.
        listener.newConnectionHandler = { connection in
            connection.cancel()
        }

        listener.start(queue: queue)
        return DiscoveryHandle(onCancel: { listener.cancel() })
    }

    // MARK: - Browse

    /// Browses for `_compote._tcp` peers, delivering a `DiscoveredPeer` per resolved result on
    /// an arbitrary queue. Returns a handle whose `cancel()` stops browsing and cancels any
    /// in-flight resolution connections.
    public func browse(onPeer: @escaping (DiscoveredPeer) -> Void) -> AutoCloseableToken {
        let params = NWParameters()
        params.includePeerToPeer = true

        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil),
            using: params
        )

        let resolveLock = NSLock()
        var resolveConnections: [ObjectIdentifier: NWConnection] = [:]

        browser.browseResultsChangedHandler = { [queue] results, _ in
            for result in results {
                guard let deviceID = Self.deviceID(from: result.metadata) else { continue }
                Self.resolve(
                    result: result,
                    deviceID: deviceID,
                    queue: queue,
                    onPeer: onPeer,
                    register: { key, connection in
                        resolveLock.lock()
                        resolveConnections[key] = connection
                        resolveLock.unlock()
                    },
                    unregister: { key in
                        resolveLock.lock()
                        resolveConnections.removeValue(forKey: key)
                        resolveLock.unlock()
                    }
                )
            }
        }

        browser.start(queue: queue)

        return DiscoveryHandle(onCancel: {
            browser.cancel()
            resolveLock.lock()
            let inFlight = Array(resolveConnections.values)
            resolveConnections.removeAll()
            resolveLock.unlock()
            inFlight.forEach { $0.cancel() }
        })
    }

    // MARK: - Resolution

    /// Resolves a browsed `.service` endpoint to a concrete host/port by opening a throwaway
    /// `NWConnection` and reading its `currentPath.remoteEndpoint` once ready. The connection is
    /// cancelled immediately after (or instead of, on failure) yielding a peer.
    private static func resolve(
        result: NWBrowser.Result,
        deviceID: String,
        queue: DispatchQueue,
        onPeer: @escaping (DiscoveredPeer) -> Void,
        register: @escaping (ObjectIdentifier, NWConnection) -> Void,
        unregister: @escaping (ObjectIdentifier) -> Void
    ) {
        let connection = NWConnection(to: result.endpoint, using: .tcp)
        let key = ObjectIdentifier(connection)
        register(key, connection)

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if case let .hostPort(host, port)? = connection.currentPath?.remoteEndpoint {
                    onPeer(DiscoveredPeer(deviceID: deviceID, host: hostString(from: host), port: port.rawValue))
                }
                unregister(key)
                connection.cancel()
            case .failed, .cancelled:
                unregister(key)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private static func deviceID(from metadata: NWBrowser.Result.Metadata) -> String? {
        guard case let .bonjour(txtRecord) = metadata else { return nil }
        guard case let .string(value)? = txtRecord.getEntry(for: deviceIDTXTKey) else { return nil }
        return value
    }

    private static func hostString(from host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let address):
            return "\(address)"
        case .ipv6(let address):
            return "\(address)"
        case .name(let name, _):
            return name
        @unknown default:
            return "\(host)"
        }
    }
}
