import Foundation
import Network
import Security
import Observation
import CompoteProtocol
import CompoteTransport

// MARK: - Errors

/// The app's blocking `FrameTransport` is `CompoteTransport.BlockingNWFrameTransport` — the ONE
/// implementation shared with the interop/test rig (`Sources/CompoteTransport/
/// BlockingNWFrameTransport.swift`). This file no longer carries a private copy.

enum ListenerError: Error, CustomStringConvertible {
    case certUnavailable

    var description: String {
        switch self {
        case .certUnavailable: return "peer TLS certificate unavailable after handshake"
        }
    }
}

// MARK: - Pairing rate limit

/// `PAIRING_RATE_LIMIT` (PROTOCOL.md §5): 5 pairing attempts per 10 minutes, for each device ID and
/// for each source address. Refused attempts are not recorded, so memory stays bounded.
final class PairingRateLimiter: @unchecked Sendable {
    static let maxAttempts = 5
    static let window: TimeInterval = 10 * 60

    private let lock = NSLock()
    private var attempts: [String: [Date]] = [:]

    func allow(deviceID: String, address: String, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        attempts = attempts.compactMapValues { dates in
            let recent = dates.filter { now.timeIntervalSince($0) < Self.window }
            return recent.isEmpty ? nil : recent
        }
        let keys = ["device " + deviceID, "address " + address]
        guard keys.allSatisfy({ (attempts[$0]?.count ?? 0) < Self.maxAttempts }) else { return false }
        for key in keys { attempts[key, default: []].append(now) }
        return true
    }
}

// MARK: - Real (network) responder pairing session

/// One responder pairing attempt against a REAL, already-established inbound `NWConnection` (the
/// production analogue of the DEBUG `LoopbackPairingSession`). `run()` drives
/// `Connection.establishOrPair` in the responder role off-main over `NWBlockingFrameTransport`;
/// `teardown()` cancels the socket idempotently and no thread/socket leaks.
///
/// Serves BOTH inbound dial paths from the same connection (the show-code screen displays a QR *and*
/// a type-in address at once, so the responder can't know in advance which the phone will use):
/// - **QR scan** — the request carries the QR's one-time token; the `tokenPolicy` (the listener's
///   `QrTokenRegistry`) validates it single-use + TTL and the peer auto-pins (no SAS compare; the
///   initiator already verified this Mac's cert fingerprint from the QR's `fp`).
/// - **Add-by-address** — the request carries no token; `allowSasFallback: true` serves the
///   commit-then-reveal SAS path, reaching the S1′ confirm with a genuinely derived 6-digit code.
/// A token that is present but expired/unknown fails closed (`.invalidToken`), never a silent pin.
final class RealPairingSession: ResponderPairingSession, @unchecked Sendable {
    let peerNameHint: String
    let fileVaultOff: Bool

    private let connection: NWConnection
    private let appDevice: DeviceIdentity
    private let appIdentity: CompoteIdentity
    private let trustStore: TrustStore
    private let tokenPolicy: TokenPolicy
    private let rateLimiter: PairingRateLimiter
    private let onEnd: @Sendable (RealPairingSession) -> Void

    private let lock = NSLock()
    private var tornDown = false
    /// The transport reused for both pairing and the subsequent live control channel — stored so
    /// `detachLiveChannel()` hands off the SAME `FramedConnection` (preserving any buffered bytes).
    private var transport: BlockingNWFrameTransport?
    /// Set once the live channel is handed off to a `LiveSession`; teardown then must not cancel the
    /// socket (the `LiveSession` owns it).
    private var detached = false

    init(connection: NWConnection,
         appDevice: DeviceIdentity,
         appIdentity: CompoteIdentity,
         trustStore: TrustStore,
         tokenPolicy: TokenPolicy,
         rateLimiter: PairingRateLimiter,
         peerNameHint: String,
         fileVaultOff: Bool,
         onEnd: @escaping @Sendable (RealPairingSession) -> Void) {
        self.connection = connection
        self.appDevice = appDevice
        self.appIdentity = appIdentity
        self.trustStore = trustStore
        self.tokenPolicy = tokenPolicy
        self.rateLimiter = rateLimiter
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
        let transport = BlockingNWFrameTransport(connection: connection)
        lock.lock(); self.transport = transport; lock.unlock()
        var address = "\(connection.endpoint)"
        if case .hostPort(let host, _) = connection.endpoint { address = "\(host)" }   // the port varies
        return try Connection.establishOrPair(
            transport: transport,
            localDevice: appDevice,
            localIdentity: appIdentity,
            presentedLeafDER: peerLeafDER,
            trustStore: trustStore,
            isInitiator: false,
            tokenPolicy: tokenPolicy,      // QR-scan dials auto-pin against a registered token…
            rateLimiter: ClosureRateLimiter { [rateLimiter, address] in
                rateLimiter.allow(deviceID: $0, address: address)
            },
            allowSasFallback: true)        // …add-by-address dials (no token) take the SAS path.
    }

