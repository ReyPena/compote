import XCTest
import Network
import CompoteProtocol
@testable import CompoteTransport

/// Exercises `NetworkConnection.establish` over a real mutual-TLS loopback pair produced by
/// Task 1's `TlsEndpoint` — the same pinning setup as `TlsLoopbackTests`/`FramedConnectionTests`,
/// but driven through the full post-TLS handshake (`Identity` exchange + trust evaluation +
/// capability negotiation) rather than raw framing.
final class NetworkConnectionTests: XCTestCase {

    private func compoteIdentity(deviceID: String, incoming: [String], outgoing: [String]) -> CompoteIdentity {
        var id = CompoteIdentity()
        id.deviceID = deviceID
        id.deviceType = .desktop
        id.protocolVersion = 1
        id.incomingCapabilities = incoming
        id.outgoingCapabilities = outgoing
        return id
    }

    func testEstablishesTrustedSessionBothSides() throws {
        let server = try DeviceIdentity.generate(deviceID: "srv")
        let client = try DeviceIdentity.generate(deviceID: "cli")
        let serverStore = InMemoryTrustStore()
        try serverStore.pin(deviceID: "cli", certificateDER: client.certificateDER)
        let clientStore = InMemoryTrustStore()
        try clientStore.pin(deviceID: "srv", certificateDER: server.certificateDER)

        let listening = expectation(description: "listening")
        var boundPort: UInt16 = 0
        var serverConn: NWConnection?

        let localServerIdentity = compoteIdentity(deviceID: "srv", incoming: ["sms"], outgoing: ["battery"])
        let localClientIdentity = compoteIdentity(deviceID: "cli", incoming: ["battery"], outgoing: ["sms"])

        let serverEstablished = expectation(description: "server establish completed")
        let clientEstablished = expectation(description: "client establish completed")
        var serverSession: Session?
        var clientSession: Session?

        // `establish` owns starting the connection (it must not already be started), so the
        // server side is handed to it immediately from `onConnection`, and the client side is
        // handed to it immediately after `TlsEndpoint.connect` returns — nothing in between must
        // block waiting on the OTHER side's connection to progress, or both ends would deadlock
        // (the client's outbound SYN is never sent until `establish` calls `.start()` on it).
        let listener = try TlsEndpoint.listen(
            identity: server, trustStore: serverStore, expectedDeviceID: "cli", on: 0,
            ready: { port in boundPort = port; listening.fulfill() },
            onConnection: { conn in
                serverConn = conn
                NetworkConnection.establish(
                    connection: conn, localIdentity: localServerIdentity, trustStore: serverStore
                ) { result in
                    switch result {
                    case .success(let session): serverSession = session
                    case .failure(let error): XCTFail("server establish failed: \(error)")
                    }
                    serverEstablished.fulfill()
                }
            }
        )
        wait(for: [listening], timeout: 5)

        let clientConn = TlsEndpoint.connect(
            identity: client, trustStore: clientStore, expectedDeviceID: "srv",
            host: "127.0.0.1", port: boundPort
        )
        NetworkConnection.establish(
            connection: clientConn, localIdentity: localClientIdentity, trustStore: clientStore
        ) { result in
            switch result {
            case .success(let session): clientSession = session
            case .failure(let error): XCTFail("client establish failed: \(error)")
            }
            clientEstablished.fulfill()
        }

        wait(for: [serverEstablished, clientEstablished], timeout: 10)
        defer { clientConn.cancel(); serverConn?.cancel(); listener.cancel() }

        let srvSession = try XCTUnwrap(serverSession)
        XCTAssertEqual(srvSession.peer.deviceID, "cli")
        XCTAssertEqual(srvSession.trust, .trusted)
        // server can send battery (client receives it), server can receive sms (client sends it)
        XCTAssertEqual(srvSession.negotiated, Set(["battery", "sms"]))

        let cliSession = try XCTUnwrap(clientSession)
        XCTAssertEqual(cliSession.peer.deviceID, "srv")
        XCTAssertEqual(cliSession.trust, .trusted)
        XCTAssertEqual(cliSession.negotiated, Set(["battery", "sms"]))
    }

