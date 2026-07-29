import XCTest
import CompoteProtocol
@testable import CompoteTransport

final class ConnectionPairingTests: XCTestCase {
    private func identity(_ id: String, caps: [String]) -> CompoteIdentity {
        var i = CompoteIdentity()
        i.deviceID = id
        i.deviceType = .phone
        i.protocolVersion = 1
        i.incomingCapabilities = caps
        i.outgoingCapabilities = caps
        return i
    }

    private final class Box<T>: @unchecked Sendable { var value: T? }
    private func background<T>(_ body: @escaping @Sendable () -> T) -> (Box<T>, DispatchSemaphore) {
        let box = Box<T>(); let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { box.value = body(); sem.signal() }
        return (box, sem)
    }

    func testUnpinnedPeersPairAndPinBothSides() throws {
        let server = try DeviceIdentity.generate(deviceID: "srv")
        let client = try DeviceIdentity.generate(deviceID: "cli")
        let serverStore = InMemoryTrustStore(), clientStore = InMemoryTrustStore()
        let (clientT, serverT) = PipeFrameTransport.pair()

        let srvId = identity("srv", caps: ["compote.ping"])
        let cliDER = client.certificateDER
        let serverStore2 = serverStore, serverT2 = serverT
        let (box, sem) = background { () -> (String?, PairingResult)? in
            let est = try? Connection.establishOrPair(
                transport: serverT2, localDevice: server, localIdentity: srvId,
                presentedLeafDER: cliDER, trustStore: serverStore2, isInitiator: false)
            guard case .needsPairing(_, _, let pending)? = est else { return nil }
            return (pending.sasCode, pending.confirm())
        }

        let est = try Connection.establishOrPair(
            transport: clientT, localDevice: client, localIdentity: identity("cli", caps: ["compote.ping"]),
            presentedLeafDER: server.certificateDER, trustStore: clientStore, isInitiator: true)
        guard case .needsPairing(let peer, _, let pending) = est else { return XCTFail("expected needsPairing") }
        XCTAssertEqual("srv", peer.deviceID)
        XCTAssertNotNil(pending.sasCode)
        let clientRes = pending.confirm()

        XCTAssertEqual(.success, sem.wait(timeout: .now() + 5))
        let (serverSas, serverRes) = box.value!!
        XCTAssertEqual(pending.sasCode, serverSas)
        XCTAssertEqual(.pinned, clientRes)
        XCTAssertEqual(.pinned, serverRes)
        XCTAssertEqual(server.certificateDER, clientStore.pinned(deviceID: "srv"))
        XCTAssertEqual(client.certificateDER, serverStore.pinned(deviceID: "cli"))
    }

    func testPinnedMatchingPeerTakesReconnectPath() throws {
        let server = try DeviceIdentity.generate(deviceID: "srv")
        let client = try DeviceIdentity.generate(deviceID: "cli")
        let serverStore = InMemoryTrustStore(), clientStore = InMemoryTrustStore()
        try serverStore.pin(deviceID: "cli", certificateDER: client.certificateDER)
        try clientStore.pin(deviceID: "srv", certificateDER: server.certificateDER)
        let (clientT, serverT) = PipeFrameTransport.pair()

        let srvId = identity("srv", caps: [])
        let cliDER = client.certificateDER
        let serverStore2 = serverStore, serverT2 = serverT
        let (box, sem) = background { () -> Established? in
            try? Connection.establishOrPair(
                transport: serverT2, localDevice: server, localIdentity: srvId,
                presentedLeafDER: cliDER, trustStore: serverStore2, isInitiator: false)
        }

        let est = try Connection.establishOrPair(
            transport: clientT, localDevice: client, localIdentity: identity("cli", caps: []),
            presentedLeafDER: server.certificateDER, trustStore: clientStore, isInitiator: true)
        guard case .ready(let session) = est else { return XCTFail("expected ready") }
        XCTAssertEqual(.trusted, session.trust)
        XCTAssertEqual(.success, sem.wait(timeout: .now() + 5))
        guard case .ready? = box.value else { return XCTFail("expected server ready") }
    }
}
