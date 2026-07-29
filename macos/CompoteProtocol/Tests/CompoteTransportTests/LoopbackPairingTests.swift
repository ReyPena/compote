import XCTest
import Network
import CompoteProtocol
@testable import CompoteTransport

/// The Swift analogue of the Android loopback-pairing milestone: run `Connection.establishOrPair`
/// on BOTH roles over a real 127.0.0.1 mutual-TLS socket pair (no phone), asserting the responder
/// UI's core guarantees — SAS parity, pin ONLY on a two-sided PINNED, and MR2 "Forget" clearing the
/// pin before a clean re-pair. Reuses the interop rig's `BlockingNWFrameTransport` /
/// `interopStartAndAwaitReady` / `interopPresentedLeafDER`, matching `ConnectionPairingTests`' style
/// but over live sockets rather than an in-memory pipe.
final class LoopbackPairingTests: XCTestCase {

    private final class Box<T>: @unchecked Sendable { var value: T? }

    private func background<T>(_ body: @escaping @Sendable () -> T) -> (Box<T>, DispatchSemaphore) {
        let box = Box<T>(); let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { box.value = body(); sem.signal() }
        return (box, sem)
    }

    /// Stands up a mutual-TLS pair on loopback: `server` = responder/accepter, `client` =
    /// initiator/dialer. Returns both live connections + the listener (caller cancels all three).
    private func tlsPair(
        server: DeviceIdentity, serverStore: TrustStore,
        client: DeviceIdentity, clientStore: TrustStore
    ) throws -> (server: NWConnection, client: NWConnection, listener: NWListener) {
        let listening = expectation(description: "listening")
        let accepted = expectation(description: "server accepted")
        var boundPort: UInt16 = 0
        let acceptedBox = Box<NWConnection>()
        let listener = try TlsEndpoint.listen(
            identity: server, trustStore: serverStore, expectedDeviceID: nil, on: 0,
            ready: { p in boundPort = p; listening.fulfill() },
            onConnection: { conn in
                acceptedBox.value = conn
                conn.stateUpdateHandler = { if case .ready = $0 { accepted.fulfill() } }
                conn.start(queue: .global())
            })
        wait(for: [listening], timeout: 10)

        let clientConn = TlsEndpoint.connect(
            identity: client, trustStore: clientStore, expectedDeviceID: nil,
            host: "127.0.0.1", port: boundPort)
        try interopStartAndAwaitReady(clientConn, timeout: 10)
        wait(for: [accepted], timeout: 10)
        return (acceptedBox.value!, clientConn, listener)
    }

    private func id(_ deviceID: String) -> CompoteIdentity {
        interopIdentity(deviceID: deviceID, incoming: ["compote.ping"], outgoing: ["compote.ping"])
    }

    // MARK: - SAS parity + pin only on two-sided PINNED

    func testResponderAndInitiatorDeriveSameSasAndPinOnConfirm() throws {
        let responder = try DeviceIdentity.generate(deviceID: "mac")
        let initiator = try DeviceIdentity.generate(deviceID: "phone")
        let responderStore = InMemoryTrustStore(), initiatorStore = InMemoryTrustStore()
        let (serverConn, clientConn, listener) = try tlsPair(
            server: responder, serverStore: responderStore,
            client: initiator, clientStore: initiatorStore)
        defer { clientConn.cancel(); serverConn.cancel(); listener.cancel() }

        guard let initiatorLeaf = interopPresentedLeafDER(serverConn),  // phone cert, as Mac sees it
              let responderLeaf = interopPresentedLeafDER(clientConn)   // Mac cert, as phone sees it
        else { return XCTFail("presented leaf certs unavailable") }

        let respT = BlockingNWFrameTransport(connection: serverConn)
        let initT = BlockingNWFrameTransport(connection: clientConn)

        // Responder (Mac): confirms SECOND — establishOrPair blocks until the initiator commits.
        let (respBox, respSem) = background { () -> (String?, PairingResult)? in
            let est = try? Connection.establishOrPair(
                transport: respT, localDevice: responder, localIdentity: self.id("mac"),
                presentedLeafDER: initiatorLeaf, trustStore: responderStore, isInitiator: false)
            guard case .needsPairing(_, _, let pending)? = est else { return nil }
            return (pending.sasCode, pending.confirm())
        }
        // Initiator (phone): confirms FIRST.
        let (initBox, initSem) = background { () -> (String?, PairingResult)? in
            let est = try? Connection.establishOrPair(
                transport: initT, localDevice: initiator, localIdentity: self.id("phone"),
                presentedLeafDER: responderLeaf, trustStore: initiatorStore, isInitiator: true)
            guard case .needsPairing(_, _, let pending)? = est else { return nil }
            return (pending.sasCode, pending.confirm())
        }

        XCTAssertEqual(.success, respSem.wait(timeout: .now() + 15))
        XCTAssertEqual(.success, initSem.wait(timeout: .now() + 15))
        let (respSas, respResult) = try XCTUnwrap(respBox.value ?? nil)
        let (initSas, initResult) = try XCTUnwrap(initBox.value ?? nil)

        XCTAssertNotNil(respSas)
        XCTAssertEqual(respSas, initSas, "responder and initiator must derive the identical SAS")
        XCTAssertEqual(.pinned, respResult)
        XCTAssertEqual(.pinned, initResult)
        // Pinned strictly two-sided, and only the peer's real presented cert.
        XCTAssertEqual(initiator.certificateDER, responderStore.pinned(deviceID: "phone"))
        XCTAssertEqual(responder.certificateDER, initiatorStore.pinned(deviceID: "mac"))
    }

