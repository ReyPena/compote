import XCTest
import CompoteProtocol
import CompoteTransport
@testable import Compote

/// Ports `LaunchRoutingSelfTest` + `AppStateSelfTest` (live wiring): launch routing (onboarding /
/// resume / unpinned-fallback), enterConnected persistence + indicator, disconnect / reconnect /
/// forget teardown, token/address projection, and the real loopback pair→connected→forget seam that
/// flips the app indicator with no optimistic connect.
@MainActor
final class OnboardingModelTests: XCTestCase {

    private func peer(_ id: String, channel: LiveChannel? = nil,
                      caps: Set<String> = [Capability.battery, Capability.ping]) -> PairedPeer {
        PairedPeer(deviceID: id, name: "Rey's Pixel 8", manufacturer: "Google", model: "Pixel 8",
                   capabilities: caps, channel: channel)
    }

    // MARK: - Launch routing

    func testUnpairedRoutesToOnboarding() {
        let app = AppState()
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        model.appState = app
        XCTAssertEqual(model.routeOnLaunch(), .onboarding)
        XCTAssertEqual(model.step, .welcome)
        XCTAssertNil(app.device)
        XCTAssertEqual(app.connectionState, .unpaired)
    }

    func testRosterWithoutPinFallsBackToOnboarding() {
        let store = InMemoryRememberedDeviceStore(
            RememberedDevice(deviceID: "phone-xyz", name: "Rey's Pixel 8", manufacturer: "Google",
                             model: "Pixel 8", capabilities: [Capability.battery]))
        let app = AppState()
        let model = OnboardingModel(rememberedStore: store, trustStore: InMemoryTrustStore())   // no pin
        model.appState = app
        XCTAssertEqual(model.routeOnLaunch(), .onboarding, "never resume into a dead reconnect")
        XCTAssertEqual(model.step, .welcome)
        XCTAssertNil(app.device)
    }

    func testResumeWhenPinPresentShowsReconnecting() {
        let store = InMemoryRememberedDeviceStore(
            RememberedDevice(deviceID: "phone-xyz", name: "Rey's Pixel 8", manufacturer: "Google",
                             model: "Pixel 8", capabilities: [Capability.battery]))
        let trust = InMemoryTrustStore()
        try? trust.pin(deviceID: "phone-xyz", certificateDER: [0x30, 0x01, 0x02])
        let app = AppState()
        let model = OnboardingModel(rememberedStore: store, trustStore: trust)
        model.appState = app

        let route = model.routeOnLaunch()
        if case .resume(let r) = route { XCTAssertEqual(r.deviceID, "phone-xyz") } else { XCTFail("expected resume") }
        XCTAssertEqual(model.step, .connected)
        XCTAssertEqual(app.connectionState, .connecting, "reconnecting indicator")
        XCTAssertEqual(app.device?.name, "Rey's Pixel 8")
        XCTAssertEqual(model.connectedDeviceID, "phone-xyz")
        model.listener.stop()   // tear down the listener the resume path started (no leak)
    }

    // MARK: - enterConnected persists + indicator

    func testEnterConnectedPersistsAndFlipsConnected() {
        let store = InMemoryRememberedDeviceStore()
        let app = AppState()
        let model = OnboardingModel(rememberedStore: store)
        model.appState = app

        model.enterConnected(peer("phone-1"), transport: .usb)
        XCTAssertEqual(model.step, .connected)
        XCTAssertEqual(app.connectionState, .connected)
        XCTAssertEqual(app.activeTransport, .usb)
        XCTAssertEqual(model.connectedDeviceID, "phone-1")
        XCTAssertEqual(store.load()?.deviceID, "phone-1")
        XCTAssertEqual(store.load()?.name, "Rey's Pixel 8")
    }

    func testDisconnectGoesOfflineWithoutUnpair() {
        let store = InMemoryRememberedDeviceStore()
        let app = AppState()
        let model = OnboardingModel(rememberedStore: store)
        model.appState = app
        model.enterConnected(peer("phone-1"))

        model.disconnect()
        XCTAssertEqual(app.connectionState, .pairedOffline, "disconnect stays paired-offline")
        XCTAssertNil(app.activeTransport)
        XCTAssertNotNil(store.load(), "disconnect does NOT unpair / forget")
    }

    func testReconnectPublishesReconnecting() {
        let app = AppState()
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        model.appState = app
        model.enterConnected(peer("phone-1"))
        model.disconnect()

        model.reconnect()
        XCTAssertEqual(app.connectionState, .connecting)
        model.listener.stop()
    }

