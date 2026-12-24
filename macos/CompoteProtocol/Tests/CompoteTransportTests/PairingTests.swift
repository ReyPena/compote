import XCTest
import CompoteProtocol
@testable import CompoteTransport

final class PairingTests: XCTestCase {
    private var initDev: DeviceIdentity!
    private var respDev: DeviceIdentity!
    private var initDER: [UInt8]!
    private var respDER: [UInt8]!

    override func setUpWithError() throws {
        initDev = try DeviceIdentity.generate(deviceID: "init")
        respDev = try DeviceIdentity.generate(deviceID: "resp")
        initDER = initDev.certificateDER
        respDER = respDev.certificateDER
    }

    /// Runs `body` on a background thread, returns a semaphore-backed collector.
    private final class Box<T>: @unchecked Sendable { var value: T? }

    private func background<T>(_ body: @escaping @Sendable () -> T) -> (Box<T>, DispatchSemaphore) {
        let box = Box<T>()
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { box.value = body(); sem.signal() }
        return (box, sem)
    }

    func testSasPathBothConfirmPinsBothSides() throws {
        let (initT, respT) = PipeFrameTransport.pair()
        let initStore = InMemoryTrustStore(), respStore = InMemoryTrustStore()
        let respDev = respDev!, initDER = initDER!, respStore2 = respStore, respT2 = respT
        let (box, sem) = background { () -> (String?, PairingResult, Bool) in
            let rp = Pairing.responder(transport: respT2, localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init", trustStore: respStore2)
            let res = rp.confirm()
            return (rp.sasCode, res, respStore2.pinned(deviceID: "init") != nil)
        }
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: initStore)
        let iRes = ip.confirm()
        XCTAssertEqual(.success, sem.wait(timeout: .now() + 5))
        let (rSas, rRes, rPinned) = box.value!

        XCTAssertNotNil(ip.sasCode)
        XCTAssertEqual(ip.sasCode, rSas)
        XCTAssertEqual(.pinned, iRes)
        XCTAssertEqual(.pinned, rRes)
        XCTAssertEqual(respDER, initStore.pinned(deviceID: "resp"))
        XCTAssertTrue(rPinned)
    }

    func testInitiatorRejectDoesNotPin() throws {
        let (initT, respT) = PipeFrameTransport.pair()
        let initStore = InMemoryTrustStore(), respStore = InMemoryTrustStore()
        let respDev = respDev!, initDER = initDER!, respStore2 = respStore, respT2 = respT
        let (box, sem) = background { () -> PairingResult in
            let rp = Pairing.responder(transport: respT2, localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init", trustStore: respStore2)
            return rp.confirm()
        }
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: initStore)
        let iRes = ip.reject()
        _ = sem.wait(timeout: .now() + 5)
        XCTAssertEqual(.rejectedLocally, iRes)
        XCTAssertNil(initStore.pinned(deviceID: "resp"))
        XCTAssertNil(respStore.pinned(deviceID: "init"))
        _ = box
    }

    func testResponderRejectDoesNotPin() throws {
        let (initT, respT) = PipeFrameTransport.pair()
        let initStore = InMemoryTrustStore(), respStore = InMemoryTrustStore()
        let respDev = respDev!, initDER = initDER!, respStore2 = respStore, respT2 = respT
        let (_, sem) = background { () -> Bool in
            let rp = Pairing.responder(transport: respT2, localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init", trustStore: respStore2)
            _ = rp.reject()
            return true
        }
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: initStore)
        let iRes = ip.confirm()
        _ = sem.wait(timeout: .now() + 5)
        XCTAssertEqual(.rejectedByPeer, iRes)
        XCTAssertNil(initStore.pinned(deviceID: "resp"))
        XCTAssertNil(respStore.pinned(deviceID: "init"))
    }

    func testQrPathAutoAcceptsAndPins() throws {
        let (initT, respT) = PipeFrameTransport.pair()
        let initStore = InMemoryTrustStore(), respStore = InMemoryTrustStore()
        let token = Data(repeating: 7, count: 16)
        let policy = QrTokenPolicy(token: token, expiresAt: .distantFuture)
        let respDev = respDev!, initDER = initDER!, respStore2 = respStore, respT2 = respT
        let (box, sem) = background { () -> (String?, PairingResult) in
            let rp = Pairing.responder(transport: respT2, localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init", trustStore: respStore2, tokenPolicy: policy)
            return (rp.sasCode, rp.result!)
        }
        let fp = QrToken.fingerprint(Data(respDER))
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: initStore, token: token, expectedFingerprint: fp)
        XCTAssertEqual(.success, sem.wait(timeout: .now() + 5))
        let (rSas, rRes) = box.value!
        XCTAssertNil(ip.sasCode)
        XCTAssertNil(rSas)
        XCTAssertEqual(.pinned, ip.result)
        XCTAssertEqual(.pinned, rRes)
        XCTAssertNotNil(initStore.pinned(deviceID: "resp"))
        XCTAssertNotNil(respStore.pinned(deviceID: "init"))
    }