    // MARK: - a reject on either side leaves BOTH stores unpinned (no false pin)

    func testResponderRejectPinsNeitherSide() throws {
        let responder = try DeviceIdentity.generate(deviceID: "mac")
        let initiator = try DeviceIdentity.generate(deviceID: "phone")
        let responderStore = InMemoryTrustStore(), initiatorStore = InMemoryTrustStore()
        let (serverConn, clientConn, listener) = try tlsPair(
            server: responder, serverStore: responderStore,
            client: initiator, clientStore: initiatorStore)
        defer { clientConn.cancel(); serverConn.cancel(); listener.cancel() }

        let initiatorLeaf = try XCTUnwrap(interopPresentedLeafDER(serverConn))
        let responderLeaf = try XCTUnwrap(interopPresentedLeafDER(clientConn))
        let respT = BlockingNWFrameTransport(connection: serverConn)
        let initT = BlockingNWFrameTransport(connection: clientConn)

        let (respBox, respSem) = background { () -> PairingResult? in
            let est = try? Connection.establishOrPair(
                transport: respT, localDevice: responder, localIdentity: self.id("mac"),
                presentedLeafDER: initiatorLeaf, trustStore: responderStore, isInitiator: false)
            guard case .needsPairing(_, _, let pending)? = est else { return nil }
            return pending.reject()   // Mac user rejects
        }
        let (initBox, initSem) = background { () -> PairingResult? in
            let est = try? Connection.establishOrPair(
                transport: initT, localDevice: initiator, localIdentity: self.id("phone"),
                presentedLeafDER: responderLeaf, trustStore: initiatorStore, isInitiator: true)
            guard case .needsPairing(_, _, let pending)? = est else { return nil }
            return pending.confirm()  // phone confirmed, but Mac rejected
        }

        XCTAssertEqual(.success, respSem.wait(timeout: .now() + 15))
        XCTAssertEqual(.success, initSem.wait(timeout: .now() + 15))
        XCTAssertEqual(.rejectedLocally, respBox.value ?? nil)
        XCTAssertEqual(.rejectedByPeer, initBox.value ?? nil)
        XCTAssertNil(responderStore.pinned(deviceID: "phone"))
        XCTAssertNil(initiatorStore.pinned(deviceID: "mac"))
    }

    // MARK: - identity changed → no pin; MR2 "Forget" then a clean re-pair

