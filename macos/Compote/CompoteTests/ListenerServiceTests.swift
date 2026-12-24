import Network
import XCTest
import CompoteProtocol
import CompoteTransport
@testable import Compote

/// The real listener on an ephemeral loopback port: who may hold a connection open, how often a peer
/// may try to pair, and recovery after the listener itself fails.
@MainActor
final class ListenerServiceTests: XCTestCase {
    private var service: ListenerService!
    private var mac: DeviceIdentity!

    override func setUp() async throws {
        mac = try DeviceIdentity.generate(deviceID: "mac")
        service = ListenerService(device: mac, identity: identity("mac"), trustStore: InMemoryTrustStore(),
                                  portStore: InMemoryListenerPortStore())
    }

    override func tearDown() async throws { service.stop() }

    private func identity(_ id: String) -> CompoteIdentity {
        var identity = CompoteIdentity()
        identity.deviceID = id
        identity.protocolVersion = 1
        return identity
    }

    private func startedPort() async throws -> UInt16 {
        service.start()
        expectTrue(await waitUntil { if case .advertising = self.service.status { return true }; return false })
        return try XCTUnwrap(service.boundPort)
    }

    /// Any device on the network can open a TCP connection. One that never starts TLS must not keep
    /// a socket of this app open forever.
    func testConnectionThatNeverStartsTlsIsClosed() async throws {
        service.acceptTimeout = 0.5
        let port = try await startedPort()
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let connected = TestFlag(), closed = TestFlag()
        conn.stateUpdateHandler = { if case .ready = $0 { connected.set() } }
        conn.start(queue: .global())
        expectTrue(await waitUntil { connected.value })
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in closed.set() }
        expectTrue(await waitUntil({ closed.value }, tries: 150))
        conn.cancel()
    }

    func testSixthPairingAttemptIsRefused() async throws {
        service.onInboundSession = { session in
            Task {
                _ = try? await session.run()
                session.teardown()
            }
        }
        let port = try await startedPort()
        let phone = try DeviceIdentity.generate(deviceID: "phone")
        var results: [PairingResult?] = []
        for _ in 0..<6 { results.append(try await pairingResult(phone, port: port)) }
        XCTAssertEqual(results.last, .rateLimited)
        XCTAssertFalse(results.dropLast().contains(.rateLimited))
    }

    /// One attempt that carries an unknown QR token, so it is answered without anyone confirming.
    private func pairingResult(_ phone: DeviceIdentity, port: UInt16) async throws -> PairingResult? {
        let conn = TlsEndpoint.connect(identity: phone, trustStore: InMemoryTrustStore(), expectedDeviceID: nil,
                                       host: "127.0.0.1", port: port)
        defer { conn.cancel() }
        let ready = TestFlag()
        conn.stateUpdateHandler = { if case .ready = $0 { ready.set() } }
        conn.start(queue: .global())
        expectTrue(await waitUntil { ready.value })
        let hello = identity("phone"), macLeaf = mac.certificateDER
        let established = await Task.detached {
            try? Connection.establishOrPair(
                transport: BlockingNWFrameTransport(connection: conn), localDevice: phone, localIdentity: hello,
                presentedLeafDER: macLeaf, trustStore: InMemoryTrustStore(), isInitiator: true,
                token: Data(repeating: 7, count: QrToken.tokenLen),
                expectedFingerprint: QrToken.fingerprint(Data(macLeaf)))
        }.value
        try await Task.sleep(for: .milliseconds(100))   // let the listener free its one pairing slot
        guard case .needsPairing(_, _, let pending)? = established else { return nil }
        return pending.result
    }

    func testRateLimitForgetsOldAttemptsAndCountsEachAddressAndDevice() {
        let limiter = PairingRateLimiter()
        let start = Date()
        for i in 0..<5 { XCTAssertTrue(limiter.allow(deviceID: "d\(i)", address: "a", now: start)) }
        XCTAssertFalse(limiter.allow(deviceID: "other", address: "a", now: start), "same address")
        XCTAssertTrue(limiter.allow(deviceID: "other", address: "b", now: start))
        XCTAssertTrue(limiter.allow(deviceID: "d0", address: "a", now: start.addingTimeInterval(601)))
    }

    func testStartWorksAgainAfterTheListenerFailed() async throws {
        _ = try await startedPort()
        service.handleListenerState(.failed(.posix(.ENETDOWN)), of: service.listenerGeneration)
        expectTrue(await waitUntil { if case .failed = self.service.status { return true }; return false })
        _ = try await startedPort()
    }

    /// A connection that is still being set up when the listener stops must not revive its status.
    func testStopStaysStopped() async throws {
        service.start()
        service.stop()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(service.status, .idle)
    }
}
