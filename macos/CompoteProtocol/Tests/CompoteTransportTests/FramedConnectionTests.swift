import XCTest
import Network
import CompoteProtocol
@testable import CompoteTransport

/// Exercises `FramedConnection` over a real, established mutual-TLS `NWConnection` pair
/// produced by Task 1's `TlsEndpoint` (same pinning setup as `TlsLoopbackTests`). This proves
/// the framing/streaming-decode logic works over actual encrypted socket I/O, not a mock.
final class FramedConnectionTests: XCTestCase {

    /// Brings up a mutual-TLS loopback pair and hands back framed wrappers for both ends once
    /// both sides report `.ready`.
    private func makeTlsFramedPair() throws -> (client: FramedConnection, server: FramedConnection, listener: NWListener, clientConn: NWConnection) {
        let server = try DeviceIdentity.generate(deviceID: "srv")
        let client = try DeviceIdentity.generate(deviceID: "cli")
        let serverStore = InMemoryTrustStore()
        try serverStore.pin(deviceID: "cli", certificateDER: client.certificateDER)
        let clientStore = InMemoryTrustStore()
        try clientStore.pin(deviceID: "srv", certificateDER: server.certificateDER)

        let listening = expectation(description: "listening")
        var boundPort: UInt16 = 0
        let serverAccepted = expectation(description: "server accepted a ready connection")
        var serverConn: NWConnection?

        let listener = try TlsEndpoint.listen(
            identity: server, trustStore: serverStore, expectedDeviceID: "cli", on: 0,
            ready: { port in boundPort = port; listening.fulfill() },
            onConnection: { conn in
                serverConn = conn
                conn.stateUpdateHandler = { if case .ready = $0 { serverAccepted.fulfill() } }
                conn.start(queue: DispatchQueue(label: "compote.test.server"))
            }
        )
        wait(for: [listening], timeout: 5)

        let clientConn = TlsEndpoint.connect(identity: client, trustStore: clientStore, expectedDeviceID: "srv",
                                              host: "127.0.0.1", port: boundPort)
        let clientReady = expectation(description: "client TLS ready")
        clientConn.stateUpdateHandler = { state in
            if case .ready = state { clientReady.fulfill() }
            if case .failed(let e) = state { XCTFail("client failed: \(e)") }
        }
        clientConn.start(queue: DispatchQueue(label: "compote.test.client"))

        wait(for: [clientReady, serverAccepted], timeout: 10)

        let clientFramed = FramedConnection(connection: clientConn)
        let serverFramed = FramedConnection(connection: try XCTUnwrap(serverConn))
        return (clientFramed, serverFramed, listener, clientConn)
    }

    private func pingEnvelope(_ message: String) -> CompoteEnvelope {
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        env.messageID = UUID().uuidString
        var ping = CompotePing()
        ping.message = message
        env.ping = ping
        return env
    }

    func testSendReceivePingOverTls() throws {
        let (client, server, listener, clientConn) = try makeTlsFramedPair()
        defer { clientConn.cancel(); listener.cancel() }

        let sent = expectation(description: "client send completed without error")
        let received = expectation(description: "server received the ping envelope")

        server.receiveOne { result in
            switch result {
            case .success(let env):
                XCTAssertEqual(env.body, .ping(CompotePing.with { $0.message = "hi" }))
                received.fulfill()
            case .failure(let error):
                XCTFail("receiveOne failed: \(error)")
            }
        }

        client.send(pingEnvelope("hi")) { error in
            XCTAssertNil(error)
            sent.fulfill()
        }

        wait(for: [sent, received], timeout: 10)
    }

    func testTwoFramesReceivedInOrder() throws {
        let (client, server, listener, clientConn) = try makeTlsFramedPair()
        defer { clientConn.cancel(); listener.cancel() }

        let sentFirst = expectation(description: "first send completed")
        let sentSecond = expectation(description: "second send completed")
        let receivedFirst = expectation(description: "first envelope received")
        let receivedSecond = expectation(description: "second envelope received")

        // Send both frames back-to-back before the server starts reading, so they are likely
        // to land in a single `NWConnection.receive` chunk — exercising the buffer's ability to
        // decode multiple complete frames without re-touching the socket in between.
        client.send(pingEnvelope("first")) { error in
            XCTAssertNil(error)
            sentFirst.fulfill()
        }
        client.send(pingEnvelope("second")) { error in
            XCTAssertNil(error)
            sentSecond.fulfill()
        }
        wait(for: [sentFirst, sentSecond], timeout: 10)

        server.receiveOne { result in
            switch result {
            case .success(let env):
                XCTAssertEqual(env.ping.message, "first")
                receivedFirst.fulfill()
            case .failure(let error):
                XCTFail("first receiveOne failed: \(error)")
            }

            server.receiveOne { result2 in
                switch result2 {
                case .success(let env2):
                    XCTAssertEqual(env2.ping.message, "second")
                    receivedSecond.fulfill()
                case .failure(let error2):
                    XCTFail("second receiveOne failed: \(error2)")
                }
            }
        }

        wait(for: [receivedFirst, receivedSecond], timeout: 10)
    }
}
