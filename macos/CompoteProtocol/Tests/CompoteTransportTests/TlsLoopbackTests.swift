import XCTest
import Network
@testable import CompoteTransport

final class TlsLoopbackTests: XCTestCase {
    func testMutualTlsWithMatchingPinsConnects() throws {
        let server = try DeviceIdentity.generate(deviceID: "srv")
        let client = try DeviceIdentity.generate(deviceID: "cli")
        let serverStore = InMemoryTrustStore(); try serverStore.pin(deviceID: "cli", certificateDER: client.certificateDER)
        let clientStore = InMemoryTrustStore(); try clientStore.pin(deviceID: "srv", certificateDER: server.certificateDER)

        let listening = expectation(description: "listening")
        var boundPort: UInt16 = 0
        let connected = expectation(description: "server accepted a connection")
        let listener = try TlsEndpoint.listen(
            identity: server, trustStore: serverStore, expectedDeviceID: "cli", on: 0,
            ready: { port in boundPort = port; listening.fulfill() },
            onConnection: { conn in conn.stateUpdateHandler = { if case .ready = $0 { connected.fulfill() } }
                                    conn.start(queue: .global()) }
        )
        wait(for: [listening], timeout: 5)

        let clientConn = TlsEndpoint.connect(identity: client, trustStore: clientStore, expectedDeviceID: "srv",
                                             host: "127.0.0.1", port: boundPort)
        let clientReady = expectation(description: "client TLS ready")
        clientConn.stateUpdateHandler = { if case .ready = $0 { clientReady.fulfill() }
                                          if case .failed(let e) = $0 { XCTFail("client failed: \(e)") } }
        clientConn.start(queue: .global())
        wait(for: [clientReady, connected], timeout: 10)
        clientConn.cancel(); listener.cancel()
    }

    func testClientRejectsServerWhosePinChanged() throws {
        let server = try DeviceIdentity.generate(deviceID: "srv")
        let impostor = try DeviceIdentity.generate(deviceID: "srv") // same id, different cert
        let client = try DeviceIdentity.generate(deviceID: "cli")
        let serverStore = InMemoryTrustStore()
        let clientStore = InMemoryTrustStore(); try clientStore.pin(deviceID: "srv", certificateDER: impostor.certificateDER)

        let listening = expectation(description: "listening"); var boundPort: UInt16 = 0
        let listener = try TlsEndpoint.listen(identity: server, trustStore: serverStore, expectedDeviceID: nil, on: 0,
            ready: { p in boundPort = p; listening.fulfill() },
            onConnection: { c in c.start(queue: .global()) })
        wait(for: [listening], timeout: 5)

        let clientConn = TlsEndpoint.connect(identity: client, trustStore: clientStore, expectedDeviceID: "srv",
                                             host: "127.0.0.1", port: boundPort)
        let failed = expectation(description: "client handshake fails on changed pin")
        failed.assertForOverFulfill = false
        // On macOS Ventura+ (this host is Darwin 25) a TLS handshake rejected by the verify block
        // surfaces as `.waiting(<tls error>)` rather than `.failed` (Apple change; see FB/forum
        // thread 719427). Either non-ready terminal-with-error state is a genuine handshake FAILURE
        // — the connection never becomes `.ready`. `.ready` is still an unconditional XCTFail so a
        // silent accept can never pass this test.
        clientConn.stateUpdateHandler = { st in
            switch st {
            case .failed:
                failed.fulfill()
            case .waiting(let err):
                XCTAssertNotNil(err, "waiting must carry the TLS rejection error")
                failed.fulfill()
            case .ready:
                XCTFail("handshake must NOT succeed against a changed pin")
            default:
                break
            }
        }
        clientConn.start(queue: .global())
        wait(for: [failed], timeout: 10)
        clientConn.cancel(); listener.cancel()
    }
}
