import XCTest
import Foundation
import Network
import CompoteProtocol
@testable import CompoteTransport

/// Cross-language integration rig, Phase B (`tools/interop/run-interop.sh`): the Swift side plays
/// the pairing **initiator** (TLS client) against the real JVM `:core:transport` pairing
/// **responder** (TLS server, see `InteropPairingServerTest.kt`).
///
/// Proves, over the real cross-language TLS connection with EMPTY trust stores on both sides:
///   1. discover — endpoint obtained (documented loopback shim; JVM exercises a real UdpBeacon
///      advertise→browse round-trip, then hands the endpoint over the coordination dir).
///   2. SAS pair — `establishOrPair` runs the §5.1 commit-then-reveal sequence live; the derived
///      grouped SAS is written to `swift-sas.txt` for the harness to assert byte-identical to the
///      JVM-derived `jvm-sas.txt`. Both `confirm()` → both pin.
///   3. reconnect — a second connection over the now-populated stores → `.ready`, no pairing.
///   4. capability exchange + ping/battery round-trip over the reconnected session.
///
/// Gated on `COMPOTE_INTEROP_DIR` (via `XCTSkip`) so it is inert under a normal `swift test`.
final class InteropPairingClientTests: XCTestCase {

    private let serverID = "jvm-pair-server"
    private let clientID = "swift-pair-client"

    func testSasPairReconnectAndSession() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["COMPOTE_INTEROP_DIR"] else {
            throw XCTSkip("COMPOTE_INTEROP_DIR not set; interop test only runs under the harness")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)

        let identity = try DeviceIdentity.generate(deviceID: clientID)
        let store = InMemoryTrustStore() // EMPTY: unpinned first contact.