    func testIdentityChangedNeverRepinsThenForgetAndRepair() throws {
        let responder = try DeviceIdentity.generate(deviceID: "mac")
        let initiator = try DeviceIdentity.generate(deviceID: "phone")
        let stalePin = try DeviceIdentity.generate(deviceID: "phone").certificateDER // different cert, same id
        let responderStore = InMemoryTrustStore(), initiatorStore = InMemoryTrustStore()
        try responderStore.pin(deviceID: "phone", certificateDER: stalePin)

        // First attempt: the responder sees a changed identity and refuses (never a silent re-TOFU).
        let first = try tlsPair(server: responder, serverStore: responderStore,
                                client: initiator, clientStore: initiatorStore)
        let initiatorLeaf1 = try XCTUnwrap(interopPresentedLeafDER(first.server))
        let responderLeaf1 = try XCTUnwrap(interopPresentedLeafDER(first.client))
        let respT1 = BlockingNWFrameTransport(connection: first.server)
        let initT1 = BlockingNWFrameTransport(connection: first.client)

        let (respBox, respSem) = background { () -> PairingResult? in
            let est = try? Connection.establishOrPair(
                transport: respT1, localDevice: responder, localIdentity: self.id("mac"),
                presentedLeafDER: initiatorLeaf1, trustStore: responderStore, isInitiator: false)
            guard case .needsPairing(_, _, let pending)? = est else { return nil }
            return pending.result   // resolved before any human decision
        }
        let (_, initSem) = background { () -> PairingResult? in
            let est = try? Connection.establishOrPair(
                transport: initT1, localDevice: initiator, localIdentity: self.id("phone"),
                presentedLeafDER: responderLeaf1, trustStore: initiatorStore, isInitiator: true)
            if case .needsPairing(_, _, let pending)? = est { return pending.result }
            return nil
        }
        XCTAssertEqual(.success, respSem.wait(timeout: .now() + 15))
        XCTAssertEqual(.success, initSem.wait(timeout: .now() + 15))
        XCTAssertEqual(.identityChanged, respBox.value ?? nil)
        XCTAssertEqual(stalePin, responderStore.pinned(deviceID: "phone"), "the stale pin must be untouched")
        first.client.cancel(); first.server.cancel(); first.listener.cancel()

        // MR2 "Forget & pair again": clear the stale pin, then re-pair the SAME phone id cleanly.
        responderStore.unpin(deviceID: "phone")
        XCTAssertNil(responderStore.pinned(deviceID: "phone"))

        let second = try tlsPair(server: responder, serverStore: responderStore,
                                 client: initiator, clientStore: initiatorStore)
        defer { second.client.cancel(); second.server.cancel(); second.listener.cancel() }
        let initiatorLeaf2 = try XCTUnwrap(interopPresentedLeafDER(second.server))
        let responderLeaf2 = try XCTUnwrap(interopPresentedLeafDER(second.client))
        let respT2 = BlockingNWFrameTransport(connection: second.server)
        let initT2 = BlockingNWFrameTransport(connection: second.client)

        let (respBox2, respSem2) = background { () -> PairingResult? in
            let est = try? Connection.establishOrPair(
                transport: respT2, localDevice: responder, localIdentity: self.id("mac"),
                presentedLeafDER: initiatorLeaf2, trustStore: responderStore, isInitiator: false)
            guard case .needsPairing(_, _, let pending)? = est else { return nil }
            return pending.confirm()
        }
        let (initBox2, initSem2) = background { () -> PairingResult? in
            let est = try? Connection.establishOrPair(
                transport: initT2, localDevice: initiator, localIdentity: self.id("phone"),
                presentedLeafDER: responderLeaf2, trustStore: initiatorStore, isInitiator: true)
            guard case .needsPairing(_, _, let pending)? = est else { return nil }
            return pending.confirm()
        }
        XCTAssertEqual(.success, respSem2.wait(timeout: .now() + 15))
        XCTAssertEqual(.success, initSem2.wait(timeout: .now() + 15))
        XCTAssertEqual(.pinned, respBox2.value ?? nil)
        XCTAssertEqual(.pinned, initBox2.value ?? nil)
        XCTAssertEqual(initiator.certificateDER, responderStore.pinned(deviceID: "phone"),
                       "re-pair pins the phone's real, current cert")
    }

    // MARK: - QR path pins with no digit compare

    func testQrPathPinsWithoutSas() throws {
        let responder = try DeviceIdentity.generate(deviceID: "mac")
        let initiator = try DeviceIdentity.generate(deviceID: "phone")
        let responderStore = InMemoryTrustStore(), initiatorStore = InMemoryTrustStore()
        let (serverConn, clientConn, listener) = try tlsPair(
            server: responder, serverStore: responderStore,
            client: initiator, clientStore: initiatorStore)
        defer { clientConn.cancel(); serverConn.cancel(); listener.cancel() }

        let initiatorLeaf = try XCTUnwrap(interopPresentedLeafDER(serverConn))
        let responderLeaf = try XCTUnwrap(interopPresentedLeafDER(clientConn))
        let respT = BlockingNWFrameTransport(connection: serverConn)
        let initT = BlockingNWFrameTransport(connection: clientConn)

        let token = Data((0..<QrToken.tokenLen).map { _ in UInt8.random(in: 0...255) })
        let fp = QrToken.fingerprint(Data(responder.certificateDER)) // Mac's cert fingerprint (the QR fp)
        let policy = QrTokenPolicy(token: token, expiresAt: Date().addingTimeInterval(120))

        let (respBox, respSem) = background { () -> (String?, PairingResult?)? in
            let est = try? Connection.establishOrPair(
                transport: respT, localDevice: responder, localIdentity: self.id("mac"),
                presentedLeafDER: initiatorLeaf, trustStore: responderStore, isInitiator: false,
                tokenPolicy: policy)
            guard case .needsPairing(_, _, let pending)? = est else { return nil }
            return (pending.sasCode, pending.result)
        }
        let (initBox, initSem) = background { () -> PairingResult? in
            let est = try? Connection.establishOrPair(
                transport: initT, localDevice: initiator, localIdentity: self.id("phone"),
                presentedLeafDER: responderLeaf, trustStore: initiatorStore, isInitiator: true,
                token: token, expectedFingerprint: fp)
            if case .needsPairing(_, _, let pending)? = est { return pending.result }
            return nil
        }

        XCTAssertEqual(.success, respSem.wait(timeout: .now() + 15))
        XCTAssertEqual(.success, initSem.wait(timeout: .now() + 15))
        let (respSas, respResult) = try XCTUnwrap(respBox.value ?? nil)
        XCTAssertNil(respSas, "QR path shows no SAS — pin is fingerprint/token-based, no digit compare")
        XCTAssertEqual(.pinned, respResult)
        XCTAssertEqual(.pinned, initBox.value ?? nil)
        XCTAssertEqual(initiator.certificateDER, responderStore.pinned(deviceID: "phone"))
    }
}
