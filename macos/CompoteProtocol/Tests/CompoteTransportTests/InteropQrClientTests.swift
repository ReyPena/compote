import XCTest
import Foundation
import Network
import CompoteProtocol
@testable import CompoteTransport

/// Cross-language integration rig, Phase C (`tools/interop/run-interop.sh`): the QR-token pairing
/// path. The JVM side is the **displayer** (renders the QR: its own cert fingerprint + a one-time
/// token) and acts as the pairing responder; the Swift side is the **scanner**/initiator.
///
/// The Swift side parses the real canonical QR URI written by the JVM (`QrToken.parse`), dials the
/// endpoint, and passes the scanned `token` + `expectedFingerprint` into `establishOrPair`. The
/// presented leaf cert's SHA-256 must match the QR fingerprint → pin directly, with NO SAS shown.
///
/// Gated on `COMPOTE_INTEROP_DIR` (via `XCTSkip`) so it is inert under a normal `swift test`.
final class InteropQrClientTests: XCTestCase {

    private let serverID = "jvm-qr-server"
    private let clientID = "swift-qr-client"

    func testQrTokenPathPinsWithoutSas() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["COMPOTE_INTEROP_DIR"] else {
            throw XCTSkip("COMPOTE_INTEROP_DIR not set; interop test only runs under the harness")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)

        let identity = try DeviceIdentity.generate(deviceID: clientID)
        let store = InMemoryTrustStore() // EMPTY: QR pins on first contact.

        // "Scan" the QR the JVM displayer rendered: parse the real canonical pairing URI.
        let qrData = try InteropIO.waitForFile(dir.appendingPathComponent("qr.txt"), timeout: 120)
        let uri = String(decoding: qrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let qr = try QrToken.parse(uri)
        XCTAssertEqual(qr.deviceID, serverID)
        guard let port = UInt16(exactly: qr.port) else { return XCTFail("bad QR port \(qr.port)") }

        let local = interopIdentity(deviceID: clientID, incoming: ["ping"], outgoing: ["ping"])

        let conn = TlsEndpoint.connect(identity: identity, trustStore: store,
                                       expectedDeviceID: serverID, host: qr.host, port: port)
        try interopStartAndAwaitReady(conn)
        let peerDER = try XCTUnwrap(interopPresentedLeafDER(conn), "no peer cert on QR connection")
        let transport = BlockingNWFrameTransport(connection: conn)

        let est = try Connection.establishOrPair(
            transport: transport, localDevice: identity, localIdentity: local,
            presentedLeafDER: peerDER, trustStore: store, isInitiator: true,
            token: qr.token, expectedFingerprint: qr.fingerprint)

        guard case .needsPairing(let peer, _, let pending) = est else {
            return XCTFail("expected needsPairing (auto-resolved QR), got \(est)")
        }
        XCTAssertEqual(peer.deviceID, serverID)
        XCTAssertNil(pending.sasCode, "QR path must NOT surface a SAS code")
        XCTAssertEqual(pending.result, .pinned, "QR fingerprint match must auto-pin")
        XCTAssertEqual(store.evaluate(deviceID: serverID, presentedDER: peerDER), .trusted)

        let resultText = """
        qr-pair=pinned
        sas-shown=\(pending.sasCode == nil ? "none" : pending.sasCode!)
        fingerprint=\(qr.fingerprint)

        """
        try InteropIO.writeAtomic(dir.appendingPathComponent("swift-result.txt"), resultText)
        conn.cancel()
    }
}
