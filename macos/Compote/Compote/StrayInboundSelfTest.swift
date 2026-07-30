#if DEBUG
import Foundation
import Network
import AppKit
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--stray-inbound-selftest`) proof that a stray/unknown inbound cannot park the
/// listener's "one pairing at a time" slot forever and block a legitimate pinned reconnect (review
/// follow-up #3). Over the REAL production network path (`ListenerService` + `NWListener` + mutual
/// TLS), it:
///   1. lets an UNKNOWN peer complete TLS and then stall the handshake (sends no establish request),
///      so the responder session parks holding `pairingInFlight`;
///   2. relies ONLY on the Mac-side accept watchdog (`acceptTimeout`) to tear that stray down and free
///      the slot — no external nudge;
///   3. then dials the PINNED peer (pre-pinned both ways) and asserts its re-dial is accepted and
///      takes the `.ready` reconnect path.
///
/// The second inbound arriving at all is the proof the slot was freed: had the stray remained parked,
/// `ListenerService.acceptReady` would have `cancel()`ed the pinned dial and no second session would
/// appear. Compiled out of Release; never runs in a normal launch.
enum StrayInboundSelfTest {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var v: T?
        init(_ initial: T? = nil) { v = initial }
        var value: T? {
            get { lock.lock(); defer { lock.unlock() }; return v }
            set { lock.lock(); v = newValue; lock.unlock() }
        }
    }

    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--stray-inbound-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    private static func awaitValue<T>(_ box: Box<T>, timeout: TimeInterval) async -> T? {
        let steps = max(1, Int(timeout / 0.05))
        for _ in 0..<steps {
            if let v = box.value { return v }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return box.value
    }

    @MainActor private static func perform() async {
        await reconnectStrayBounded()
        await onboardingNotBounded()
        NSLog("COMPOTE_STRAY_SELFTEST=DONE")
    }

    // MARK: - A) Reconnect/steady-state: a parked stray IS bounded, then a pinned re-dial reconnects.

    @MainActor private static func reconnectStrayBounded() async {
        let macDevice = (try? DeviceIdentity.generate(deviceID: "mac-stray"))!
        let pinnedDevice = (try? DeviceIdentity.generate(deviceID: "phone-pinned"))!
        let strayDevice = (try? DeviceIdentity.generate(deviceID: "phone-stray"))!
        let macStore = InMemoryTrustStore()
        let pinnedStore = InMemoryTrustStore()
        let strayStore = InMemoryTrustStore()

        // Pre-pin the legitimate peer BOTH ways so its re-dial takes the `.ready` reconnect path
        // (never a re-pair/TOFU) — the invariant the plan guards.
        try? macStore.pin(deviceID: pinnedDevice.deviceID, certificateDER: pinnedDevice.certificateDER)
        try? pinnedStore.pin(deviceID: macDevice.deviceID, certificateDER: macDevice.certificateDER)

        let service = ListenerService(device: macDevice, identity: identity("mac-stray"), trustStore: macStore)
        service.acceptTimeout = 2                 // short bound so the parked stray self-clears fast.
        service.shouldBoundAccept = { true }      // reconnect/steady-state context ⇒ bound the accept.

        let portBox = Box<UInt16>()
        let inboundCount = Box<Int>(0)
        let secondSession = Box<RealPairingSession>()
        let strayEnded = Box<Bool>()

        service.onAdvertising = { _, port in if portBox.value == nil { portBox.value = port } }
        service.onInboundSession = { session in
            let n = (inboundCount.value ?? 0) + 1
            inboundCount.value = n
            if n == 1 {
                // Stray: run it so it genuinely parks in the responder read; the watchdog must tear it
                // down (which cancels the socket → run() throws → we record the stray ended).
                Task.detached {
                    do { _ = try await session.run() } catch { strayEnded.value = true }
                }
            } else {
                secondSession.value = session
            }
        }
        service.start()

        guard let port = await awaitValue(portBox, timeout: 10) else {
            NSLog("COMPOTE_STRAY_SELFTEST=FAIL reason=listener-never-advertised"); return
        }

        // (1) Stray: complete TLS, then stay silent so the responder handshake parks.
        let stray = TlsEndpoint.connect(identity: strayDevice, trustStore: strayStore,
                                        expectedDeviceID: nil, host: "127.0.0.1", port: port)
        let strayReady = Box<Bool>()
        stray.stateUpdateHandler = { st in
            switch st {
            case .ready: strayReady.value = true
            case .failed, .cancelled: if strayReady.value == nil { strayReady.value = false }
            default: break
            }
        }
        stray.start(queue: DispatchQueue(label: "compote.stray.client"))
        guard await awaitValue(strayReady, timeout: 10) == true else {
            NSLog("COMPOTE_STRAY_SELFTEST=FAIL reason=stray-tls-not-ready"); return
        }
        _ = await awaitValue(inboundCount, timeout: 5)   // stray accepted → slot held.
        check("stray.accepted", (inboundCount.value ?? 0) >= 1)

        // (2) Wait past the accept timeout so the watchdog frees the slot (no external nudge).
        try? await Task.sleep(for: .seconds(Double(service.acceptTimeout) + 1.5))
        check("stray.bounded", strayEnded.value == true)   // stray was force-torn-down, not parked.

        // (3) Pinned peer re-dials — must be accepted (slot freed) and reconnect via `.ready`.
        let pinned = TlsEndpoint.connect(identity: pinnedDevice, trustStore: pinnedStore,
                                         expectedDeviceID: nil, host: "127.0.0.1", port: port)
        let pinnedReady = Box<Bool>()
        pinned.stateUpdateHandler = { st in
            switch st {
            case .ready: pinnedReady.value = true
            case .failed, .cancelled: if pinnedReady.value == nil { pinnedReady.value = false }
            default: break
            }
        }
        pinned.start(queue: DispatchQueue(label: "compote.pinned.client"))
        guard await awaitValue(pinnedReady, timeout: 10) == true else {
            NSLog("COMPOTE_STRAY_SELFTEST=FAIL reason=pinned-tls-not-ready"); return
        }
        guard let macLeaf = ListenerService.presentedLeafDER(pinned) else {
            NSLog("COMPOTE_STRAY_SELFTEST=FAIL reason=peer-cert-unavailable"); return
        }

        // Initiator side of the reconnect (runs concurrently with the responder).
        let initReady = Box<Bool>()
        DispatchQueue.global().async {
            let est = try? Connection.establishOrPair(
                transport: BlockingNWFrameTransport(connection: pinned),
                localDevice: pinnedDevice, localIdentity: identity("phone-pinned"),
                presentedLeafDER: macLeaf, trustStore: pinnedStore, isInitiator: true)
            if case .ready = est { initReady.value = true } else { initReady.value = false }
        }

        // The pinned dial must have produced a SECOND inbound session (slot was freed).
        guard let session = await awaitValue(secondSession, timeout: 10) else {
            NSLog("COMPOTE_STRAY_SELFTEST=FAIL reason=pinned-reconnect-blocked (slot never freed)")
            return
        }
        check("pinned.accepted", true)   // second session arrived ⇒ stray did not block the reconnect.

        // Responder side: the pinned re-dial takes `.ready` (no re-pair), immediately.
        var respReady = false
        do {
            let est = try await session.run()
            if case .ready = est { respReady = true }
        } catch {
            NSLog("COMPOTE_STRAY_SELFTEST responder threw: %@", String(describing: error))
        }
        check("pinned.ready-responder", respReady)
        check("pinned.ready-initiator", await awaitValue(initReady, timeout: 10) == true)

        session.teardown(); stray.cancel(); pinned.cancel(); service.stop()
    }

    // MARK: - B) First-time onboarding pairing: a parked confirm is NOT cut by the accept watchdog.

    /// The regression the architect flagged: a first-time SAS pair parks in `.awaitingLocalConfirm`
    /// while the human compares digits (up to the protocol's 120 s `PAIRING_TIMEOUT`). With the
    /// onboarding context (`shouldBoundAccept == false`) the accept watchdog must NOT arm, so the
    /// responder is still parked — not torn down — well past `acceptTimeout`. (A full >30 s live pair
    /// isn't scripted here; proving the watchdog never fires in this context is the load-bearing fact.)
    @MainActor private static func onboardingNotBounded() async {
        let macDevice = (try? DeviceIdentity.generate(deviceID: "mac-onb"))!
        let peerDevice = (try? DeviceIdentity.generate(deviceID: "phone-onb"))!
        let macStore = InMemoryTrustStore()
        let peerStore = InMemoryTrustStore()
        let service = ListenerService(device: macDevice, identity: identity("mac-onb"), trustStore: macStore)
        service.acceptTimeout = 2                  // would fire fast IF armed…
        service.shouldBoundAccept = { false }      // …but onboarding context must NOT arm it.

        let portBox = Box<UInt16>()
        let ended = Box<Bool>()
        service.onAdvertising = { _, port in if portBox.value == nil { portBox.value = port } }
        service.onInboundSession = { session in
            // Park the responder on the (silent) initiator, exactly like a human-confirm wait.
            Task.detached { do { _ = try await session.run() } catch { ended.value = true } }
        }
        service.start()
        guard let port = await awaitValue(portBox, timeout: 10) else {
            NSLog("COMPOTE_STRAY_SELFTEST=FAIL reason=onb-listener-never-advertised"); return
        }

        let client = TlsEndpoint.connect(identity: peerDevice, trustStore: peerStore,
                                         expectedDeviceID: nil, host: "127.0.0.1", port: port)
        let ready = Box<Bool>()
        client.stateUpdateHandler = { st in
            switch st {
            case .ready: ready.value = true
            case .failed, .cancelled: if ready.value == nil { ready.value = false }
            default: break
            }
        }
        client.start(queue: DispatchQueue(label: "compote.onb.client"))
        guard await awaitValue(ready, timeout: 10) == true else {
            NSLog("COMPOTE_STRAY_SELFTEST=FAIL reason=onb-tls-not-ready"); return
        }

        // Well past acceptTimeout: the responder must STILL be parked (watchdog never armed).
        try? await Task.sleep(for: .seconds(Double(service.acceptTimeout) + 1.5))
        check("onboarding.not-bounded", ended.value != true)

        service.stop(); client.cancel()   // stop() tears the parked session down cleanly (no leak).
    }

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_STRAY_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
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
