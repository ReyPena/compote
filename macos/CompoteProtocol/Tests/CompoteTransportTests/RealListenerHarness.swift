import XCTest
import Foundation
import Network
import CompoteProtocol
@testable import CompoteTransport

/// Headless real responder/listener for the Task-3 end-to-end proof (`docs/superpowers/plans/
/// 2026-07-29-real-peer-wiring.md`): stands up a REAL mutual-TLS `NWListener` on a KNOWN TCP port
/// (via `TlsEndpoint.listen` — the SAME code path the macOS app's `ListenerService` uses), accepts a
/// real inbound connection, and drives `Connection.establishOrPair` as the SAS-mode RESPONDER over a
/// real socket. It logs its own cert fingerprint (before any connection) and, on a completed
/// handshake, the derived SAS + the pin result — so a driver can assert the phone-derived SAS equals
/// this side's SAS and that BOTH sides pinned.
///
/// This is the analogue of the macOS app's real-listener path with NO GUI and NO Bonjour
/// advertisement (the Android emulator reaches it over `adb reverse tcp:PORT`, not mDNS — so no
/// macOS Local-Network TCC prompt is needed). It lives in the TEST target, gated on
/// `COMPOTE_LISTEN_PORT`, so it is inert under a normal `swift test` and ships in NO release app.
///
/// Env:
///   COMPOTE_LISTEN_PORT      (required) fixed TCP port to bind — must match the driver's adb reverse.
///   COMPOTE_LISTEN_DEVICE_ID (optional) stable device id, default "mac-harness".
///   COMPOTE_LISTEN_IDENTITY  (optional) path to persist the identity JSON (stable cert across runs).
///   COMPOTE_LISTEN_TRUST     (optional) directory for the persistent FileTrustStore.
///   COMPOTE_LISTEN_TIMEOUT   (optional) seconds to wait for a completed pair (default 180).
final class RealListenerHarnessTests: XCTestCase {

    /// Persisted identity material (base64 in JSON) — the headless twin of the app's `IdentityStore`.
    private struct IdentityRecord: Codable {
        let deviceID: String
        let keyRaw: Data
        let certDER: Data
    }

    /// Loads a persisted identity (byte-identical cert across launches) or mints + persists one.
    private func loadOrCreateIdentity(deviceID: String, path: String?) throws -> DeviceIdentity {
        if let path, let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let rec = try? JSONDecoder().decode(IdentityRecord.self, from: data),
           let restored = try? DeviceIdentity.restore(deviceID: rec.deviceID,
                                                       privateKeyRaw: rec.keyRaw,
                                                       certificateDER: rec.certDER) {
            return restored
        }
        let fresh = try DeviceIdentity.generate(deviceID: deviceID)
        if let path {
            let rec = IdentityRecord(deviceID: fresh.deviceID,
                                     keyRaw: fresh.privateKeyRaw,
                                     certDER: Data(fresh.certificateDER))
            try? JSONEncoder().encode(rec).write(to: URL(fileURLWithPath: path))
        }
        return fresh
    }

    private func log(_ line: String) {
        setvbuf(stdout, nil, _IONBF, 0)   // unbuffered so the driver can watch progress live
        print("COMPOTE_LISTEN \(line)")
        fflush(stdout)
        // swift-test buffers the child's stdout in its pipe, so also append to a file the driver
        // can tail live (unbuffered): the per-connection diagnostics must be observable in real time.
        if let path = ProcessInfo.processInfo.environment["COMPOTE_LISTEN_LOG"] {
            let msg = Data("COMPOTE_LISTEN \(line)\n".utf8)
            if let fh = FileHandle(forWritingAtPath: path) {
                fh.seekToEndOfFile(); fh.write(msg); try? fh.close()
            } else {
                try? msg.write(to: URL(fileURLWithPath: path))
            }
        }
    }

    func testHeadlessResponderListener() throws {
        let env = ProcessInfo.processInfo.environment
        guard let portStr = env["COMPOTE_LISTEN_PORT"], let port = UInt16(portStr) else {
            throw XCTSkip("COMPOTE_LISTEN_PORT not set; the headless real listener only runs under the driver")
        }
        let deviceID = env["COMPOTE_LISTEN_DEVICE_ID"] ?? "mac-harness"
        let timeout = TimeInterval(env["COMPOTE_LISTEN_TIMEOUT"].flatMap { Double($0) } ?? 180)

        let device = try loadOrCreateIdentity(deviceID: deviceID, path: env["COMPOTE_LISTEN_IDENTITY"])
        let trustDir = URL(fileURLWithPath: env["COMPOTE_LISTEN_TRUST"]
            ?? NSTemporaryDirectory() + "compote-listen-trust", isDirectory: true)
        let store = try FileTrustStore(directory: trustDir)

        let identity = interopIdentity(deviceID: deviceID, incoming: ["compote.ping"], outgoing: ["compote.ping"])
        let fingerprint = QrToken.fingerprint(Data(device.certificateDER))

        // Shipping responder config: a live QR-token registry. If the driver provides a token
        // (base64url, as it would embed in a QR's `tk`), register it so a token-bearing dial can
        // exercise the QR auto-pin path; otherwise only the SAS (add-by-address) path is reachable.
        let tokenRegistry = QrTokenRegistry()
        if let tkB64 = env["COMPOTE_LISTEN_QR_TOKEN"],
           let tk = Data(base64Encoded: tkB64.replacingOccurrences(of: "-", with: "+")
                                            .replacingOccurrences(of: "_", with: "/")
                                            .padding(toLength: ((tkB64.count + 3) / 4) * 4,
                                                     withPad: "=", startingAt: 0)) {
            tokenRegistry.register(tk, expiresAt: Date().addingTimeInterval(600))
            log("qrTokenRegistered=yes")
        }

        log("deviceId=\(deviceID)")
        log("fingerprint=\(fingerprint)")
        log("trustDir=\(trustDir.path)")

        // Coordination box: the listener callbacks run on background queues; the test thread blocks
        // on `done` until a pair completes (or times out).
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var handling = false
            var sas: String?
            var result: PairingResult?
            var pinnedPeer = false
            var peerID: String?
            var failure: String?
        }
        let box = Box()
        let done = DispatchSemaphore(value: 0)