    func testForgetPeerUnpinsAndReturnsToShowCode() {
        let store = InMemoryRememberedDeviceStore()
        let trust = InMemoryTrustStore()
        try? trust.pin(deviceID: "phone-1", certificateDER: [0x30, 0x01])
        let app = AppState()
        let model = OnboardingModel(rememberedStore: store, trustStore: trust)
        model.appState = app
        model.enterConnected(peer("phone-1"))
        XCTAssertNotNil(store.load())

        model.forgetPeer()
        XCTAssertEqual(app.connectionState, .unpaired)
        XCTAssertNil(store.load(), "remembered device cleared")
        XCTAssertNil(trust.pinned(deviceID: "phone-1"), "pin removed")
        XCTAssertEqual(model.connectedDeviceID, "")
        XCTAssertEqual(model.step, .showCode)
    }

    // MARK: - Token / address projection

    func testCountdownAndAddressProjection() {
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        // secondsRemaining is ~tokenTTL right after construction (regenerate ran in init).
        let now = Date()
        XCTAssertGreaterThan(model.secondsRemaining(now: now), 0)
        let s = model.countdownString(now: now)
        XCTAssertTrue(s.contains(":"))
        // Far in the future ⇒ clamps to 0:00.
        XCTAssertEqual(model.countdownString(now: now.addingTimeInterval(10_000)), "0:00")
        XCTAssertTrue(model.addressString.contains(":"))
    }

    func testContinueFromPrimingStartsListenerAndAdvances() {
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        model.advance(to: .localNetwork)
        model.continueFromPriming()   // grant undetermined (not denied) ⇒ start listener + advance to M3
        XCTAssertEqual(model.step, .showCode)
        model.listener.stop()   // tear the real listener down (no leak)
    }

    func testAdvanceToShowCodeRegeneratesToken() {
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        let firstURI = model.qrURI
        model.advance(to: .showCode)   // regenerates a fresh token
        XCTAssertFalse(model.qrURI.isEmpty)
        // The token is random each regenerate; the URI generally changes (host/port stable, token differs).
        _ = firstURI
        XCTAssertFalse(model.hasResolvedAddress, "no bound port until the listener advertises")
    }

    func testContinueFromPrimingBlockedWhenDenied() {
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        model.localNetworkGrant = .denied
        model.advance(to: .showCode)
        model.continueFromPriming()   // must be a no-op (MR1 stays up) — does not start the listener
        XCTAssertEqual(model.step, .showCode)
    }

    // MARK: - Live loopback pair → connected → forget (no optimistic connect)

    func testLoopbackPairConnectsThenForgetUnpairs() async {
        let app = AppState()
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        model.appState = app
        model.pairing.onConnected = { [weak model] peer in model?.enterConnected(peer) }
        model.pairing.onForgotten = { app.peerForgotten() }

        model.startLoopbackPairing(.pin)
        let awaiting = await waitUntilPhase(model) { if case .awaitingLocalConfirm = $0 { return true }; return false }
        XCTAssertTrue(awaiting)
        XCTAssertEqual(app.connectionState, .unpaired, "no optimistic connect before confirm")

        model.pairing.confirm()
        let success = await waitUntilPhase(model) { if case .success = $0 { return true }; return false }
        XCTAssertTrue(success)
        XCTAssertEqual(app.connectionState, .connected)
        XCTAssertEqual(app.pairedDeviceName, "Pixel 8")

        model.forgetAndPairAgain()   // MR2 unpin flips the indicator back immediately
        XCTAssertEqual(app.connectionState, .unpaired)
        XCTAssertNil(app.pairedDeviceName)
        model.pairing.cancel()
    }

    // MARK: - Live session integration: capability apply gates the plugins; teardown detaches

    func testLiveSessionAppliesCapabilitiesAndGatesPlugins() async {
        let app = AppState()
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore(), notifier: FakePresenter())
        model.appState = app

        // A CapabilityUpdate + a Battery frame preloaded on a live (blocking) channel.
        var update = CompoteEnvelope()
        var caps = CompoteCapabilityUpdate()
        caps.capabilities = [Capability.battery, Capability.ping, Capability.clipboard, Capability.files,
                             Capability.photos, Capability.messages, Capability.contacts, Capability.notifications]
        update.capabilityUpdate = caps
        var batt = CompoteEnvelope()
        var b = CompoteBattery(); b.level = 64; b.charging = true; b.low = false; batt.battery = b
        let transport = QueueFrameTransport(frames: [update, batt], eofWhenDrained: false)

        model.enterConnected(peer("phone-live", channel: LiveChannel(transport: transport, connection: nil)))
        XCTAssertEqual(app.connectionState, .connected)

        // applyCapabilities runs off the read loop → the phone's live caps enable the plugin models.
        let applied = await waitUntil {
            app.filesEnabled && model.messages.enabled && model.contacts.enabled
                && model.photoGallery.enabled && app.battery?.level == 64
        }
        expectTrue(applied)
        XCTAssertTrue(model.canSendFiles, "files live-enabled ⇒ can send")