        // --- Stage 1: discover (documented loopback shim; see JVM side for the real beacon hop) ---
        let discData = try InteropIO.waitForFile(dir.appendingPathComponent("discovery.txt"), timeout: 120)
        let disc = String(decoding: discData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // Format: "<deviceId>:<host>:<port>"
        let parts = disc.split(separator: ":")
        guard parts.count == 3, String(parts[0]) == serverID,
              let port = UInt16(parts[2]) else {
            return XCTFail("could not parse discovery.txt: \(disc)")
        }
        let host = String(parts[1])

        // Swift's incoming/outgoing are the mirror of the JVM's, so negotiation yields {battery,ping}.
        // display-only device metadata (§4) is set so the harness can prove it round-trips byte-exact.
        var local = interopIdentity(deviceID: clientID, incoming: ["battery"], outgoing: ["ping"])
        local.displayName = "Rey's Pixel 8"
        local.manufacturer = "Google"
        local.model = "Pixel 8"

        // --- Stage 2: SAS pair (headline) -------------------------------------------------------
        let conn1 = TlsEndpoint.connect(identity: identity, trustStore: store,
                                        expectedDeviceID: serverID, host: host, port: port)
        try interopStartAndAwaitReady(conn1)
        let peerDER1 = try XCTUnwrap(interopPresentedLeafDER(conn1), "no peer cert on pairing connection")
        let transport1 = BlockingNWFrameTransport(connection: conn1)

        let est1 = try Connection.establishOrPair(
            transport: transport1, localDevice: identity, localIdentity: local,
            presentedLeafDER: peerDER1, trustStore: store, isInitiator: true)
        guard case .needsPairing(let peer, _, let pending) = est1 else {
            return XCTFail("expected needsPairing on first contact, got \(est1)")
        }
        XCTAssertEqual(peer.deviceID, serverID)
        let sas = try XCTUnwrap(pending.sasCode, "SAS path must expose a grouped code")
        try InteropIO.writeAtomic(dir.appendingPathComponent("swift-sas.txt"), sas)

        let pairResult = pending.confirm()
        XCTAssertEqual(pairResult, .pinned, "Swift side must PIN after mutual confirm")
        XCTAssertEqual(store.evaluate(deviceID: serverID, presentedDER: peerDER1), .trusted,
                       "peer cert must be pinned+trusted after confirm")
        conn1.cancel()

        // --- Stage 3: reconnect (trust stores now populated → no pairing) -----------------------
        let conn2 = TlsEndpoint.connect(identity: identity, trustStore: store,
                                        expectedDeviceID: serverID, host: host, port: port)
        try interopStartAndAwaitReady(conn2)
        let peerDER2 = try XCTUnwrap(interopPresentedLeafDER(conn2), "no peer cert on reconnect")
        let transport2 = BlockingNWFrameTransport(connection: conn2)

        let est2 = try Connection.establishOrPair(
            transport: transport2, localDevice: identity, localIdentity: local,
            presentedLeafDER: peerDER2, trustStore: store, isInitiator: true)
        guard case .ready(let session) = est2 else {
            return XCTFail("expected .ready on reconnect (no re-pairing), got \(est2)")
        }
        XCTAssertEqual(session.trust, .trusted, "reconnect must be TRUSTED with no re-pairing")

        // --- Stage 4: capability exchange + metadata + ping/battery -----------------------------
        XCTAssertEqual(session.negotiated, Set(["battery", "ping"]),
                       "negotiated capabilities from the Identity exchange")

        // Stage 4a: the JVM peer's display-only Identity metadata must arrive byte-exact (§4).
        XCTAssertEqual(session.peer.displayName, "Rey's Mac Studio", "peer display_name round-trip")
        XCTAssertEqual(session.peer.manufacturer, "Apple", "peer manufacturer round-trip")
        XCTAssertEqual(session.peer.model, "Mac14,13", "peer model round-trip")

        // Stage 4b: ping (sent) / battery (received).
        var pingEnv = CompoteEnvelope()
        pingEnv.protocolVersion = 1
        var ping = CompotePing()
        ping.message = "compote-interop-ping"
        pingEnv.ping = ping
        try transport2.writeFrame(pingEnv)

        let batEnv = try XCTUnwrap(try transport2.readFrame(), "no battery frame from JVM")
        guard case .battery(let battery)? = batEnv.body else {
            return XCTFail("expected a Battery envelope, got \(String(describing: batEnv.body))")
        }
        XCTAssertEqual(battery.level, 77)
        XCTAssertTrue(battery.charging)
        XCTAssertTrue(battery.low, "Battery.low must round-trip as the sent non-default true")

        // Stage 4c: notification mirroring (§8.5). The JVM (phone role) mirrors a Notification and
        // a NotificationRemoved; assert every field byte-exact, then act on the mirror by sending a
        // NotificationAction{key, ACTION_DISMISS} back to the JVM.
        let notifEnv = try XCTUnwrap(try transport2.readFrame(), "no Notification frame from JVM")
        guard case .notification(let notif)? = notifEnv.body else {
            return XCTFail("expected a Notification envelope, got \(String(describing: notifEnv.body))")
        }
        XCTAssertEqual(notif.key, "notif-key-42")
        XCTAssertEqual(notif.appName, "Messages")
        XCTAssertEqual(notif.packageName, "com.google.android.apps.messaging")
        XCTAssertEqual(notif.title, "Mom")
        XCTAssertEqual(notif.text, "Dinner at 7pm")
        XCTAssertEqual(notif.postedAtMs, 1722355200000)
        XCTAssertTrue(notif.dismissible, "Notification.dismissible must round-trip as sent true")
        XCTAssertEqual(notif.category, "msg")

        let removedEnv = try XCTUnwrap(try transport2.readFrame(), "no NotificationRemoved frame from JVM")
        guard case .notificationRemoved(let removed)? = removedEnv.body else {
            return XCTFail("expected a NotificationRemoved envelope, got \(String(describing: removedEnv.body))")
        }
        XCTAssertEqual(removed.key, "notif-key-7")

        var actEnv = CompoteEnvelope()
        actEnv.protocolVersion = 1
        var action = CompoteNotificationAction()
        action.key = "notif-key-42"
        action.action = .dismiss
        actEnv.notificationAction = action
        try transport2.writeFrame(actEnv)

        // Stage 4d: clipboard round-trip (§8.6). The JVM (phone role) sends a Clipboard{text, at_ms}
        // with known values; assert both fields byte-exact, then send our own Clipboard back to the
        // JVM (which asserts it), proving the bidirectional round-trip.
        let clipEnv = try XCTUnwrap(try transport2.readFrame(), "no Clipboard frame from JVM")
        guard case .clipboard(let clip)? = clipEnv.body else {
            return XCTFail("expected a Clipboard envelope, got \(String(describing: clipEnv.body))")
        }
        XCTAssertEqual(clip.text, "copy from phone ✂️", "Clipboard text must round-trip byte-exact")
        XCTAssertEqual(clip.atMs, 1722355260000, "Clipboard at_ms must round-trip byte-exact")

        var clipOutEnv = CompoteEnvelope()
        clipOutEnv.protocolVersion = 1
        var clipOut = CompoteClipboard()
        clipOut.text = "copy from mac"
        clipOut.atMs = 1722355320000
        clipOutEnv.clipboard = clipOut
        try transport2.writeFrame(clipOutEnv)

        let resultText = """
        sas-pair=pinned
        sas=\(sas)
        reconnect-trust=trusted
        negotiated=\(session.negotiated.sorted().joined(separator: ","))
        peer-display=\(session.peer.displayName)
        peer-manufacturer=\(session.peer.manufacturer)
        peer-model=\(session.peer.model)
        ping-sent=\(ping.message)
        battery-recv=\(battery.level)/\(battery.charging)/\(battery.low)
        notif-recv=\(notif.key)/\(notif.appName)/\(notif.packageName)/\(notif.title)/\(notif.text)/\(notif.postedAtMs)/\(notif.dismissible)/\(notif.category)
        notif-removed=\(removed.key)
        notif-dismiss-sent=\(action.key)/ACTION_DISMISS
        clip-recv=\(clip.text)/\(clip.atMs)
        clip-sent=copy from mac/1722355320000

        """
        try InteropIO.writeAtomic(dir.appendingPathComponent("swift-result.txt"), resultText)
        conn2.cancel()
    }
}
