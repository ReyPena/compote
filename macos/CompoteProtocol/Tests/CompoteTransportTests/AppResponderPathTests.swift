import XCTest
import Network
import CompoteProtocol
@testable import CompoteTransport

/// End-to-end proof of the SHIPPING macOS responder path — the exact combination the app's
/// `RealPairingSession` now drives: a real `TlsEndpoint.listen` mutual-TLS `NWListener`, the shared
/// `BlockingNWFrameTransport`, and `Connection.establishOrPair(isInitiator: false, tokenPolicy:
/// <registry>, allowSasFallback: true)` — over live 127.0.0.1 sockets, both roles in-process, no phone.
///
/// It pins down the real pairing blocker and its fix:
///  1. `testAddByAddress_SasPath_...` — a no-token (add-by-address) dial completes a genuine two-sided
///     SAS and pins BOTH sides over the app's transport.
///  2. `testQrScan_TokenPath_...` — a token-bearing (QR-scan) dial auto-pins BOTH sides against a
///     registered one-time token, with NO SAS compare.
///  3. `testRegression_TokenAgainstSasOnlyResponder_...` — the ORIGINAL failure: the pre-fix
///     SAS-only responder (`tokenPolicy: nil`) rejects a QR-scanned (token-bearing) dial with
///     `INVALID_TOKEN` before any SAS is derived — exactly the phone's "code expired" / no-code-on-Mac
///     symptom. Confirms the diagnosis and that the fix (2) resolves it.
final class AppResponderPathTests: XCTestCase {

    private final class Box<T>: @unchecked Sendable { var value: T? }
    private func background<T>(_ body: @escaping @Sendable () -> T) -> (Box<T>, DispatchSemaphore) {
        let box = Box<T>(); let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { box.value = body(); sem.signal() }
        return (box, sem)
    }

    private func id(_ deviceID: String) -> CompoteIdentity {
        interopIdentity(deviceID: deviceID, incoming: ["compote.ping"], outgoing: ["compote.ping"])
    }

