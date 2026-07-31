import XCTest
@testable import Compote

/// Ports `UsbConnectivitySelfTest`: the pure tether detector, dial-on-appear (pinned only), no-pinned
/// no-dial, prefer-USB when both up (+ no redundant re-dial on USB), unpinned-not-adopted, the
/// disconnect-not-resurrected generation guard, and USB-drop publishing "gone".
@MainActor
final class UsbConnectivityTests: XCTestCase {

    private final class TestState {
        var pinned: String?
        var disconnected = false
        var transport: ConnectionTransport?
        var adopted: PairedPeer?
        var publishedLinks: [UsbLink?] = []
    }

    private final class FakeMonitor: UsbLinkMonitoring {
        var onChange: ((UsbLink?) -> Void)?
        func start() { onChange?(nil) }
        func stop() {}
        func push(_ link: UsbLink?) { onChange?(link) }
    }

    private final class FakeDialer: UsbDialing, @unchecked Sendable {
        private let lock = NSLock()
        private let outcome: UsbDialOutcome
        private var _calls: [(host: String, port: UInt16, peerID: String)] = []
        private var _gated = false
        private var _released = false
        init(outcome: UsbDialOutcome) { self.outcome = outcome }
        var calls: [(host: String, port: UInt16, peerID: String)] { lock.lock(); defer { lock.unlock() }; return _calls }
        var gated: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _gated }
            set { lock.lock(); _gated = newValue; lock.unlock() }
        }
        func release() { lock.lock(); _released = true; lock.unlock() }
        private func record(_ c: (host: String, port: UInt16, peerID: String)) -> Bool { lock.lock(); defer { lock.unlock() }; _calls.append(c); return _gated }
        private func isReleased() -> Bool { lock.lock(); defer { lock.unlock() }; return _released }
        func dial(host: String, port: UInt16, pinnedDeviceID: String) async -> UsbDialOutcome {
            let gate = record((host, port, pinnedDeviceID))
            if gate { while !isReleased() { try? await Task.sleep(for: .milliseconds(10)) } }
            return outcome
        }
    }

    private func makeCoordinator(outcome: UsbDialOutcome)
        -> (UsbConnectivityCoordinator, FakeMonitor, FakeDialer, TestState) {
        let monitor = FakeMonitor(); let dialer = FakeDialer(outcome: outcome); let state = TestState()
        let coord = UsbConnectivityCoordinator(monitor: monitor, dialer: dialer)
        coord.pinnedDeviceID = { state.pinned }
        coord.isUserDisconnected = { state.disconnected }
        coord.currentTransport = { state.transport }
        coord.onLinkChanged = { state.publishedLinks.append($0) }
        coord.onAdopt = { state.adopted = $0; state.transport = .usb }
        return (coord, monitor, dialer, state)
    }

    private func sampleLink() -> UsbLink {
        UsbLink(interfaceName: "en6", localAddress: "192.168.42.87", gateway: UsbLink.phoneGateway)
    }
    private func peer() -> PairedPeer {
        PairedPeer(deviceID: "pixel-123", name: "Pixel 8", manufacturer: "Google", model: "Pixel 8",
                   capabilities: [], channel: nil)
    }

    // MARK: - Pure detector

    func testDetectorFindsTetherExcludesWiFiAndDownLinks() {
        let tether = UsbLinkDetector.detect(interfaces: [
            NetInterface(name: "en0", ipv4: "192.168.1.42", isLoopback: false, isUp: true, isWiFi: true),
            NetInterface(name: "lo0", ipv4: "127.0.0.1", isLoopback: true, isUp: true, isWiFi: false),
            NetInterface(name: "en6", ipv4: "192.168.42.87", isLoopback: false, isUp: true, isWiFi: false),
        ])
        XCTAssertEqual(tether?.gateway, UsbLink.phoneGateway)
        XCTAssertEqual(tether?.localAddress, "192.168.42.87")

        XCTAssertNil(UsbLinkDetector.detect(interfaces: [
            NetInterface(name: "en0", ipv4: "192.168.42.5", isLoopback: false, isUp: true, isWiFi: true)
        ]), "a 192.168.42.x over Wi-Fi is not a tether")

        XCTAssertNil(UsbLinkDetector.detect(interfaces: [
            NetInterface(name: "en6", ipv4: "192.168.42.9", isLoopback: false, isUp: false, isWiFi: false),
            NetInterface(name: "en7", ipv4: "10.0.0.4", isLoopback: false, isUp: true, isWiFi: false),
        ]))
    }

    // MARK: - Dial gating

    func testDialsGatewayOnAppearWithPinnedPeer() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .failed)
        state.pinned = "pixel-123"; coord.start()
        monitor.push(sampleLink())
        expectTrue(await waitUntil { dialer.calls.first != nil })
        XCTAssertEqual(dialer.calls.first?.host, UsbLink.phoneGateway)
        XCTAssertEqual(dialer.calls.first?.peerID, "pixel-123")
        XCTAssertEqual(state.publishedLinks.last??.gateway, UsbLink.phoneGateway)
        coord.stop()
    }

    func testNoPinnedPeerNeverDialsButPublishesLink() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .adopted(peer()))
        state.pinned = nil; coord.start()
        monitor.push(sampleLink())
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(dialer.calls.isEmpty)
        XCTAssertNil(state.adopted)
        XCTAssertEqual(state.publishedLinks.last??.gateway, UsbLink.phoneGateway)
        coord.stop()
    }

    func testPreferUsbAdoptsAndDoesNotRedialWhenAlreadyOnUsb() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .adopted(peer()))
        state.pinned = "pixel-123"; state.transport = .wifi; coord.start()
        monitor.push(sampleLink())
        expectTrue(await waitUntil { state.adopted != nil })
        XCTAssertEqual(dialer.calls.count, 1)

        state.transport = .usb
        coord.reconsider()
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(dialer.calls.count, 1, "no redundant re-dial while already on USB")
        coord.stop()
    }

    func testUnpinnedDialNotAdopted() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .notPinned)
        state.pinned = "pixel-123"; coord.start()
        monitor.push(sampleLink())
        expectTrue(await waitUntil { dialer.calls.first != nil })
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(state.adopted, "pinned-only: an unpinned dial adopts nothing (no TOFU on USB)")
        coord.stop()
    }

    func testUserDisconnectNotResurrectedByInFlightDial() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .adopted(peer()))
        state.pinned = "pixel-123"; dialer.gated = true; coord.start()
        monitor.push(sampleLink())
        _ = await waitUntil { dialer.calls.first != nil }

        state.disconnected = true
        coord.cancelInFlight()
        dialer.release()   // the dial now resolves .adopted — but it's stale
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(state.adopted, "the generation guard discards the stale adopt")
        coord.stop()
    }

    func testUsbDropPublishesNilAndDoesNotDial() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .adopted(peer()))
        state.pinned = "pixel-123"; state.transport = .usb; coord.start()
        monitor.push(sampleLink())
        monitor.push(nil)   // tether unplugged
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(state.publishedLinks.last.map { $0 == nil }, true)
        XCTAssertLessThanOrEqual(dialer.calls.count, 1, "no dial on the disappearance itself")
        coord.stop()
    }
}
