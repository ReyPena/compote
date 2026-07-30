#if DEBUG
import Foundation
import AppKit

/// Argument-gated (`--usb-selftest`) verification of the USB-tethering transport path added in the
/// `feat/usb` sub-project. Like the other app-target self-tests, it logs PASS/FAIL lines (no XCTest
/// bundle in the app target). It drives the real `UsbConnectivityCoordinator` through a FAKE link
/// monitor + FAKE dialer — no interfaces, no sockets — proving the decision logic:
///
///  1. Pure detection: a `192.168.42.x` address on a non-Wi-Fi interface ⇒ a USB link (Wi-Fi excluded).
///  2. Link appears + pinned peer ⇒ the gateway is dialed (pinned peer only); no pinned peer ⇒ no dial.
///  3. Prefer-USB: with a Wi-Fi session live, `reconsider()` dials + adopts USB (switch).
///  4. Unknown/unpinned peer over USB ⇒ NOT adopted (pinned-only; no TOFU).
///  5. A user Disconnect is NOT resurrected by a link change: an in-flight dial that resolves after
///     `cancelInFlight()` is discarded (the generation/cancel guard).
///
/// Compiled out of Release; never runs in a normal launch.
enum UsbConnectivitySelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--usb-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        detectorUnit()
        await dialOnAppear()
        await noPinnedNoDial()
        await preferUsbWhenBothUp()
        await unpinnedNotAdopted()
        await disconnectNotResurrected()
        await usbDropPublishesGone()
        NSLog("COMPOTE_USB_SELFTEST=DONE")
    }

    // MARK: - 1) Pure detector

    @MainActor private static func detectorUnit() {
        // A tether address on a non-Wi-Fi interface is detected; gateway is the phone's fixed .129.
        let tether = UsbLinkDetector.detect(interfaces: [
            NetInterface(name: "en0", ipv4: "192.168.1.42", isLoopback: false, isUp: true, isWiFi: true),
            NetInterface(name: "lo0", ipv4: "127.0.0.1", isLoopback: true, isUp: true, isWiFi: false),
            NetInterface(name: "en6", ipv4: "192.168.42.87", isLoopback: false, isUp: true, isWiFi: false),
        ])
        check("detect.finds-tether", tether?.gateway == UsbLink.phoneGateway
                && tether?.localAddress == "192.168.42.87")

        // A 192.168.42.x handed out over Wi-Fi (en0) is NOT mistaken for USB.
        let wifiOnly = UsbLinkDetector.detect(interfaces: [
            NetInterface(name: "en0", ipv4: "192.168.42.5", isLoopback: false, isUp: true, isWiFi: true),
        ])
        check("detect.wifi-excluded", wifiOnly == nil)

        // A down interface or a plain LAN subnet is not a tether.
        let none = UsbLinkDetector.detect(interfaces: [
            NetInterface(name: "en6", ipv4: "192.168.42.9", isLoopback: false, isUp: false, isWiFi: false),
            NetInterface(name: "en7", ipv4: "10.0.0.4", isLoopback: false, isUp: true, isWiFi: false),
        ])
        check("detect.no-tether", none == nil)
    }

    // MARK: - 2) Link appears → gateway dial attempted (pinned peer)

    @MainActor private static func dialOnAppear() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .failed)
        state.pinned = "pixel-123"
        coord.start()

        monitor.push(sampleLink())
        let dialed = await waitFor { dialer.calls.first != nil }
        check("appear.dials", dialed)
        let call = dialer.calls.first
        check("appear.dials-gateway", call?.host == UsbLink.phoneGateway && call?.peerID == "pixel-123")
        check("appear.publishes-link", state.publishedLinks.last??.gateway == UsbLink.phoneGateway)
        coord.stop()
    }

    // MARK: - 2b) No pinned peer → never dial

    @MainActor private static func noPinnedNoDial() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .adopted(peer()))
        state.pinned = nil     // nothing paired
        coord.start()
        monitor.push(sampleLink())
        // Give any (erroneous) dial a chance to fire, then assert none did.
        try? await Task.sleep(for: .milliseconds(120))
        check("nopin.no-dial", dialer.calls.isEmpty)
        check("nopin.no-adopt", state.adopted == nil)
        // Availability is still published so the UI can show the tether is present.
        check("nopin.link-published", state.publishedLinks.last??.gateway == UsbLink.phoneGateway)
        coord.stop()
    }

    // MARK: - 3) Prefer USB when both up (Wi-Fi session live → reconsider dials + adopts)

    @MainActor private static func preferUsbWhenBothUp() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .adopted(peer()))
        state.pinned = "pixel-123"
        state.transport = .wifi        // a Wi-Fi session is already live.
        coord.start()
        monitor.push(sampleLink())     // USB now up too.

        let adopted = await waitFor { state.adopted != nil }
        check("prefer.adopts-usb", adopted)
        check("prefer.dialed-once", dialer.calls.count == 1)

        // Now on USB — a redundant reconsider must NOT re-dial.
        state.transport = .usb
        coord.reconsider()
        try? await Task.sleep(for: .milliseconds(80))
        check("prefer.no-redial-on-usb", dialer.calls.count == 1)
        coord.stop()
    }

    // MARK: - 4) Unpinned peer over USB → not adopted

    @MainActor private static func unpinnedNotAdopted() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .notPinned)
        state.pinned = "pixel-123"
        coord.start()
        monitor.push(sampleLink())
        let dialed = await waitFor { dialer.calls.first != nil }
        check("unpinned.dialed", dialed)
        // The dialer said .notPinned → nothing is ever adopted (no TOFU on USB).
        try? await Task.sleep(for: .milliseconds(80))
        check("unpinned.not-adopted", state.adopted == nil)
        coord.stop()
    }

    // MARK: - 5) User Disconnect not resurrected by an in-flight dial

    @MainActor private static func disconnectNotResurrected() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .adopted(peer()))
        state.pinned = "pixel-123"
        dialer.gated = true            // hold the dial "in flight" until released.
        coord.start()
        monitor.push(sampleLink())
        _ = await waitFor { dialer.calls.first != nil }   // dial started…

        // The user disconnects WHILE the dial is in flight: suppress + invalidate the generation.
        state.disconnected = true
        coord.cancelInFlight()
        dialer.release()               // the dial now resolves .adopted — but it's stale.

        try? await Task.sleep(for: .milliseconds(120))
        check("disconnect.not-resurrected", state.adopted == nil)
        coord.stop()
    }

    // MARK: - 6) USB drop publishes "gone" (fallback is owner-driven)

    @MainActor private static func usbDropPublishesGone() async {
        let (coord, monitor, dialer, state) = makeCoordinator(outcome: .adopted(peer()))
        state.pinned = "pixel-123"
        state.transport = .usb
        coord.start()
        monitor.push(sampleLink())
        monitor.push(nil)              // tether unplugged.
        try? await Task.sleep(for: .milliseconds(80))
        // The last published availability is nil (tether gone).
        let lastPublishedIsNil = state.publishedLinks.last.map { $0 == nil } ?? false
        check("drop.publishes-nil", lastPublishedIsNil)
        // No dial is attempted on the disappearance itself.
        check("drop.no-dial-on-gone", dialer.calls.count <= 1)
        coord.stop()
    }

    // MARK: - fixtures

    @MainActor private static func makeCoordinator(outcome: UsbDialOutcome)
        -> (UsbConnectivityCoordinator, FakeMonitor, FakeDialer, TestState) {
        let monitor = FakeMonitor()
        let dialer = FakeDialer(outcome: outcome)
        let state = TestState()
        let coord = UsbConnectivityCoordinator(monitor: monitor, dialer: dialer)
        coord.pinnedDeviceID = { state.pinned }
        coord.isUserDisconnected = { state.disconnected }
        coord.currentTransport = { state.transport }
        coord.onLinkChanged = { link in state.publishedLinks.append(link) }
        coord.onAdopt = { peer in state.adopted = peer; state.transport = .usb }
        return (coord, monitor, dialer, state)
    }

    private static func sampleLink() -> UsbLink {
        UsbLink(interfaceName: "en6", localAddress: "192.168.42.87", gateway: UsbLink.phoneGateway)
    }

    private static func peer() -> PairedPeer {
        PairedPeer(deviceID: "pixel-123", name: "Pixel 8", manufacturer: "Google", model: "Pixel 8",
                   capabilities: [], channel: nil)
    }

    @MainActor private final class TestState {
        var pinned: String?
        var disconnected = false
        var transport: ConnectionTransport?
        var adopted: PairedPeer?
        var publishedLinks: [UsbLink?] = []
    }

    @MainActor private final class FakeMonitor: UsbLinkMonitoring {
        var onChange: ((UsbLink?) -> Void)?
        func start() { onChange?(nil) }   // no tether at start.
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

        var calls: [(host: String, port: UInt16, peerID: String)] {
            lock.lock(); defer { lock.unlock() }; return _calls
        }
        var gated: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _gated }
            set { lock.lock(); _gated = newValue; lock.unlock() }
        }
        func release() { lock.lock(); _released = true; lock.unlock() }

        /// Synchronous (non-async) lock use so Swift concurrency checking is happy inside `dial`.
        private func record(_ call: (host: String, port: UInt16, peerID: String)) -> Bool {
            lock.lock(); defer { lock.unlock() }; _calls.append(call); return _gated
        }
        private func isReleased() -> Bool { lock.lock(); defer { lock.unlock() }; return _released }

        func dial(host: String, port: UInt16, pinnedDeviceID: String) async -> UsbDialOutcome {
            let gate = record((host, port, pinnedDeviceID))
            if gate {
                while !isReleased() { try? await Task.sleep(for: .milliseconds(10)) }
            }
            return outcome
        }
    }

    // MARK: - helpers

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_USB_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }

    @MainActor private static func waitFor(_ predicate: @escaping () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}
#endif