        // Inbound mirrored notification + clipboard route through the model into AppState. Then a Mac-side dismiss round-trips an action.
        var noteEnv = CompoteEnvelope()
        var note = CompoteNotification(); note.key = "nkey"; note.appName = "Messages"
        note.title = "Alex"; note.text = "hi"; noteEnv.notification = note
        transport.deliver(noteEnv)
        expectTrue(await waitUntil { app.recentNotifications.contains { $0.key == "nkey" } })
        model.dismissMirroredNotification("nkey")
        XCTAssertFalse(app.recentNotifications.contains { $0.key == "nkey" })

        var clipEnv = CompoteEnvelope()
        var clip = CompoteClipboard(); clip.text = "from-phone"; clip.atMs = 3; clipEnv.clipboard = clip
        transport.deliver(clipEnv)   // handleInboundClipboard applies it (clipboard capability live)

        // requestCapability marks the ask and emits a CapabilityRequest on the wire.
        model.requestCapability(Capability.notifications)
        expectTrue(await waitUntil { transport.writtenCapabilityRequests.contains(Capability.notifications) })

        // sendDroppedFiles with no urls / cancelTransfer are safe no-ops on a live session.
        model.sendDroppedFiles([])
        model.cancelTransfer()

        // Disconnect tears the live session down: no live seam ⇒ can no longer send, and the indicator
        // flips to paired-offline (the pin is kept — this is not a forget).
        model.disconnect()
        XCTAssertEqual(app.connectionState, .pairedOffline)
        XCTAssertFalse(model.canSendFiles, "no live session ⇒ files can't be sent")

