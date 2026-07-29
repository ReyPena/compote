import Foundation
import Network
import Security
import Observation
import CompoteProtocol
import CompoteTransport

// MARK: - Production blocking frame transport

/// Blocking `FrameTransport` over a live, already-`.ready` mutual-TLS `NWConnection` — the
/// production twin of the interop rig's `BlockingNWFrameTransport`. Wraps `FramedConnection`'s
/// async `send`/`receiveOne` and blocks the calling thread on a `DispatchSemaphore` until each
/// frame is handed off / decoded, turning Network.framework's async stream into the synchronous,
/// one-frame-at-a-time contract that `Pairing`/`Connection.establishOrPair` expect.
///
/// The connection's I/O callbacks run on its own dedicated serial queue (set by whoever called
/// `connection.start(queue:)`), while `establishOrPair` drives the transport from a *different*
/// background thread — so the semaphore wait never deadlocks against the queue that signals it.
final class NWBlockingFrameTransport: FrameTransport, @unchecked Sendable {
    private let framed: FramedConnection
    /// Bounds a stalled peer (`PAIRING_TIMEOUT` is 120s; give a small margin) so a phone that
    /// opens the socket then sends nothing fails loud rather than hanging the pairing thread.
    private static let frameTimeout: TimeInterval = 130

    init(connection: NWConnection) { self.framed = FramedConnection(connection: connection) }

    func writeFrame(_ env: CompoteEnvelope) throws {
        let sem = DispatchSemaphore(value: 0)
        var sendError: Error?
        framed.send(env) { error in sendError = error; sem.signal() }
        if sem.wait(timeout: .now() + Self.frameTimeout) == .timedOut {
            throw ListenerError.timeout("writeFrame")
        }
        if let sendError { throw sendError }
    }

    func readFrame() throws -> CompoteEnvelope? {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<CompoteEnvelope, Error>?
        framed.receiveOne { r in result = r; sem.signal() }
        if sem.wait(timeout: .now() + Self.frameTimeout) == .timedOut {
            throw ListenerError.timeout("readFrame")
        }
        switch result! {
        case .success(let env): return env
        case .failure(let error):
            if case FrameError.truncated = error { return nil }   // clean EOF at a frame boundary
            throw error
        }
    }
}

enum ListenerError: Error, CustomStringConvertible {
    case timeout(String)
    case certUnavailable

    var description: String {
        switch self {
        case .timeout(let w): return "listener timed out waiting for \(w)"
        case .certUnavailable: return "peer TLS certificate unavailable after handshake"
        }
    }
}

// MARK: - Real (network) responder pairing session

/// One responder pairing attempt against a REAL, already-established inbound `NWConnection` (the
/// production analogue of the DEBUG `LoopbackPairingSession`). `run()` drives
/// `Connection.establishOrPair` in the responder role off-main over `NWBlockingFrameTransport`;
/// `teardown()` cancels the socket idempotently and no thread/socket leaks.
///
/// Runs in SAS mode (`tokenPolicy: nil`): a manual-IP / QR-dialed initiator that does the
/// commit-then-reveal SAS choreography reaches the S1′ confirm with a genuinely derived code. (The
/// QR-token auto-pin *responder* mode is a deliberate follow-up — the token is carried in the QR
/// for the initiator's dial + fingerprint verification.)
final class RealPairingSession: ResponderPairingSession, @unchecked Sendable {
    let peerNameHint: String
    let fileVaultOff: Bool

    private let connection: NWConnection
    private let appDevice: DeviceIdentity
    private let appIdentity: CompoteIdentity
    private let trustStore: TrustStore
    private let onEnd: @Sendable () -> Void

    private let lock = NSLock()
    private var tornDown = false

    init(connection: NWConnection,
         appDevice: DeviceIdentity,
         appIdentity: CompoteIdentity,
         trustStore: TrustStore,
         peerNameHint: String,
         fileVaultOff: Bool,
         onEnd: @escaping @Sendable () -> Void) {
        self.connection = connection
        self.appDevice = appDevice
        self.appIdentity = appIdentity
        self.trustStore = trustStore
        self.peerNameHint = peerNameHint
        self.fileVaultOff = fileVaultOff
        self.onEnd = onEnd
    }