    /// Hands the kept-open control channel to a `LiveSession`. Reuses the pairing transport so no
    /// bytes buffered after the last pairing frame are lost. Marks the session detached so `teardown()`
    /// leaves the socket to the `LiveSession`. Returns nil if already torn down or before establishment.
    func detachLiveChannel() -> LiveChannel? {
        lock.lock(); defer { lock.unlock() }
        guard !tornDown, let transport else { return nil }
        detached = true
        return LiveChannel(transport: transport, connection: connection)
    }

    func teardown() {
        lock.lock()
        if tornDown { lock.unlock(); return }
        tornDown = true
        let cancelSocket = !detached   // if handed to a LiveSession, that owns the socket now.
        lock.unlock()
        if cancelSocket { connection.cancel() }   // unblocks any in-flight blocking read/write
        onEnd(self)   // frees the listener's pairing-in-flight guard so a reconnect can be accepted.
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

    /// Bonjour TXT-record key carrying the Mac's human-readable name (the Android side reads this to
    /// show "MacBook Pro" instead of the raw device-id GUID). The GUID stays available under `did`.
    static let txtNameKey = "n"
    /// Bonjour TXT-record key carrying the stable device-id GUID (the pinning key).
    static let txtDeviceIDKey = "did"

    private let device: DeviceIdentity
    private let identity: CompoteIdentity
    private let trustStore: TrustStore
    /// Persists the bound TCP port so it is STABLE across launches (architect H3): the phone's stored
    /// `host:port` stays valid after a Mac restart even on an mDNS-blocked network. First launch picks
    /// a port and saves it; every later launch reuses it. See `ListenerPortStore`.
    private let portStore: ListenerPortStoring
    /// Human-readable Mac name advertised over Bonjour (TXT `n` + the service instance name).
    private let friendlyName: String
    /// Live one-time QR tokens (single-use + TTL); the show-code screen registers each new QR's
    /// token here, and inbound token-bearing dials are validated against it for the QR auto-pin path.
    let tokenRegistry = QrTokenRegistry()
    private let rateLimiter = PairingRateLimiter()
    private let queue = DispatchQueue(label: "app.compote.listener")

    private var listener: NWListener?
    /// Changes whenever `listener` does, so callbacks still queued by a cancelled one are ignored.
    @ObservationIgnored private(set) var listenerGeneration = 0
    private var pairingInFlight = false
    /// The in-flight responder session (if any), tracked so the accept watchdog can tear down the
    /// exact session it armed for — never a later one that legitimately took the slot.
    @ObservationIgnored private var inFlightSession: RealPairingSession?
    /// Watchdog that bounds a single inbound accept: if the session hasn't ended within `acceptTimeout`
    /// it is torn down, so `pairingInFlight` can never park *indefinitely* (a stray/unknown peer that
    /// stalls the handshake can't block a legitimate pinned reconnect forever). Cancelled the instant
    /// the session ends normally.
    @ObservationIgnored private var watchdogTask: Task<Void, Never>?

    /// Upper bound on a single BOUNDED inbound accept before it is force-torn-down (seconds). A pinned
    /// re-dial resolves via the `.ready` reconnect path in well under a second, so this never fires for
    /// a legitimate reconnect. Overridable (DEBUG self-test injects a short value).
    @ObservationIgnored var acceptTimeout: TimeInterval = 30

    /// The same bound while a pairing code is on screen: `UNPAIRED_IDLE_TIMEOUT` until the phone asks
    /// to pair, plus `PAIRING_TIMEOUT` for the person to compare the codes.
    private static let pairingAcceptTimeout: TimeInterval = 30 + 120

    /// Consulted (on the main actor, at accept time) to decide whether to bound this inbound with the
    /// short `acceptTimeout`. Bound that way ONLY in steady-state / reconnect — where the Mac expects a sub-second
    /// pinned `.ready` re-dial and shows NO SAS UI, so a parked stray must self-clear. During a
    /// first-time onboarding pairing the responder legitimately parks on a human SAS confirm for up to
    /// the protocol's `PAIRING_TIMEOUT` (120 s), so it gets `pairingAcceptTimeout` instead. Nil ⇒ always bound
    /// (the safe default for the direct-drive self-test / headless callers with no onboarding step).
    @ObservationIgnored var shouldBoundAccept: (() -> Bool)?

    /// Non-zero once the current listener has been asked to bind a specific persisted port; used by the
    /// address-in-use fallback to decide whether to rebind on a fresh ephemeral port. Zero means the
    /// current attempt is already ephemeral (nothing to fall back to).
    @ObservationIgnored private var attemptedPort: UInt16 = 0

    init(device: DeviceIdentity, identity: CompoteIdentity, trustStore: TrustStore,
         friendlyName: String = Host.current().localizedName ?? "Mac",
         portStore: ListenerPortStoring = FileListenerPortStore.makeDefault()) {
        self.device = device
        self.identity = identity
        self.trustStore = trustStore
        self.portStore = portStore
        self.friendlyName = friendlyName.isEmpty ? "Mac" : friendlyName
    }

    /// Registers a one-time QR token as valid until `expiresAt` (single-use). Called by the
    /// show-code screen every time it renders/refreshes a QR so a scan of that QR can auto-pin.
    func registerToken(_ token: Data, expiresAt: Date) {
        tokenRegistry.register(token, expiresAt: expiresAt)
    }

    /// Starts (idempotently) the real listener + Bonjour advertisement on the STABLE persisted port
    /// (or an ephemeral port on first launch, whose value is then persisted). Advertising surfaces the
    /// macOS Local-Network prompt on first use.
    func start() {
        guard listener == nil else { return }
        status = .starting
        // Reuse the persisted port so the phone's stored host:port survives a Mac restart; 0 on first
        // launch (ephemeral), whose actual bound value we persist once the listener advertises.
        bind(on: portStore.load() ?? 0)
    }

    /// Binds the `NWListener` on `port` (0 = ephemeral) and starts advertising. Shared by `start()`
    /// and the address-in-use fallback. Records `attemptedPort` so the fallback only fires for a
    /// specific persisted port that was already taken.
    private func bind(on port: UInt16) {
        attemptedPort = port
        listenerGeneration += 1
        let generation = listenerGeneration
        let handshakeTimeout = acceptTimeout

        var txt = NWTXTRecord()
        txt[Self.txtDeviceIDKey] = device.deviceID   // stable pinning key
        txt[Self.txtNameKey] = friendlyName          // human-readable name for the peer's device list
        // Advertise under the friendly instance name (peers that ignore TXT still see a real name);
        // the GUID remains in the TXT `did` for pinning. Bonjour de-dupes instance-name collisions.
        let service = NWListener.Service(name: friendlyName,
                                         type: BonjourDiscovery.serviceType,
                                         txtRecord: txt)

        do {
            // These closures run on the listener's dedicated `queue`, NOT the main actor. They are
            // marked `@Sendable` so they are formed as non-isolated (otherwise, being created in a
            // `@MainActor` method, Swift infers main-actor isolation and the runtime traps when
            // Network.framework invokes them off-main). Each forwards to a `nonisolated` handler
            // that hops back to `@MainActor` before touching UI state.
            listener = try TlsEndpoint.listen(
                identity: device, trustStore: trustStore, expectedDeviceID: nil, on: port,
                service: service, queue: queue,
                stateHandler: { @Sendable [weak self] state in self?.handleListenerState(state, of: generation) },
                ready: { @Sendable [weak self] port in self?.publishAdvertising(port: port, of: generation) },
                onConnection: { @Sendable [weak self] conn in self?.handleInbound(conn, timeout: handshakeTimeout) })
        } catch {
            status = .failed(String(describing: error))
        }
    }

    /// Cancels the listener and stops advertising. Idempotent; no socket leak. Also tears down any
    /// in-flight accept so a quit/Forget leaves no parked pairing session or watchdog behind.
    func stop() {
        watchdogTask?.cancel()
        watchdogTask = nil
        let session = inFlightSession
        inFlightSession = nil
        pairingInFlight = false
        session?.teardown()
        dropListener()
        attemptedPort = 0
        status = .idle
    }

    private func dropListener() {
        listener?.cancel()
        listener = nil
        listenerGeneration += 1
    }

    // MARK: - Listener lifecycle (runs on `queue`)

    /// Bind succeeded (from the queue-run `ready` callback): resolve the host and publish the real
    /// advertised endpoint on the main actor.
    private nonisolated func publishAdvertising(port: UInt16, of generation: Int) {
        let host = ListenerService.primaryIPv4() ?? ProcessInfo.processInfo.hostName
        Task { @MainActor [weak self] in
            guard let self, self.listenerGeneration == generation else { return }
            self.boundHost = host
            self.boundPort = port
            // Persist the ACTUAL bound port so it is reused next launch (first launch: 0 → real port;
            // fallback: the fresh port replaces the stale one). Advertised == bound == persisted, so
            // the QR / pairing address and the value handed to the phone for direct-dial are stable.
            self.portStore.save(port)
            self.attemptedPort = port
            self.status = .advertising(host: host, port: port)
            self.onAdvertising?(host, port)
        }
    }

    /// Internal only so a test can report a failure that is hard to cause for real.
    nonisolated func handleListenerState(_ state: NWListener.State, of generation: Int) {
        switch state {
        case .waiting(let error):
            // A persisted port already held by another process surfaces here as EADDRINUSE (the
            // listener parks in `.waiting`, retrying, rather than a hard `.failed`) — fall back to a
            // fresh ephemeral port. A Local-Network policy denial (mDNS advertisement blocked) also
            // surfaces here; treat a policy-shaped error as denied → MR1.
            if ListenerService.isAddressInUse(error) {
                Task { @MainActor [weak self] in
                    guard let self, self.listenerGeneration == generation else { return }
                    self.fallbackToEphemeralPortIfNeeded()
                }
            } else if ListenerService.isPolicyDenied(error) {
                Task { @MainActor [weak self] in
                    guard let self, self.listenerGeneration == generation else { return }
                    self.status = .denied
                    self.onDenied?()
                }
            }
        case .failed(let error):
            let message = String(describing: error)
            let denied = ListenerService.isPolicyDenied(error)
            let addressInUse = ListenerService.isAddressInUse(error)
            Task { @MainActor [weak self] in
                guard let self, self.listenerGeneration == generation else { return }
                if addressInUse, self.fallbackToEphemeralPortIfNeeded() { return }
                self.dropListener()   // a failed listener never recovers; let `start()` make a new one.
                if denied { self.status = .denied; self.onDenied?() }
                else { self.status = .failed(message) }
            }
        default:
            break
        }
    }

    /// The persisted port was taken (another process holds it): fall back ONCE to a fresh ephemeral
    /// port, which `publishAdvertising` then re-persists. The common case (same port every launch) is
    /// unaffected; a paired phone whose stored port is now stale re-links via mDNS or the re-pair path.
    /// Returns true if a fallback rebind was started (attempt was on a specific port); false if the
    /// current attempt was already ephemeral (nothing to fall back to).
    @discardableResult
    private func fallbackToEphemeralPortIfNeeded() -> Bool {
        guard attemptedPort != 0 else { return false }
        dropListener()
        status = .starting
        bind(on: 0)
        return true
    }

    // MARK: - Inbound connections (runs on `queue`)

    private nonisolated func handleInbound(_ conn: NWConnection, timeout: TimeInterval) {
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
        // Anyone on the network can connect. A peer that does not finish TLS must not keep the socket.
        connQueue.asyncAfter(deadline: .now() + timeout) {
            if conn.state != .ready { conn.cancel() }
        }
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
                tokenPolicy: self.tokenRegistry,
                rateLimiter: self.rateLimiter,
                peerNameHint: "your phone",
                fileVaultOff: false,
                onEnd: { [weak self] ended in
                    Task { @MainActor in self?.finishInFlight(ended) }
                })
            self.inFlightSession = session
            // A first-time SAS pair parks on a human confirm, so it gets the long bound.
            let short = self.shouldBoundAccept?() ?? true
            self.armAcceptWatchdog(for: session, timeout: short ? self.acceptTimeout : Self.pairingAcceptTimeout)
            self.onInboundSession?(session)
        }
    }

    /// A session ended (success, reject, teardown, or watchdog): free the "one pairing at a time" slot
    /// and cancel the watchdog so the next inbound — crucially, a pinned re-dial — is accepted at once.
    private func finishInFlight(_ session: RealPairingSession) {
        guard inFlightSession === session else { return }   // a later session has the slot already.
        pairingInFlight = false
        inFlightSession = nil
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    /// Arms the accept watchdog for `session`: after `timeout`, if that exact session is still
    /// in flight (never reached a trusted/resolved state), tear it down. Its `onEnd` then frees the
    /// slot, so a stray/unknown peer that stalls the handshake cannot block a legitimate reconnect
    /// indefinitely. A pinned re-dial resolves far faster than the timeout, so this never fires for it.
    private func armAcceptWatchdog(for session: RealPairingSession, timeout: TimeInterval) {
        watchdogTask?.cancel()
        watchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, !Task.isCancelled else { return }
            guard self.pairingInFlight, self.inFlightSession === session else { return }
            session.teardown()   // cancels the socket + fires onEnd → finishInFlight frees the slot.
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

    /// Does this `NWError` mean the requested port is already bound (EADDRINUSE)? Drives the
    /// stable-port fallback: a persisted port held by another process → rebind on a fresh ephemeral one.
    nonisolated static func isAddressInUse(_ error: NWError) -> Bool {
        if case .posix(let code) = error { return code == .EADDRINUSE }
        return false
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