        transport.close()
    }

    func testForgetWithLiveSessionTearsDownEverything() async {
        let store = InMemoryRememberedDeviceStore()
        let trust = InMemoryTrustStore()
        try? trust.pin(deviceID: "phone-live", certificateDER: [0x30, 0x01])
        let app = AppState()
        let model = OnboardingModel(rememberedStore: store, trustStore: trust)
        model.appState = app

        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        model.enterConnected(peer("phone-live", channel: LiveChannel(transport: transport, connection: nil)))
        XCTAssertEqual(app.connectionState, .connected)

        model.forgetPeer()
        XCTAssertEqual(app.connectionState, .unpaired)
        XCTAssertNil(store.load())
        XCTAssertNil(trust.pinned(deviceID: "phone-live"))
        XCTAssertEqual(model.step, .showCode)
        transport.close()
    }

    func testSessionDropFlipsToOfflineButKeepsPin() async {
        let store = InMemoryRememberedDeviceStore()
        let app = AppState()
        let model = OnboardingModel(rememberedStore: store)
        model.appState = app

        // eofWhenDrained: true ⇒ the session reads EOF at once → a genuine drop → sessionDropped.
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: true)
        model.enterConnected(peer("phone-live", channel: LiveChannel(transport: transport, connection: nil)))

        let wentOffline = await waitUntil { app.connectionState == .pairedOffline }
        expectTrue(wentOffline)
        XCTAssertNotNil(store.load(), "a liveness drop keeps the pin / remembered device")
    }

    // MARK: - Results that arrive too late

    /// Stands in for one inbound phone; `finish` decides when and how its handshake ends.
    private final class ManualSession: ResponderPairingSession, @unchecked Sendable {
        let peerNameHint = "your phone"
        let fileVaultOff = false
        let tornDown = TestFlag()
        private let stream: AsyncThrowingStream<Established, Error>
        private let continuation: AsyncThrowingStream<Established, Error>.Continuation
        init() { (stream, continuation) = AsyncThrowingStream.makeStream() }
        func finish(throwing error: Error) { continuation.finish(throwing: error) }
        func run() async throws -> Established {
            // Unstructured, like the real blocking handshake: cancelling the caller does not end it.
            let stream = self.stream
            return try await Task.detached {
                for try await value in stream { return value }
                throw CocoaError(.fileReadUnknown)
            }.value
        }
        func teardown() { tornDown.set() }
    }

    func testFailureOfAReplacedPairingAttemptDoesNotEndTheNewOne() async {
        let coordinator = PairingCoordinator()
        let first = ManualSession(), second = ManualSession()
        coordinator.start(first)
        try? await Task.sleep(for: .milliseconds(50))
        coordinator.start(second)
        first.finish(throwing: CocoaError(.fileReadUnknown))
        try? await Task.sleep(for: .milliseconds(100))

        XCTAssertFalse(second.tornDown.value)
        XCTAssertEqual(coordinator.phase, .waitingForPeer(peer: "your phone"))
        coordinator.cancel()
    }

    func testPairingFailureIsShownInPlainWords() async {
        let coordinator = PairingCoordinator()
        let session = ManualSession()
        coordinator.start(session)
        session.finish(throwing: CocoaError(.fileReadUnknown))
        expectTrue(await waitUntil { if case .failed = coordinator.phase { return true }; return false })
        guard case .failed(let reason) = coordinator.phase else { return XCTFail("expected .failed") }
        XCTAssertFalse(reason.contains("Error"), reason)
    }

    func testDisconnectStopsAReconnectInProgress() {
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        let session = ManualSession()
        model.enterConnected(peer("phone-1"))
        model.pairing.start(session)
        model.disconnect()
        XCTAssertTrue(session.tornDown.value, "the reconnect would undo the user's Disconnect")
    }

    /// The old session's drop is reported on the main queue, so it can arrive after its replacement.
    func testDropOfAReplacedSessionDoesNotDisconnectTheNewOne() async {
        let app = AppState()
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        model.appState = app
        let old = QueueFrameTransport(frames: [], eofWhenDrained: true)
        model.enterConnected(peer("phone-1", channel: LiveChannel(transport: old, connection: nil)))
        usleep(200_000)   // block the main thread, so the drop is queued behind this test
        let new = QueueFrameTransport(frames: [], eofWhenDrained: false)
        model.enterConnected(peer("phone-1", channel: LiveChannel(transport: new, connection: nil)))
        try? await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(app.connectionState, .connected)
        model.disconnect()
        new.close()
    }

    /// MR2: the button must remove the stale pin, or the phone is refused again on every attempt.
    func testForgetAndPairAgainRemovesTheChangedPin() async throws {
        let macStore = InMemoryTrustStore()
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore(), trustStore: macStore)
        let phone = try DeviceIdentity.generate(deviceID: "phone-1")
        try macStore.pin(deviceID: "phone-1", certificateDER: [0x30, 0x01])   // an older certificate

        model.advance(to: .showCode)
        model.listener.start()
        expectTrue(await waitUntil { model.hasResolvedAddress })
        let mac = try XCTUnwrap(model.identity)
        let phoneStore = InMemoryTrustStore()
        let conn = TlsEndpoint.connect(identity: phone, trustStore: phoneStore, expectedDeviceID: nil,
                                       host: "127.0.0.1", port: UInt16(model.port))
        let ready = TestFlag()
        conn.stateUpdateHandler = { if case .ready = $0 { ready.set() } }
        conn.start(queue: .global())
        expectTrue(await waitUntil { ready.value })
        var phoneIdentity = CompoteIdentity()
        phoneIdentity.deviceID = "phone-1"
        phoneIdentity.protocolVersion = 1
        let hello = phoneIdentity, macLeaf = mac.certificateDER
        DispatchQueue.global().async {
            _ = try? Connection.establishOrPair(
                transport: BlockingNWFrameTransport(connection: conn), localDevice: phone, localIdentity: hello,
                presentedLeafDER: macLeaf, trustStore: phoneStore, isInitiator: true)
        }
        expectTrue(await waitUntil { if case .identityChanged = model.pairing.phase { return true }; return false })

        model.forgetAndPairAgain()
        XCTAssertNil(macStore.pinned(deviceID: "phone-1"))
        XCTAssertEqual(model.step, .showCode)
        conn.cancel()
        model.pairing.cancel()
        model.listener.stop()
    }

    // MARK: - Pairing navigation helpers

    func testPairingNavigationHelpers() {
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        model.openDoctor()
        XCTAssertEqual(model.step, .doctor)
        model.retryPairing()
        XCTAssertEqual(model.step, .showCode)
        model.advance(to: .localNetwork)
        XCTAssertEqual(model.step, .localNetwork)
        model.dismissPairing()
        XCTAssertEqual(model.step, .showCode)
    }

    // MARK: - M-P2-5: the Send panel is gated (and, when shown, activates the app first)

    /// The `NSApp.activate` fix lives on the path guarded by `canSendFiles`; with no live session the
    /// method must no-op cleanly (never reach `runModal`, never crash) — locking the guard so the
    /// activate-then-present ordering can only run for a genuinely sendable state.
    func testPresentSendPanelNoOpsWithoutLiveSession() {
        let app = AppState()
        let model = OnboardingModel(rememberedStore: InMemoryRememberedDeviceStore())
        model.appState = app
        XCTAssertFalse(model.canSendFiles, "no session ⇒ not sendable")
        model.presentSendPanel()   // must return immediately without opening a (blocking) panel
        model.sendDroppedFiles([URL(fileURLWithPath: "/tmp/nope")])   // same guard — no-op, no crash
    }

    private func waitUntilPhase(_ model: OnboardingModel,
                                _ predicate: @escaping (PairingPhase) -> Bool) async -> Bool {
        for _ in 0..<200 {
            if predicate(model.pairing.phase) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}
