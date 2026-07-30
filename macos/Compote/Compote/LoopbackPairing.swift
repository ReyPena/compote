#if DEBUG
import Foundation
import Network
import Security
import CompoteProtocol
import CompoteTransport

// MARK: - DEBUG in-process loopback INITIATOR (the Swift analogue of Android's LoopbackPairing)
//
// Stands up a real 127.0.0.1 mutual-TLS socket pair and runs BOTH pairing roles in-process: the app
// side is the RESPONDER (accepter / TLS server, confirms second), and a fake "phone" INITIATOR
// (dialer / TLS client, confirms first) runs on a background queue. This mirrors the Android loopback
// milestone — it exercises the real `Connection.establishOrPair` choreography with no phone. It is
// strictly DEBUG scaffolding; the real phone↔Mac dial + discovery is a later sub-project.
//
// Trust is kept in an isolated `InMemoryTrustStore` (never the app's persistent store), so a debug
// pairing/identity-changed scenario cannot pollute real pinned trust.

enum LoopbackError: Error, CustomStringConvertible {
    case timeout(String)
    case handshake(String)
    case certUnavailable

    var description: String {
        switch self {
        case .timeout(let w): return "loopback timed out waiting for \(w)"
        case .handshake(let m): return "loopback TLS handshake failed: \(m)"
        case .certUnavailable: return "peer TLS certificate unavailable after handshake"
        }
    }
}

private final class Box<T>: @unchecked Sendable { var value: T? }

/// Blocking `FrameTransport` over a live `.ready` mutual-TLS `NWConnection` (app-side twin of the
/// interop-test `BlockingNWFrameTransport`). Bridges `FramedConnection`'s async send/receive onto the
/// synchronous, one-frame-at-a-time contract that `Pairing`/`Connection.establishOrPair` expect.
final class LoopbackFrameTransport: FrameTransport, @unchecked Sendable {
    private let framed: FramedConnection
    private static let frameTimeout: TimeInterval = 30

    init(connection: NWConnection) { self.framed = FramedConnection(connection: connection) }

    func writeFrame(_ env: CompoteEnvelope) throws {
        let sem = DispatchSemaphore(value: 0)
        var sendError: Error?
        framed.send(env) { error in sendError = error; sem.signal() }
        if sem.wait(timeout: .now() + Self.frameTimeout) == .timedOut {
            throw LoopbackError.timeout("writeFrame")
        }
        if let sendError { throw sendError }
    }

    func readFrame() throws -> CompoteEnvelope? {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<CompoteEnvelope, Error>?
        framed.receiveOne { r in result = r; sem.signal() }
        if sem.wait(timeout: .now() + Self.frameTimeout) == .timedOut {
            throw LoopbackError.timeout("readFrame")
        }
        switch result! {
        case .success(let env): return env
        case .failure(let error):
            if case FrameError.truncated = error { return nil }  // clean EOF at a frame boundary
            throw error
        }
    }
}

/// One responder pairing attempt against the in-process initiator. Owns its listener + both
/// connections + the background initiator thread; `teardown()` cancels all and joins, idempotently.
final class LoopbackPairingSession: ResponderPairingSession, @unchecked Sendable {
    enum Scenario { case pin, reject, identityChanged, qr }

    let peerNameHint: String
    let fileVaultOff: Bool

    private let appDevice: DeviceIdentity
    private let appIdentity: CompoteIdentity
    private let responderStore: TrustStore
    private let initiatorDevice: DeviceIdentity
    private let initiatorIdentity: CompoteIdentity
    private let initiatorStore = InMemoryTrustStore()
    private let scenario: Scenario

    /// The QR token the responder would have displayed on M3; the initiator presents it on the QR path.
    private let token = Data((0..<QrToken.tokenLen).map { _ in UInt8.random(in: 0...255) })
    /// Delay before the fake phone confirms, so S1′-a ("confirm on your phone first") is observable.
    private let initiatorConfirmDelay: TimeInterval = 1.2

    private let lock = NSLock()
    private var listener: NWListener?
    private var serverConn: NWConnection?
    private var clientConn: NWConnection?
    private var initiatorStarted = false
    private var tornDown = false
    private let initiatorDone = DispatchSemaphore(value: 0)