    /// An incoming (server) side accepts at TLS regardless of pin (device_id isn't known yet at
    /// that layer — see `TlsEndpoint`'s `expectedDeviceID == nil` branch). If the server's trust
    /// store already has a DIFFERENT cert pinned under the peer's device_id (e.g. from an earlier
    /// pairing that was later replaced by an impostor), `establish` must surface
    /// `Session.trust == .changed` rather than throwing or silently accepting — mirroring the JVM
    /// `Connection.establish` contract, which deliberately does not reject CHANGED itself.
    func testReportsChangedTrustToCaller() throws {
        let server = try DeviceIdentity.generate(deviceID: "srv")
        let client = try DeviceIdentity.generate(deviceID: "cli")
        let impostorClient = try DeviceIdentity.generate(deviceID: "cli") // same id, different cert/key

        let serverStore = InMemoryTrustStore()
        // Server already has a DIFFERENT cert pinned for "cli" than the one about to connect.
        try serverStore.pin(deviceID: "cli", certificateDER: impostorClient.certificateDER)
        let clientStore = InMemoryTrustStore()
        try clientStore.pin(deviceID: "srv", certificateDER: server.certificateDER)

        let listening = expectation(description: "listening")
        var boundPort: UInt16 = 0
        var serverConn: NWConnection?

        let localServerIdentity = compoteIdentity(deviceID: "srv", incoming: [], outgoing: [])
        let localClientIdentity = compoteIdentity(deviceID: "cli", incoming: [], outgoing: [])

        let serverEstablished = expectation(description: "server establish completed")
        let clientEstablished = expectation(description: "client establish completed")
        var serverSession: Session?

        // Incoming side: expectedDeviceID nil, so TLS itself does not enforce the (stale) pin.
        // `establish` is invoked immediately from `onConnection` (see the "both sides" test above
        // for why: it owns starting the connection, and nothing here can block on the other side).
        let listener = try TlsEndpoint.listen(
            identity: server, trustStore: serverStore, expectedDeviceID: nil, on: 0,
            ready: { port in boundPort = port; listening.fulfill() },
            onConnection: { conn in
                serverConn = conn
                NetworkConnection.establish(
                    connection: conn, localIdentity: localServerIdentity, trustStore: serverStore
                ) { result in
                    switch result {
                    case .success(let session): serverSession = session
                    case .failure(let error): XCTFail("server establish failed: \(error)")
                    }
                    serverEstablished.fulfill()
                }
            }
        )
        wait(for: [listening], timeout: 5)

        // Outgoing (client) side: real cert, trusts the server normally.
        let clientConn = TlsEndpoint.connect(
            identity: client, trustStore: clientStore, expectedDeviceID: "srv",
            host: "127.0.0.1", port: boundPort
        )
        NetworkConnection.establish(
            connection: clientConn, localIdentity: localClientIdentity, trustStore: clientStore
        ) { result in
            // Client's own trust is irrelevant to this test; just don't hang the pair.
            if case .failure(let error) = result {
                XCTFail("client establish failed: \(error)")
            }
            clientEstablished.fulfill()
        }

        wait(for: [serverEstablished, clientEstablished], timeout: 10)
        defer { clientConn.cancel(); serverConn?.cancel(); listener.cancel() }

        let srvSession = try XCTUnwrap(serverSession)
        XCTAssertEqual(srvSession.peer.deviceID, "cli")
        XCTAssertEqual(srvSession.trust, .changed,
                       "establish must report CHANGED to the caller, not reject it itself")
    }

    /// A `.waiting` state during the handshake phase (the Ventura+ manifestation of a pin
    /// rejection) must be surfaced as a hard `establish` failure, never an indefinite hang.
    func testWaitingDuringHandshakeIsReportedAsFailureNotHang() throws {
        let server = try DeviceIdentity.generate(deviceID: "srv")
        let impostor = try DeviceIdentity.generate(deviceID: "srv") // same id, different cert
        let client = try DeviceIdentity.generate(deviceID: "cli")
        let serverStore = InMemoryTrustStore()
        let clientStore = InMemoryTrustStore()
        try clientStore.pin(deviceID: "srv", certificateDER: impostor.certificateDER) // wrong pin

        let listening = expectation(description: "listening")
        var boundPort: UInt16 = 0
        let listener = try TlsEndpoint.listen(
            identity: server, trustStore: serverStore, expectedDeviceID: nil, on: 0,
            ready: { p in boundPort = p; listening.fulfill() },
            onConnection: { c in c.start(queue: .global()) }
        )
        wait(for: [listening], timeout: 5)

        let clientConn = TlsEndpoint.connect(
            identity: client, trustStore: clientStore, expectedDeviceID: "srv",
            host: "127.0.0.1", port: boundPort
        )

        let establishFailed = expectation(description: "establish reports failure, not a hang")
        NetworkConnection.establish(
            connection: clientConn,
            localIdentity: compoteIdentity(deviceID: "cli", incoming: [], outgoing: []),
            trustStore: clientStore
        ) { result in
            switch result {
            case .success:
                XCTFail("establish must not succeed against a changed pin")
            case .failure(let error):
                XCTAssertTrue(error is NetworkConnectionError)
            }
            establishFailed.fulfill()
        }

        wait(for: [establishFailed], timeout: 10)
        clientConn.cancel(); listener.cancel()
    }
}