        // Keep listening across junk/partial connections (port probes, cancelled dials) — only a
        // genuinely completed pairing exchange signals `done`. A per-connection error just frees the
        // "one pair at a time" slot and logs, so the harness survives retries until a real pair lands.
        let handleInbound: @Sendable (NWConnection) -> Void = { conn in
            box.lock.lock()
            if box.handling { box.lock.unlock(); conn.cancel(); return }  // one pair at a time
            box.handling = true
            box.lock.unlock()

            func release() { box.lock.lock(); box.handling = false; box.lock.unlock() }
            self.log("inbound-accepted (awaiting mutual-TLS handshake)")

            DispatchQueue.global().async {
                do {
                    try interopStartAndAwaitReady(conn, timeout: 30)
                    self.log("inbound-tls-ready")
                    guard let leaf = interopPresentedLeafDER(conn) else {
                        self.log("inbound-dropped reason=peer-cert-unavailable"); conn.cancel(); release(); return
                    }
                    let est = try Connection.establishOrPair(
                        transport: BlockingNWFrameTransport(connection: conn),
                        localDevice: device,
                        localIdentity: identity,
                        presentedLeafDER: leaf,
                        trustStore: store,
                        isInitiator: false,
                        // The EXACT shipping responder config (RealPairingSession): a token-bearing
                        // (QR-scan) dial auto-pins against a registered token; a no-token
                        // (add-by-address) dial takes the SAS path.
                        tokenPolicy: tokenRegistry,
                        allowSasFallback: true)
                    switch est {
                    case .ready:
                        // Already pinned (a reconnect) — no SAS shown; report it plainly.
                        box.result = .pinned
                        box.pinnedPeer = true
                        done.signal()
                    case .needsPairing(let peer, _, let pending):
                        box.peerID = peer.deviceID
                        if let already = pending.result {
                            // QR auto-pin path (token validated) — no SAS compare; already resolved.
                            self.log("qrAutoPin result=\(already)")
                            box.result = already
                            box.pinnedPeer = (store.pinned(deviceID: peer.deviceID) == leaf)
                            done.signal()
                            return
                        }
                        // SAS path: the responder's SAS is derived only AFTER the initiator
                        // reveals+confirms (commit-then-reveal). Log it, then confirm (accept) → pin.
                        guard let sas = pending.sasCode else {
                            self.log("inbound-dropped reason=no-sas"); conn.cancel(); release(); return
                        }
                        box.sas = sas
                        self.log("sas=\(sas)")
                        let result = pending.confirm()
                        box.result = result
                        box.pinnedPeer = (store.pinned(deviceID: peer.deviceID) == leaf)
                        done.signal()
                    }
                } catch {
                    // A junk/partial/cancelled connection: log, free the slot, keep listening.
                    self.log("inbound-dropped reason=\(String(describing: error))")
                    conn.cancel()
                    release()
                }
            }
        }

        let listener = try TlsEndpoint.listen(
            identity: device,
            trustStore: store,
            expectedDeviceID: nil,
            on: port,
            service: nil,                 // NO Bonjour: reached via adb reverse, so no TCC prompt.
            ready: { [self] bound in log("listening on 127.0.0.1:\(bound) (mutual TLS, SAS responder)") },
            onConnection: handleInbound)

        defer { listener.cancel() }

        if done.wait(timeout: .now() + timeout) == .timedOut {
            log("RESULT=FAIL reason=timeout-no-pair-within-\(Int(timeout))s")
            return XCTFail("no completed pair within \(Int(timeout))s")
        }

        if let failure = box.failure {
            log("RESULT=FAIL reason=\(failure)")
            return XCTFail("responder failed: \(failure)")
        }

        let sas = box.sas ?? "nil"
        let pinned = box.result == .pinned && box.pinnedPeer
        log("sas=\(sas)")
        log("peerId=\(box.peerID ?? "nil")")
        log("result=\(String(describing: box.result ?? .protocolError))")
        log("pinnedPeer=\(box.pinnedPeer ? "yes" : "no")")
        log("RESULT=\(pinned ? "PASS" : "FAIL")")
        XCTAssertTrue(pinned, "responder did not reach PINNED with the peer's cert stored")
    }
}