    func testQrFingerprintMismatchAbortsWithoutPin() throws {
        let (initT, _) = PipeFrameTransport.pair()
        let initStore = InMemoryTrustStore()
        // Scanned QR was for a DIFFERENT cert than the peer actually presents (respDER).
        let decoy = QrToken.fingerprint(Data(try DeviceIdentity.generate(deviceID: "x").certificateDER))
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: initStore, token: Data(repeating: 7, count: 16), expectedFingerprint: decoy)
        // Aborts immediately, before any wire traffic, so no responder is needed.
        XCTAssertEqual(.fingerprintMismatch, ip.result)
        XCTAssertNil(initStore.pinned(deviceID: "resp"))
    }

    func testQrTokenWithoutFingerprintFailsClosed() throws {
        let (initT, _) = PipeFrameTransport.pair()
        let initStore = InMemoryTrustStore()
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: initStore, token: Data(repeating: 7, count: 16), expectedFingerprint: nil)
        XCTAssertEqual(.fingerprintMismatch, ip.result)
        XCTAssertNil(initStore.pinned(deviceID: "resp"))
    }

    func testInitiatorPinnedDifferentDerIsIdentityChanged() throws {
        let (initT, _) = PipeFrameTransport.pair()
        let impostor = try DeviceIdentity.generate(deviceID: "resp")
        let initStore = InMemoryTrustStore()
        try initStore.pin(deviceID: "resp", certificateDER: impostor.certificateDER)
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: initStore)
        // Fails closed before sending anything; the pinned cert is untouched.
        XCTAssertEqual(.identityChanged, ip.result)
        XCTAssertEqual(impostor.certificateDER, initStore.pinned(deviceID: "resp"))
    }

    func testQrDisplayedRejectsTokenlessRequest() throws {
        let (initT, respT) = PipeFrameTransport.pair()
        let respStore = InMemoryTrustStore()
        let policy = QrTokenPolicy(token: Data(repeating: 7, count: 16), expiresAt: .distantFuture)
        let respDev = respDev!, initDER = initDER!, respStore2 = respStore, respT2 = respT
        let (box, sem) = background { () -> PairingResult in
            let rp = Pairing.responder(transport: respT2, localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init", trustStore: respStore2, tokenPolicy: policy)
            return rp.result!
        }
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: InMemoryTrustStore())
        XCTAssertEqual(.invalidToken, ip.result ?? ip.confirm())
        XCTAssertEqual(.success, sem.wait(timeout: .now() + 5))
        XCTAssertEqual(.invalidToken, box.value)
        XCTAssertNil(respStore.pinned(deviceID: "init"))
    }

    func testPinnedDifferentDerIsIdentityChanged() throws {
        let (initT, respT) = PipeFrameTransport.pair()
        let impostor = try DeviceIdentity.generate(deviceID: "init")
        let respStore = InMemoryTrustStore()
        try respStore.pin(deviceID: "init", certificateDER: impostor.certificateDER)
        let respDev = respDev!, initDER = initDER!, respStore2 = respStore, respT2 = respT
        let (box, sem) = background { () -> PairingResult in
            let rp = Pairing.responder(transport: respT2, localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init", trustStore: respStore2)
            return rp.result!
        }
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: InMemoryTrustStore())
        XCTAssertEqual(.identityChanged, ip.result ?? ip.confirm())
        XCTAssertEqual(.success, sem.wait(timeout: .now() + 5))
        XCTAssertEqual(.identityChanged, box.value)
        XCTAssertEqual(impostor.certificateDER, respStore.pinned(deviceID: "init"))
    }

    func testPinnedMatchingDerIsRepair() throws {
        let (initT, respT) = PipeFrameTransport.pair()
        let initStore = InMemoryTrustStore(), respStore = InMemoryTrustStore()
        try respStore.pin(deviceID: "init", certificateDER: initDev.certificateDER)
        let respDev = respDev!, initDER = initDER!, respStore2 = respStore, respT2 = respT
        let (box, sem) = background { () -> PairingResult in
            let rp = Pairing.responder(transport: respT2, localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init", trustStore: respStore2)
            return rp.confirm()
        }
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: initStore)
        XCTAssertEqual(.pinned, ip.confirm())
        XCTAssertEqual(.success, sem.wait(timeout: .now() + 5))
        XCTAssertEqual(.pinned, box.value)
    }

    func testMalformedCommitLengthRejected() throws {
        let (initT, respT) = PipeFrameTransport.pair()
        let respStore = InMemoryTrustStore()
        let respDev = respDev!, initDER = initDER!, respStore2 = respStore, respT2 = respT
        let (box, sem) = background { () -> PairingResult in
            let rp = Pairing.responder(transport: respT2, localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init", trustStore: respStore2)
            return rp.result!
        }
        // Hand-craft a request with a 16-byte (wrong-length) commit.
        var req = CompotePairingRequest()
        req.nonceCommit = Data(count: 16)
        var env = CompoteEnvelope(); env.protocolVersion = 1; env.pairingRequest = req
        try initT.writeFrame(env)
        let resp = try initT.readFrame()!
        guard case .pairingResponse(let r)? = resp.body else { return XCTFail("expected PairingResponse") }
        XCTAssertEqual(.reject, r.outcome)
        XCTAssertEqual(.protocolIncompatible, r.rejectReason)
        XCTAssertEqual(.success, sem.wait(timeout: .now() + 5))
        XCTAssertEqual(.protocolError, box.value)
        XCTAssertNil(respStore.pinned(deviceID: "init"))
    }

    func testCommitMismatchRejectedBeforePin() throws {
        let (initT, respT) = PipeFrameTransport.pair()
        let respStore = InMemoryTrustStore()
        let respDev = respDev!, initDER = initDER!, respStore2 = respStore, respT2 = respT
        let (box, sem) = background { () -> PairingResult in
            let rp = Pairing.responder(transport: respT2, localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init", trustStore: respStore2)
            return rp.result!
        }
        let realNonce = Data(repeating: 1, count: 32)
        var req = CompotePairingRequest(); req.nonceCommit = Sas.commit(realNonce)
        var env = CompoteEnvelope(); env.protocolVersion = 1; env.pairingRequest = req
        try initT.writeFrame(env)
        let resp = try initT.readFrame()!
        guard case .pairingResponse(let r)? = resp.body, r.outcome == .accept else { return XCTFail("expected ACCEPT") }
        // Reveal a DIFFERENT nonce (does not hash to the commit).
        var confirm = CompotePairingConfirm(); confirm.outcome = .accept; confirm.nonceReveal = Data(repeating: 2, count: 32)
        var env2 = CompoteEnvelope(); env2.protocolVersion = 1; env2.pairingConfirm = confirm
        try initT.writeFrame(env2)
        let c = try initT.readFrame()!
        guard case .pairingConfirm(let cc)? = c.body else { return XCTFail("expected PairingConfirm") }
        XCTAssertEqual(.reject, cc.outcome)
        XCTAssertEqual(.protocolIncompatible, cc.rejectReason)
        XCTAssertEqual(.success, sem.wait(timeout: .now() + 5))
        XCTAssertEqual(.commitFailed, box.value)
        XCTAssertNil(respStore.pinned(deviceID: "init"))
    }

    func testRateLimitedRejected() throws {
        let (initT, respT) = PipeFrameTransport.pair()
        let respStore = InMemoryTrustStore()
        let respDev = respDev!, initDER = initDER!, respStore2 = respStore, respT2 = respT
        let (box, sem) = background { () -> PairingResult in
            let rp = Pairing.responder(transport: respT2, localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init", trustStore: respStore2, rateLimiter: ClosureRateLimiter { _ in false })
            return rp.result!
        }
        let ip = Pairing.initiator(transport: initT, localDevice: initDev, peerLeafDER: respDER, peerDeviceID: "resp", trustStore: InMemoryTrustStore())
        XCTAssertEqual(.rateLimited, ip.result ?? ip.confirm())
        XCTAssertEqual(.success, sem.wait(timeout: .now() + 5))
        XCTAssertEqual(.rateLimited, box.value)
    }

    /// A peer that only reconnects (it still has our pin) never sends a PairingRequest.
    func testConnectionWithoutAPairingRequestIsNotAnAttempt() throws {
        let toResponder = BytePipe()
        toResponder.close()
        var asked = false
        _ = Pairing.responder(transport: PipeFrameTransport(input: toResponder, output: BytePipe()),
                              localDevice: respDev, peerLeafDER: initDER, peerDeviceID: "init",
                              trustStore: InMemoryTrustStore(),
                              rateLimiter: CountingLimiter { asked = true })
        XCTAssertFalse(asked)
    }

    private final class CountingLimiter: RateLimiter, @unchecked Sendable {
        let onAsk: () -> Void
        init(_ onAsk: @escaping () -> Void) { self.onAsk = onAsk }
        func allow(_ deviceID: String) -> Bool { onAsk(); return true }
    }
}