    /// Loopback mutual-TLS pair: `server` = responder (the Mac), `client` = initiator (the phone).
    private func tlsPair(
        server: DeviceIdentity, serverStore: TrustStore,
        client: DeviceIdentity, clientStore: TrustStore
    ) throws -> (server: NWConnection, client: NWConnection, listener: NWListener) {
        let listening = expectation(description: "listening")
        let accepted = expectation(description: "accepted")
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

    // MARK: - (A) add-by-address → two-sided SAS pair over the app's transport

    func testAddByAddress_SasPath_DerivesSameSasAndPinsBothSides() throws {
        let mac = try DeviceIdentity.generate(deviceID: "mac")
        let phone = try DeviceIdentity.generate(deviceID: "phone")
        let macStore = InMemoryTrustStore(), phoneStore = InMemoryTrustStore()
        let (serverConn, clientConn, listener) = try tlsPair(
            server: mac, serverStore: macStore, client: phone, clientStore: phoneStore)
        defer { clientConn.cancel(); serverConn.cancel(); listener.cancel() }

        guard let phoneLeaf = interopPresentedLeafDER(serverConn),
              let macLeaf = interopPresentedLeafDER(clientConn) else {
            return XCTFail("presented leaf certs unavailable")
        }

        // Mac = responder, EXACTLY as RealPairingSession drives it: token registry + SAS fallback.
        let registry = QrTokenRegistry()
        let (respBox, respSem) = background { () -> (String?, PairingResult)? in
            let est = try? Connection.establishOrPair(
                transport: BlockingNWFrameTransport(connection: serverConn),
                localDevice: mac, localIdentity: self.id("mac"), presentedLeafDER: phoneLeaf,
                trustStore: macStore, isInitiator: false,
                tokenPolicy: registry, allowSasFallback: true)
            guard case .needsPairing(_, _, let pending)? = est, let sas = pending.sasCode else { return nil }
            return (sas, pending.confirm())
        }

        // Phone = initiator, NO token (add-by-address).
        let est = try Connection.establishOrPair(
            transport: BlockingNWFrameTransport(connection: clientConn),
            localDevice: phone, localIdentity: id("phone"), presentedLeafDER: macLeaf,
            trustStore: phoneStore, isInitiator: true)
        guard case .needsPairing(_, _, let phonePending) = est else { return XCTFail("phone: expected needsPairing") }
        XCTAssertNotNil(phonePending.sasCode, "phone should show a SAS on the add-by-address path")
        let phoneResult = phonePending.confirm()

        XCTAssertEqual(.success, respSem.wait(timeout: .now() + 10))
        let (macSas, macResult) = respBox.value!!
        XCTAssertEqual(macSas, phonePending.sasCode, "both sides must derive the SAME SAS")
        XCTAssertEqual(.pinned, macResult)
        XCTAssertEqual(.pinned, phoneResult)
        XCTAssertEqual(mac.certificateDER, phoneStore.pinned(deviceID: "mac"))
        XCTAssertEqual(phone.certificateDER, macStore.pinned(deviceID: "phone"))
    }

    // MARK: - (C) QR scan → token auto-pin over the app's transport (no SAS)

    func testQrScan_TokenPath_AutoPinsBothSidesWithoutSas() throws {
        let mac = try DeviceIdentity.generate(deviceID: "mac")
        let phone = try DeviceIdentity.generate(deviceID: "phone")
        let macStore = InMemoryTrustStore(), phoneStore = InMemoryTrustStore()
        let (serverConn, clientConn, listener) = try tlsPair(
            server: mac, serverStore: macStore, client: phone, clientStore: phoneStore)
        defer { clientConn.cancel(); serverConn.cancel(); listener.cancel() }

        guard let phoneLeaf = interopPresentedLeafDER(serverConn),
              let macLeaf = interopPresentedLeafDER(clientConn) else {
            return XCTFail("presented leaf certs unavailable")
        }

        // The show-code screen's QR: a one-time token registered with the listener, and the Mac's
        // cert fingerprint the phone verifies from the QR's `fp`.
        let token = Data((0..<QrToken.tokenLen).map { _ in UInt8.random(in: 0...255) })
        let registry = QrTokenRegistry()
        registry.register(token, expiresAt: Date().addingTimeInterval(120))
        let macFingerprint = QrToken.fingerprint(Data(mac.certificateDER))

        // Mac = responder (token registry + SAS fallback — the exact app config).
        let (respBox, respSem) = background { () -> Established? in
            try? Connection.establishOrPair(
                transport: BlockingNWFrameTransport(connection: serverConn),
                localDevice: mac, localIdentity: self.id("mac"), presentedLeafDER: phoneLeaf,
                trustStore: macStore, isInitiator: false,
                tokenPolicy: registry, allowSasFallback: true)
        }

        // Phone = initiator on the QR path: carries the token + verifies the fingerprint.
        let est = try Connection.establishOrPair(
            transport: BlockingNWFrameTransport(connection: clientConn),
            localDevice: phone, localIdentity: id("phone"), presentedLeafDER: macLeaf,
            trustStore: phoneStore, isInitiator: true,
            token: token, expectedFingerprint: macFingerprint)
        guard case .needsPairing(_, _, let phonePending) = est else { return XCTFail("phone: expected needsPairing") }
        XCTAssertNil(phonePending.sasCode, "QR path shows no SAS on the phone")
        XCTAssertEqual(.pinned, phonePending.result, "QR path auto-pins on the phone")

        XCTAssertEqual(.success, respSem.wait(timeout: .now() + 10))
        guard case .needsPairing(_, _, let macPending)? = respBox.value else { return XCTFail("mac: expected needsPairing") }
        XCTAssertNil(macPending.sasCode, "QR path shows no SAS on the Mac")
        XCTAssertEqual(.pinned, macPending.result, "QR path auto-pins on the Mac")
        XCTAssertEqual(mac.certificateDER, phoneStore.pinned(deviceID: "mac"))
        XCTAssertEqual(phone.certificateDER, macStore.pinned(deviceID: "phone"))
    }

    // MARK: - Regression: the original "code expired" blocker

    func testRegression_TokenAgainstSasOnlyResponder_RejectsBeforeAnySas() throws {
        let mac = try DeviceIdentity.generate(deviceID: "mac")
        let phone = try DeviceIdentity.generate(deviceID: "phone")
        let macStore = InMemoryTrustStore(), phoneStore = InMemoryTrustStore()
        let (serverConn, clientConn, listener) = try tlsPair(
            server: mac, serverStore: macStore, client: phone, clientStore: phoneStore)
        defer { clientConn.cancel(); serverConn.cancel(); listener.cancel() }

        guard let phoneLeaf = interopPresentedLeafDER(serverConn),
              let macLeaf = interopPresentedLeafDER(clientConn) else {
            return XCTFail("presented leaf certs unavailable")
        }

        // Pre-fix responder: SAS-only (tokenPolicy nil, no fallback) — the shipping bug.
        let (respBox, respSem) = background { () -> Established? in
            try? Connection.establishOrPair(
                transport: BlockingNWFrameTransport(connection: serverConn),
                localDevice: mac, localIdentity: self.id("mac"), presentedLeafDER: phoneLeaf,
                trustStore: macStore, isInitiator: false, tokenPolicy: nil)
        }

        // Phone scanned the QR, so it dials WITH a token.
        let token = Data((0..<QrToken.tokenLen).map { _ in UInt8.random(in: 0...255) })
        let est = try Connection.establishOrPair(
            transport: BlockingNWFrameTransport(connection: clientConn),
            localDevice: phone, localIdentity: id("phone"), presentedLeafDER: macLeaf,
            trustStore: phoneStore, isInitiator: true,
            token: token, expectedFingerprint: QrToken.fingerprint(Data(mac.certificateDER)))
        guard case .needsPairing(_, _, let phonePending) = est else { return XCTFail("phone: expected needsPairing") }
        // The phone sees the reject → "code expired"; no SAS is ever derived.
        XCTAssertNil(phonePending.sasCode)
        XCTAssertEqual(.invalidToken, phonePending.result)

        XCTAssertEqual(.success, respSem.wait(timeout: .now() + 10))
        guard case .needsPairing(_, _, let macPending)? = respBox.value else { return XCTFail("mac: expected needsPairing") }
        XCTAssertNil(macPending.sasCode, "no SAS ever shown on the Mac — matches the reported symptom")
        XCTAssertEqual(.invalidToken, macPending.result)
        XCTAssertNil(macStore.pinned(deviceID: "phone"), "nothing pinned on a rejected token")
    }
}
