import XCTest
import Foundation
import Network
import Security
import CompoteProtocol
@testable import CompoteTransport

/// Cross-language interop rig: the Swift side (this test) plays the mutual-TLS **client** against
/// the real JVM `:core:transport` `Tls` server (see `InteropServerTest.kt`).
///
/// Gated on `COMPOTE_INTEROP_DIR` (via `XCTSkip`) so it is inert under a normal `swift test` run
/// and only fires when the interop harness (`tools/interop/run-interop.sh`) drives it with a
/// shared coordination directory. Coordination is entirely file-based; see the harness script.
///
/// Wire assertions proven from the Swift side:
///  1. TLS 1.3 mutual handshake completes with the JVM server (`establish` reaching `.success`).
///  2. `Identity` envelopes exchange (peer.deviceID + negotiated capabilities asserted).
///  3. `Session.trust == .trusted` — the pre-pinned JVM server cert matches what was presented.
///  4. The JVM server cert DER read from the live connection metadata is byte-identical to the DER
///     that was pinned (== contents of jvm-cert.der); the extracted DER is written to
///     swift-saw-jvm.der so the harness can also cross-check it against jvm-cert.der on disk.
final class InteropClientTests: XCTestCase {

    private let serverID = "jvm-interop-server"
    private let clientID = "swift-interop-client"

    private func compoteIdentity(deviceID: String, incoming: [String], outgoing: [String]) -> CompoteIdentity {
        var id = CompoteIdentity()
        id.deviceID = deviceID
        id.deviceType = .desktop
        id.protocolVersion = 1
        id.incomingCapabilities = incoming
        id.outgoingCapabilities = outgoing
        return id
    }

    private func writeAtomic(_ url: URL, _ data: Data) throws {
        let tmp = url.appendingPathExtension("tmp")
        try data.write(to: tmp)
        // Overwrites atomically if a stale target exists.
        _ = try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tmp, to: url)
    }

    private func waitForFile(_ url: URL, timeout: TimeInterval) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: url), !data.isEmpty { return data }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw XCTSkip("timed out after \(timeout)s waiting for \(url.path)")
    }

    /// Independently extract the DER of the leaf cert the peer presented on THIS live connection,
    /// using only public Network/Security APIs — a separate read from the library's own trust
    /// evaluation, so the DER-parity assertion is genuinely independent.
    private func presentedPeerLeafDER(_ connection: NWConnection) -> Data? {
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        var der: Data?
        let ok = sec_protocol_metadata_access_peer_certificate_chain(tls.securityProtocolMetadata) { certificate in
            if der == nil {
                let secCert = sec_certificate_copy_ref(certificate).takeRetainedValue()
                der = SecCertificateCopyData(secCert) as Data
            }
        }
        return ok ? der : nil
    }

    func testSwiftClientCompletesMutualTlsWithJvmServer() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["COMPOTE_INTEROP_DIR"] else {
            throw XCTSkip("COMPOTE_INTEROP_DIR not set; interop test only runs under the harness")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)

        // Generate our identity and publish our cert DER for the JVM side to pin.
        let identity = try DeviceIdentity.generate(deviceID: clientID)
        try writeAtomic(dir.appendingPathComponent("swift-cert.der"), Data(identity.certificateDER))

        // Wait for the JVM server's cert DER (to pin) and its bound port (readiness signal).
        let jvmDER = [UInt8](try waitForFile(dir.appendingPathComponent("jvm-cert.der"), timeout: 120))
        let portData = try waitForFile(dir.appendingPathComponent("jvm-port.txt"), timeout: 120)
        guard let portStr = String(data: portData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let port = UInt16(portStr) else {
            return XCTFail("could not parse JVM port from jvm-port.txt")
        }

        let store = InMemoryTrustStore()
        try store.pin(deviceID: serverID, certificateDER: jvmDER)

        let local = compoteIdentity(deviceID: clientID, incoming: ["battery"], outgoing: ["sms"])
        let clientConn = TlsEndpoint.connect(
            identity: identity, trustStore: store, expectedDeviceID: serverID,
            host: "127.0.0.1", port: port
        )

        let established = expectation(description: "client establish completed")
        var session: Session?
        NetworkConnection.establish(
            connection: clientConn, localIdentity: local, trustStore: store
        ) { result in
            switch result {
            case .success(let s): session = s
            case .failure(let error): XCTFail("Swift client establish failed: \(error)")
            }
            established.fulfill()
        }
        wait(for: [established], timeout: 120)

        let cliSession = try XCTUnwrap(session, "no session; handshake or identity exchange failed")

        // Assertions 1 (handshake reached ready) + 2 (identity exchanged) + 3 (TRUSTED).
        XCTAssertEqual(cliSession.peer.deviceID, serverID)
        XCTAssertEqual(cliSession.trust, .trusted, "pre-pinned JVM server cert must evaluate TRUSTED")
        XCTAssertEqual(cliSession.negotiated, Set(["battery", "sms"]))

        // Assertion 4: pinned bytes == on-wire bytes. `trust == .trusted` already proves the
        // pinned DER equals what the trust store read from the live connection; here we ALSO
        // extract the on-wire DER independently and assert byte-equality, and persist it so the
        // harness can cross-check against jvm-cert.der on disk.
        let presented = try XCTUnwrap(presentedPeerLeafDER(clientConn), "no peer cert on established connection")
        XCTAssertEqual([UInt8](presented), jvmDER, "on-wire JVM server DER must equal the pinned DER")
        try writeAtomic(dir.appendingPathComponent("swift-saw-jvm.der"), presented)

        // Record the verdict for the harness.
        let resultText = """
        trust=\(cliSession.trust)
        peer=\(cliSession.peer.deviceID)
        negotiated=\(cliSession.negotiated.sorted().joined(separator: ","))

        """
        try writeAtomic(dir.appendingPathComponent("swift-result.txt"), Data(resultText.utf8))

        clientConn.cancel()
    }
}