    func run() async throws -> Established {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                do { cont.resume(returning: try self.runBlocking()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    private func runBlocking() throws -> Established {
        guard let peerLeafDER = ListenerService.presentedLeafDER(connection) else {
            throw ListenerError.certUnavailable
        }
        return try Connection.establishOrPair(
            transport: NWBlockingFrameTransport(connection: connection),
            localDevice: appDevice,
            localIdentity: appIdentity,
            presentedLeafDER: peerLeafDER,
            trustStore: trustStore,
            isInitiator: false,
            tokenPolicy: nil)   // SAS mode — see type doc.
    }

    func teardown() {
        lock.lock()
        if tornDown { lock.unlock(); return }
        tornDown = true
        lock.unlock()
        connection.cancel()   // unblocks any in-flight blocking read/write in runBlocking()
        onEnd()
    }
}

// MARK: - Listener service (real NWListener + Bonjour advertiser)

/// Owns the app's real inbound network path: an `NWListener` with the app's mutual-TLS
/// `SecIdentity` (via `DeviceIdentity`/`SecIdentityFactory`), advertising `_compote._tcp` over
/// Bonjour, that accepts real inbound `NWConnection`s and feeds each into the responder pairing
/// flow. This is the production replacement for the DEBUG in-process loopback.
///
/// `@MainActor`-isolated UI state (`status`, `boundHost`, `boundPort`); all Network.framework work
/// runs on a dedicated serial queue and only hops back to the main actor to publish state / hand a
/// `Sendable` session to the coordinator.
@MainActor
@Observable
final class ListenerService {
    enum Status: Equatable {
        case idle
        case starting
        /// Bound + advertising on `host:port` (Local Network granted, or grant not required).
        case advertising(host: String, port: UInt16)
        /// The macOS Local-Network policy denied advertising/discovery (MR1).
        case denied
        case failed(String)
    }

    private(set) var status: Status = .idle
    private(set) var boundHost: String?
    private(set) var boundPort: UInt16?

    /// Fired (on the main actor) when a real inbound connection is ready to pair — the coordinator
    /// starts this session as the responder. Only one session is live at a time.
    var onInboundSession: ((RealPairingSession) -> Void)?
    /// Fired (on the main actor) once the listener binds + advertises, carrying the real endpoint.
    var onAdvertising: ((_ host: String, _ port: UInt16) -> Void)?
    /// Fired (on the main actor) when Local-Network access is denied (drives the MR1 banner).
    var onDenied: (() -> Void)?

    private let device: DeviceIdentity
    private let identity: CompoteIdentity
    private let trustStore: TrustStore
    private let queue = DispatchQueue(label: "app.compote.listener")

    private var listener: NWListener?
    private var pairingInFlight = false

    init(device: DeviceIdentity, identity: CompoteIdentity, trustStore: TrustStore) {
        self.device = device
        self.identity = identity
        self.trustStore = trustStore
    }

    /// Starts (idempotently) the real listener + Bonjour advertisement on an ephemeral port.
    /// Advertising surfaces the macOS Local-Network prompt on first use.
    func start() {
        guard listener == nil else { return }
        status = .starting

        var txt = NWTXTRecord()
        txt["did"] = device.deviceID
        let service = NWListener.Service(name: device.deviceID,
                                         type: BonjourDiscovery.serviceType,
                                         txtRecord: txt)

        do {
            // These closures run on the listener's dedicated `queue`, NOT the main actor. They are
            // marked `@Sendable` so they are formed as non-isolated (otherwise, being created in a
            // `@MainActor` method, Swift infers main-actor isolation and the runtime traps when
            // Network.framework invokes them off-main). Each forwards to a `nonisolated` handler
            // that hops back to `@MainActor` before touching UI state.
            listener = try TlsEndpoint.listen(
                identity: device, trustStore: trustStore, expectedDeviceID: nil, on: 0,
                service: service, queue: queue,
                stateHandler: { @Sendable [weak self] state in self?.handleListenerState(state) },
                ready: { @Sendable [weak self] port in self?.publishAdvertising(port: port) },
                onConnection: { @Sendable [weak self] conn in self?.handleInbound(conn) })
        } catch {
            let message = String(describing: error)
            Task { @MainActor [weak self] in self?.status = .failed(message) }
        }
    }

    /// Cancels the listener and stops advertising. Idempotent; no socket leak.
    func stop() {
        listener?.cancel()
        listener = nil
        status = .idle
    }

    // MARK: - Listener lifecycle (runs on `queue`)

    /// Bind succeeded (from the queue-run `ready` callback): resolve the host and publish the real
    /// advertised endpoint on the main actor.
    private nonisolated func publishAdvertising(port: UInt16) {
        let host = ListenerService.primaryIPv4() ?? ProcessInfo.processInfo.hostName
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.boundHost = host
            self.boundPort = port
            self.status = .advertising(host: host, port: port)
            self.onAdvertising?(host, port)
        }
    }

    private nonisolated func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .waiting(let error):
            // A Local-Network policy denial surfaces here (mDNS advertisement blocked) rather than
            // as a hard bind failure. Treat a policy-shaped error as denied → MR1.
            if ListenerService.isPolicyDenied(error) {
                Task { @MainActor [weak self] in
                    self?.status = .denied
                    self?.onDenied?()
                }
            }
        case .failed(let error):
            let message = String(describing: error)
            let denied = ListenerService.isPolicyDenied(error)
            Task { @MainActor [weak self] in
                if denied { self?.status = .denied; self?.onDenied?() }
                else { self?.status = .failed(message) }
            }
        default:
            break
        }
    }