    init(appDevice: DeviceIdentity,
         appIdentity: CompoteIdentity,
         responderStore: TrustStore,
         initiatorDevice: DeviceIdentity,
         initiatorIdentity: CompoteIdentity,
         scenario: Scenario,
         peerName: String,
         fileVaultOff: Bool) {
        self.appDevice = appDevice
        self.appIdentity = appIdentity
        self.responderStore = responderStore
        self.initiatorDevice = initiatorDevice
        self.initiatorIdentity = initiatorIdentity
        self.scenario = scenario
        self.peerNameHint = peerName
        self.fileVaultOff = fileVaultOff
    }

    // MARK: ResponderPairingSession

    func run() async throws -> Established {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                do { cont.resume(returning: try self.runBlocking()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    var isTornDown: Bool { lock.lock(); defer { lock.unlock() }; return tornDown }

    func teardown() {
        lock.lock()
        if tornDown { lock.unlock(); return }
        tornDown = true
        let l = listener, s = serverConn, c = clientConn, started = initiatorStarted
        listener = nil; serverConn = nil; clientConn = nil
        lock.unlock()
        // Cancelling the sockets makes any in-flight blocking read/write fail, so the background
        // initiator thread unwinds; then we join it (bounded) — no socket or thread leak.
        c?.cancel(); s?.cancel(); l?.cancel()
        if started { _ = initiatorDone.wait(timeout: .now() + 3) }
    }

    // MARK: internals

    private func runBlocking() throws -> Established {
        // 1. Listener (app responder = TLS server) on an ephemeral loopback port.
        let portSem = DispatchSemaphore(value: 0)
        var boundPort: UInt16 = 0
        let acceptSem = DispatchSemaphore(value: 0)
        let acceptedBox = Box<NWConnection>()
        let listener = try TlsEndpoint.listen(
            identity: appDevice, trustStore: responderStore, expectedDeviceID: nil, on: 0,
            ready: { p in boundPort = p; portSem.signal() },
            onConnection: { conn in
                acceptedBox.value = conn
                conn.stateUpdateHandler = { st in
                    switch st {
                    case .ready, .failed, .cancelled: acceptSem.signal()
                    default: break
                    }
                }
                conn.start(queue: DispatchQueue(label: "compote.loopback.server"))
            })
        setListener(listener)
        guard portSem.wait(timeout: .now() + 10) == .success else { throw LoopbackError.timeout("listener ready") }

        // 2. Dial the initiator (fake phone = TLS client).
        let client = TlsEndpoint.connect(
            identity: initiatorDevice, trustStore: initiatorStore, expectedDeviceID: nil,
            host: "127.0.0.1", port: boundPort)
        setClient(client)
        try startAndAwaitReadyBlocking(client, label: "compote.loopback.client")

        guard acceptSem.wait(timeout: .now() + 10) == .success, let server = acceptedBox.value else {
            throw LoopbackError.timeout("accept ready")
        }
        setServer(server)

        // 3. Presented leaf certs, read from each live connection's own TLS metadata.
        guard let initiatorLeafDER = presentedLeafDER(server),   // the phone's cert, as the Mac sees it
              let appLeafDER = presentedLeafDER(client)          // the Mac's cert, as the phone sees it
        else { throw LoopbackError.certUnavailable }

        // 4. Kick off the initiator role (commits first); then run the responder role, which blocks
        //    at "read initiator reveal" until that commit lands — that block IS S1′-a.
        startInitiator(transport: LoopbackFrameTransport(connection: client), appLeafDER: appLeafDER)

        return try Connection.establishOrPair(
            transport: LoopbackFrameTransport(connection: server),
            localDevice: appDevice, localIdentity: appIdentity,
            presentedLeafDER: initiatorLeafDER, trustStore: responderStore, isInitiator: false,
            tokenPolicy: scenario == .qr ? QrTokenPolicy(token: token, expiresAt: Date().addingTimeInterval(120)) : nil)
    }

    private func startInitiator(transport: FrameTransport, appLeafDER: [UInt8]) {
        lock.lock(); initiatorStarted = true; lock.unlock()
        DispatchQueue.global().async { [self] in
            defer { initiatorDone.signal() }
            let token: Data? = scenario == .qr ? self.token : nil
            let fp: String? = scenario == .qr ? QrToken.fingerprint(Data(appDevice.certificateDER)) : nil
            let est = try? Connection.establishOrPair(
                transport: transport, localDevice: initiatorDevice, localIdentity: initiatorIdentity,
                presentedLeafDER: appLeafDER, trustStore: initiatorStore, isInitiator: true,
                token: token, expectedFingerprint: fp)
            guard case .needsPairing(_, _, let pending)? = est else { return }
            if pending.result != nil { return }   // QR auto-resolved, or an early reject — no decision.
            // SAS path: simulate the phone user's tap after a beat, so S1′-a is visible first.
            Thread.sleep(forTimeInterval: initiatorConfirmDelay)
            if isTornDown { return }
            _ = (scenario == .reject) ? pending.reject() : pending.confirm()
        }
    }

    // MARK: NW helpers

    private func startAndAwaitReadyBlocking(_ conn: NWConnection, label: String) throws {
        let sem = DispatchSemaphore(value: 0)
        let settled = NSLock()
        let outcomeBox = Box<Result<Void, Error>>()
        conn.stateUpdateHandler = { st in
            let result: Result<Void, Error>?
            switch st {
            case .ready: conn.stateUpdateHandler = { _ in }; result = .success(())
            case .waiting(let e): result = .failure(LoopbackError.handshake("waiting: \(e)"))
            case .failed(let e): result = .failure(LoopbackError.handshake("failed: \(e)"))
            case .cancelled: result = .failure(LoopbackError.handshake("cancelled before ready"))
            default: result = nil
            }
            guard let result else { return }
            settled.lock(); if outcomeBox.value == nil { outcomeBox.value = result }; settled.unlock()
            sem.signal()
        }
        conn.start(queue: DispatchQueue(label: label))
        if sem.wait(timeout: .now() + 10) == .timedOut { throw LoopbackError.timeout("\(label) ready") }
        if case .failure(let e)? = outcomeBox.value { throw e }
    }

    private func presentedLeafDER(_ connection: NWConnection) -> [UInt8]? {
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

    private func setListener(_ l: NWListener) { lock.lock(); if tornDown { l.cancel() } else { listener = l }; lock.unlock() }
    private func setClient(_ c: NWConnection) { lock.lock(); if tornDown { c.cancel() } else { clientConn = c }; lock.unlock() }
    private func setServer(_ s: NWConnection) { lock.lock(); if tornDown { s.cancel() } else { serverConn = s }; lock.unlock() }
}

/// Owns the reusable identities + the isolated (debug) trust store, and mints one
/// `LoopbackPairingSession` per scenario. The initiator identity is stable across attempts so the
/// identity-changed → "Forget & pair again" flow re-pairs the *same* device_id under a fresh cert.
@MainActor
final class LoopbackController {
    let appDevice: DeviceIdentity
    private let appIdentity: CompoteIdentity
    let responderStore = InMemoryTrustStore()
    private var initiatorDevice: DeviceIdentity
    private var initiatorIdentity: CompoteIdentity
    let peerName = "Pixel 8"

    init(appDevice: DeviceIdentity) {
        self.appDevice = appDevice
        self.appIdentity = Self.identity(appDevice.deviceID)
        let phone = (try? DeviceIdentity.generate(deviceID: "loopback-phone")) ?? appDevice
        self.initiatorDevice = phone
        self.initiatorIdentity = Self.identity(phone.deviceID)
    }

    func session(_ scenario: LoopbackPairingSession.Scenario) -> LoopbackPairingSession {
        if scenario == .identityChanged {
            // Simulate a prior pairing whose cert has since changed: pin a DIFFERENT cert under the
            // same device_id. The responder will evaluate `.changed` → MR2 (never a silent re-TOFU).
            let bogus = (try? DeviceIdentity.generate())?.certificateDER ?? []
            try? responderStore.pin(deviceID: initiatorDevice.deviceID, certificateDER: bogus)
        }
        return LoopbackPairingSession(
            appDevice: appDevice, appIdentity: appIdentity, responderStore: responderStore,
            initiatorDevice: initiatorDevice, initiatorIdentity: initiatorIdentity,
            scenario: scenario, peerName: peerName, fileVaultOff: true)
    }

    /// MR2 "Forget & pair again": drop the stale pin. Re-pairing then sees an unknown peer and pairs
    /// fresh. This is the ONLY path that removes a pin.
    func unpinPeer() { responderStore.unpin(deviceID: initiatorDevice.deviceID) }

    private static func identity(_ deviceID: String) -> CompoteIdentity {
        var id = CompoteIdentity()
        id.deviceID = deviceID
        id.deviceType = .desktop
        id.protocolVersion = 1
        // Both sides advertise battery + ping so the DEBUG loopback negotiates the same capability
        // set the real phone would, letting the Connected screen's capability panel be exercised.
        id.incomingCapabilities = [Capability.ping, Capability.battery]
        id.outgoingCapabilities = [Capability.ping, Capability.battery]
        return id
    }
}
#endif
