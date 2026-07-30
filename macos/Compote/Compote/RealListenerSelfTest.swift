#if DEBUG
import Foundation
import Network
import AppKit
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--real-listener-selftest`) end-to-end proof of the PRODUCTION network path:
/// a real `ListenerService` (real `NWListener` + `_compote._tcp` advertisement + TLS `SecIdentity`)
/// accepts a real inbound `NWConnection` and drives `RealPairingSession` as the responder, while a
/// real initiator (TLS client) dials `127.0.0.1:<bound port>` and runs `establishOrPair` as the
/// initiator. Asserts BOTH sides derive the identical SAS and reach PINNED over the real socket —
/// the same code path a real phone exercises, with no phone. Holds the advertisement open briefly
/// so `dns-sd -B _compote._tcp` can observe it. Compiled out of Release.
enum RealListenerSelfTest {
    private final class Box<T>: @unchecked Sendable { var value: T? }

    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--real-listener-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    /// Awaits `box.value` becoming non-nil, up to `timeout` seconds (async-safe polling).
    private static func awaitValue<T>(_ box: Box<T>, timeout: TimeInterval) async -> T? {
        let steps = Int(timeout / 0.05)
        for _ in 0..<steps {
            if let v = box.value { return v }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return box.value
    }

    @MainActor private static func perform() async {
        let macDevice = (try? DeviceIdentity.generate(deviceID: "mac-selftest"))!
        let phoneDevice = (try? DeviceIdentity.generate(deviceID: "phone-selftest"))!
        let macStore = InMemoryTrustStore(), phoneStore = InMemoryTrustStore()
        let service = ListenerService(device: macDevice, identity: identity("mac-selftest"),
                                      trustStore: macStore)

        let portBox = Box<UInt16>()
        let sessionBox = Box<RealPairingSession>()
        service.onAdvertising = { _, port in if portBox.value == nil { portBox.value = port } }
        service.onInboundSession = { session in if sessionBox.value == nil { sessionBox.value = session } }
        service.start()

        guard let port = await awaitValue(portBox, timeout: 10) else {
            NSLog("COMPOTE_REAL_SELFTEST=FAIL reason=listener-never-advertised"); return
        }
        NSLog("COMPOTE_REAL_SELFTEST advertising on 127.0.0.1:%d (service=_compote._tcp)", Int(port))

        // Initiator (fake phone = TLS client) dials the real listener.
        let client = TlsEndpoint.connect(identity: phoneDevice, trustStore: phoneStore,
                                         expectedDeviceID: nil, host: "127.0.0.1", port: port)
        let clientReady = Box<Bool>()
        client.stateUpdateHandler = { st in
            switch st {
            case .ready: clientReady.value = true
            case .failed, .cancelled: clientReady.value = false
            default: break
            }
        }
        client.start(queue: DispatchQueue(label: "compote.realselftest.client"))
        guard await awaitValue(clientReady, timeout: 10) == true else {
            NSLog("COMPOTE_REAL_SELFTEST=FAIL reason=client-tls-not-ready"); return
        }

        // The responder session is handed to us by the REAL ListenerService accept path.
        guard let session = await awaitValue(sessionBox, timeout: 10) else {
            NSLog("COMPOTE_REAL_SELFTEST=FAIL reason=no-inbound-session"); return
        }
        guard let macLeafAsPhoneSeesIt = ListenerService.presentedLeafDER(client) else {
            NSLog("COMPOTE_REAL_SELFTEST=FAIL reason=peer-cert-unavailable"); return
        }

        // Initiator (confirms FIRST) on a background thread.
        let initBox = Box<(String?, PairingResult)>()
        DispatchQueue.global().async {
            let est = try? Connection.establishOrPair(
                transport: BlockingNWFrameTransport(connection: client),
                localDevice: phoneDevice, localIdentity: identity("phone-selftest"),
                presentedLeafDER: macLeafAsPhoneSeesIt, trustStore: phoneStore, isInitiator: true)
            guard case .needsPairing(_, _, let pending)? = est else {
                initBox.value = (nil, .protocolError); return
            }
            initBox.value = (pending.sasCode, pending.confirm())
        }

        // Responder (the REAL RealPairingSession, confirms SECOND).
        let respBox = Box<(String?, PairingResult)>()
        do {
            let est = try await session.run()
            guard case .needsPairing(_, _, let pending) = est, let sas = pending.sasCode else {
                NSLog("COMPOTE_REAL_SELFTEST=FAIL reason=responder-no-sas"); return
            }
            let result = await Task.detached { pending.confirm() }.value
            respBox.value = (sas, result)
        } catch {
            NSLog("COMPOTE_REAL_SELFTEST=FAIL reason=responder-threw=%@", String(describing: error)); return
        }

        _ = await awaitValue(initBox, timeout: 15)
        let (respSas, respResult) = respBox.value ?? (nil, .protocolError)
        let (initSas, initResult) = initBox.value ?? (nil, .protocolError)

        let match = respSas != nil && respSas == initSas
        let pinned = respResult == .pinned && initResult == .pinned
        let storePinned = macStore.pinned(deviceID: "phone-selftest") == phoneDevice.certificateDER
            && phoneStore.pinned(deviceID: "mac-selftest") == macDevice.certificateDER
        NSLog("COMPOTE_REAL_SELFTEST=%@ sasMac=%@ sasPhone=%@ macResult=%@ phoneResult=%@ pinnedBoth=%@",
              (match && pinned && storePinned) ? "PASS" : "FAIL",
              respSas ?? "nil", initSas ?? "nil",
              "\(respResult)", "\(initResult)", storePinned ? "yes" : "no")

        session.teardown(); client.cancel()

        // Keep advertising a moment so a concurrent `dns-sd -B _compote._tcp` can observe the service.
        NSLog("COMPOTE_REAL_SELFTEST holding advertisement 6s for dns-sd…")
        try? await Task.sleep(for: .seconds(6))
        service.stop()
        NSLog("COMPOTE_REAL_SELFTEST=DONE")
    }

    private static func identity(_ deviceID: String) -> CompoteIdentity {
        var id = CompoteIdentity()
        id.deviceID = deviceID
        id.deviceType = .desktop
        id.protocolVersion = 1
        id.incomingCapabilities = ["compote.ping"]
        id.outgoingCapabilities = ["compote.ping"]
        return id
    }
}
#endif