    // MARK: - Inbound connections (runs on `queue`)

    private nonisolated func handleInbound(_ conn: NWConnection) {
        let connQueue = DispatchQueue(label: "app.compote.inbound.\(UUID().uuidString)")
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                conn.stateUpdateHandler = { _ in }   // detach; I/O errors surface via FramedConnection
                self?.acceptReady(conn)
            case .failed, .cancelled:
                conn.cancel()
            default:
                break
            }
        }
        conn.start(queue: connQueue)
    }

    private nonisolated func acceptReady(_ conn: NWConnection) {
        Task { @MainActor [weak self] in
            guard let self else { conn.cancel(); return }
            // One pairing at a time: drop extra inbound while a session is live.
            guard !self.pairingInFlight else { conn.cancel(); return }
            self.pairingInFlight = true
            let session = RealPairingSession(
                connection: conn,
                appDevice: self.device,
                appIdentity: self.identity,
                trustStore: self.trustStore,
                peerNameHint: "your phone",
                fileVaultOff: false,
                onEnd: { [weak self] in
                    Task { @MainActor in self?.pairingInFlight = false }
                })
            self.onInboundSession?(session)
        }
    }

    // MARK: - Helpers

    /// Extracts the DER of the leaf certificate the peer presented on this live mutual-TLS
    /// connection, from the connection's own established TLS metadata (macOS 10.14+).
    nonisolated static func presentedLeafDER(_ connection: NWConnection) -> [UInt8]? {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        var der: [UInt8]?
        let ok = sec_protocol_metadata_access_peer_certificate_chain(tls.securityProtocolMetadata) { certificate in
            if der == nil {
                let secCert = sec_certificate_copy_ref(certificate).takeRetainedValue()
                der = [UInt8](SecCertificateCopyData(secCert) as Data)
            }
        }
        return ok ? der : nil
    }

    /// The first non-loopback IPv4 address (preferring `en0`), for the QR `ep` + the shown
    /// add-by-IP address. Falls back to `nil` (caller uses the `.local` hostname).
    nonisolated static func primaryIPv4() -> String? {
        var result: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & IFF_UP) == IFF_UP, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let ok = getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count),
                                 nil, 0, NI_NUMERICHOST) == 0
            guard ok else { continue }
            let addr = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            guard !addr.isEmpty else { continue }
            if strcmp(cur.pointee.ifa_name, "en0") == 0 { return addr }   // prefer primary Wi-Fi/Ethernet
            if fallback == nil { fallback = addr }
        }
        result = fallback
        return result
    }

    /// Heuristic: does this `NWError` look like a Local-Network privacy (TCC) denial?
    nonisolated static func isPolicyDenied(_ error: NWError) -> Bool {
        switch error {
        case .dns(let code):
            // kDNSServiceErr_PolicyDenied == -65570
            return code == -65570
        case .posix(let code):
            return code == .EPERM || code == .EACCES
        default:
            return String(describing: error).localizedCaseInsensitiveContains("denied")
        }
    }
}
