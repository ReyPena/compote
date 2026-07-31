import XCTest
import CompoteProtocol
@testable import Compote

/// Ports `AppStateSelfTest` (pure) + `ConnectedSelfTest.capabilityUnit` + the notification-list
/// contract into XCTest: the session→indicator projection, live-capability authority (no over-claim,
/// asked→active, supersede), the mirrored-notification ring (bounded/dedupe/gated), and the transport
/// + transfer-card writers.
@MainActor
final class AppStateTests: XCTestCase {

    // MARK: - Session → indicator projection + status strings

    func testFreshStateIsUnpaired() {
        let app = AppState()
        XCTAssertEqual(app.connectionState, .unpaired)
        XCTAssertEqual(app.connectionState.symbolName, "circle.dashed")
        XCTAssertEqual(app.statusLine, "No device paired")
        XCTAssertNil(app.pairedDeviceName)
    }

    func testPairConnectOfflineForgetTransitions() {
        let app = AppState()
        app.peerPaired(name: "Pixel 8")
        XCTAssertEqual(app.connectionState, .connected)
        XCTAssertEqual(app.connectionState.symbolName, "checkmark.circle.fill")
        XCTAssertEqual(app.statusLine, "Connected to Pixel 8")
        XCTAssertEqual(app.pairedDeviceName, "Pixel 8")

        app.peerWentOffline()
        XCTAssertEqual(app.connectionState, .pairedOffline)
        XCTAssertEqual(app.statusLine, "Pixel 8 — offline")

        app.peerForgotten()
        XCTAssertEqual(app.connectionState, .unpaired)
        XCTAssertNil(app.pairedDeviceName)
    }

    func testProjectionIsTotalForEverySessionStatus() {
        XCTAssertEqual(ConnectionState(.none), .unpaired)
        XCTAssertEqual(ConnectionState(.paired(name: "X", live: true)), .connected)
        XCTAssertEqual(ConnectionState(.paired(name: "X", live: false)), .pairedOffline)
        XCTAssertEqual(ConnectionState(.connecting(name: "X")), .connecting)
        XCTAssertEqual(ConnectionState(.degraded(name: "X")), .degraded)
    }

    func testConnectionStateLabelsAndStatusLines() {
        XCTAssertEqual(ConnectionState.connected.statusLine(peerName: "P"), "Connected to P")
        XCTAssertEqual(ConnectionState.pairedOffline.statusLine(peerName: nil), "Device — offline")
        XCTAssertEqual(ConnectionState.connecting.statusLine(peerName: "P"), "Connecting…")
        XCTAssertEqual(ConnectionState.degraded.statusLine(peerName: "P"), "Connected (degraded)")
        XCTAssertEqual(ConnectionState.unpaired.statusLine(peerName: nil), "No device paired")
        XCTAssertEqual(ConnectionState.connecting.indicatorLabel, "Connecting")
        XCTAssertEqual(ConnectionState.degraded.indicatorLabel, "Connection degraded")
    }

    // MARK: - Live-capability authority

    func testCapabilityUpdateAuthorityAndNoOverClaim() {
        let app = AppState()
        app.setConnectedDemo(live: true)   // handshake caps: battery + ping only

        XCTAssertFalse(app.confirmedCapabilities.contains(Capability.notifications), "no over-claim pre-update")
        XCTAssertTrue(app.confirmedCapabilities.contains(Capability.battery))
        XCTAssertTrue(app.confirmedCapabilities.contains(Capability.ping))

        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])
        XCTAssertTrue(app.confirmedCapabilities.contains(Capability.notifications))
        XCTAssertTrue(app.confirmedCapabilities.contains(Capability.battery))
    }

    func testAskedCapabilityBecomesActiveOnConfirmation() {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.battery, Capability.ping])

        app.markCapabilityRequested(Capability.messages)
        XCTAssertTrue(app.requestedCapabilities.contains(Capability.messages))
        XCTAssertFalse(app.confirmedCapabilities.contains(Capability.messages))

        app.updateEnabledCapabilities([Capability.messages, Capability.battery, Capability.ping])
        XCTAssertTrue(app.confirmedCapabilities.contains(Capability.messages))
        XCTAssertFalse(app.requestedCapabilities.contains(Capability.messages))
    }

    func testMarkingAlreadyActiveCapabilityIsANoOp() {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.messages, Capability.battery, Capability.ping])
        app.markCapabilityRequested(Capability.messages)   // already active → must not downgrade
        XCTAssertFalse(app.requestedCapabilities.contains(Capability.messages))
    }

    func testUpdateSupersedesAndFreshConnectResets() {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])
        app.updateEnabledCapabilities([Capability.battery, Capability.ping])   // drops notifications
        XCTAssertFalse(app.confirmedCapabilities.contains(Capability.notifications))

        app.peerConnected(ConnectedDevice(name: "Pixel 8", manufacturer: "Google", model: "Pixel 8",
                                          capabilities: [Capability.battery, Capability.ping]))
        XCTAssertNil(app.enabledCapabilities)
    }

    func testCapabilityConvenienceFlags() {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.clipboard, Capability.files, Capability.messages,
                                       Capability.contacts, Capability.photos, Capability.notifications])
        XCTAssertTrue(app.clipboardEnabled)
        XCTAssertTrue(app.filesEnabled)
        XCTAssertTrue(app.messagesEnabled)
        XCTAssertTrue(app.contactsEnabled)
        XCTAssertTrue(app.photosEnabled)
        XCTAssertTrue(app.notificationsEnabled)
    }

    // MARK: - Battery / transport / transfer writers

    func testBatteryReadingClearedWhenCapabilityAbsentOnConnect() {
        let app = AppState()
        app.updateBattery(BatteryReading(level: 55, charging: true, low: false))
        app.peerConnected(ConnectedDevice(name: "P", manufacturer: "", model: "", capabilities: []))
        XCTAssertNil(app.battery, "no battery capability negotiated ⇒ stale reading discarded")
    }

    func testTransportClearedWhenOffline() {
        let app = AppState()
        app.peerConnected(ConnectedDevice(name: "P", manufacturer: "", model: "",
                                          capabilities: [Capability.battery]), transport: .usb)
        XCTAssertEqual(app.activeTransport, .usb)
        app.peerWentOffline()
        XCTAssertNil(app.activeTransport)
    }

    func testTransferCardUpdateAndConditionalClear() {
        let app = AppState()
        let p = FileTransferProgress(id: "t1", direction: .receiving, name: "a.bin",
                                     bytesTransferred: 1, totalBytes: 10, phase: .transferring)
        app.updateTransfer(p)
        XCTAssertEqual(app.activeTransfer?.id, "t1")
        app.clearTransfer(id: "other")          // stale id: must not clear
        XCTAssertNotNil(app.activeTransfer)
        app.clearTransfer(id: "t1")
        XCTAssertNil(app.activeTransfer)
    }

    func testReconnectingPublishesConnectingIndicator() {
        let app = AppState()
        app.peerReconnecting(ConnectedDevice(name: "P", manufacturer: "", model: "", capabilities: []))
        XCTAssertEqual(app.connectionState, .connecting)
        XCTAssertNil(app.activeTransport)
    }

    // MARK: - Mirrored notification ring

    func testNotificationRingBoundedDedupeAndGating() {
        let app = AppState()
        app.setConnectedDemo(live: true)

        // Gated off by default: a note is dropped.
        app.noteNotification(MirroredNotification(key: "k0", app: "A", title: "", text: "", time: Date()))
        XCTAssertTrue(app.recentNotifications.isEmpty)

        app.updateEnabledCapabilities([Capability.notifications])
        for i in 0..<25 {
            app.noteNotification(MirroredNotification(key: "k\(i)", app: "A", title: "T\(i)",
                text: "x", time: Date().addingTimeInterval(Double(i))))
        }
        XCTAssertEqual(app.recentNotifications.count, AppState.maxRecentNotifications)
        XCTAssertEqual(app.recentNotifications.first?.key, "k24")

        app.noteNotification(MirroredNotification(key: "k10", app: "A", title: "updated", text: "x", time: Date()))
        XCTAssertEqual(app.recentNotifications.filter { $0.key == "k10" }.count, 1)
        XCTAssertEqual(app.recentNotifications.first?.key, "k10")

        app.removeNotification(key: "k10")
        XCTAssertFalse(app.recentNotifications.contains { $0.key == "k10" })
    }

    func testDisablingNotificationsClearsRingAndFiresPurgeHook() {
        let app = AppState()
        var purges = 0
        app.onMirroredNotificationsCleared = { purges += 1 }
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])
        app.noteNotification(MirroredNotification(key: "k1", app: "A", title: "", text: "", time: Date()))

        app.updateEnabledCapabilities([Capability.battery, Capability.ping])   // notifications off
        XCTAssertTrue(app.recentNotifications.isEmpty)
        XCTAssertEqual(purges, 1)

        app.peerForgotten()
        XCTAssertEqual(purges, 2)
    }

    func testMarkNotificationsReadClearsUnreadPips() {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications])
        app.noteNotification(MirroredNotification(key: "p1", app: "M", title: "A", text: "hi", time: Date()))
        XCTAssertEqual(app.unreadNotificationCount, 1)
        XCTAssertEqual(app.recentNotifications.first?.unread, true)

        app.markNotificationsRead()
        XCTAssertEqual(app.unreadNotificationCount, 0)
        XCTAssertEqual(app.recentNotifications.first?.unread, false)
        XCTAssertEqual(app.recentNotifications.count, 1, "content kept, only the pip cleared")
    }

    // MARK: - Confirmed-capabilities / device metadata

    func testConfirmedCapabilitiesUnionInfraAndLive() {
        let app = AppState()
        app.setConnectedDemo(live: true)   // device advertises battery + ping (infra)
        app.updateEnabledCapabilities([Capability.clipboard])
        XCTAssertTrue(app.confirmedCapabilities.isSuperset(of: [Capability.battery, Capability.ping, Capability.clipboard]))
    }

    // MARK: - Demo drivers (DEBUG snapshot helpers) + version projection

    func testDemoSettersDriveRepresentativeState() {
        let app = AppState()
        app.setDemo(.connected);     XCTAssertEqual(app.connectionState, .connected)
        app.setDemo(.pairedOffline); XCTAssertEqual(app.connectionState, .pairedOffline)
        app.setDemo(.connecting);    XCTAssertEqual(app.connectionState, .connecting)
        app.setDemo(.degraded);      XCTAssertEqual(app.connectionState, .degraded)
        app.setDemo(.unpaired);      XCTAssertEqual(app.connectionState, .unpaired)

        app.setConnectedDemo(live: true)
        XCTAssertEqual(app.connectionState, .connected)
        XCTAssertNotNil(app.battery)

        app.setUsbDemo(live: true)
        XCTAssertEqual(app.activeTransport, .usb)
        XCTAssertNotNil(app.usbLink)

        app.setSharesDemo(live: true)
        XCTAssertTrue(app.requestedCapabilities.contains(Capability.messages))

        app.setNotificationsDemo(live: true)
        XCTAssertFalse(app.recentNotifications.isEmpty)

        app.setReconnectingDemo()
        XCTAssertEqual(app.connectionState, .connecting)

        app.setFilesDemo(live: true);    XCTAssertNotNil(app.activeTransfer)
        app.setPhotosDemo(live: true);   XCTAssertTrue(app.photosEnabled)
        app.setMessagesDemo(live: true); XCTAssertTrue(app.messagesEnabled)
        app.setContactsDemo(live: true); XCTAssertTrue(app.contactsEnabled)
    }

    func testVersionProjection() {
        let app = AppState()
        XCTAssertTrue(app.versionDisplay.hasPrefix("Version "))
        XCTAssertFalse(app.shortVersion.isEmpty)
        XCTAssertFalse(app.buildNumber.isEmpty)
    }

    func testUsbLinkChangedPublishesAvailability() {
        let app = AppState()
        let link = UsbLink(interfaceName: "en6", localAddress: "192.168.42.87", gateway: UsbLink.phoneGateway)
        app.usbLinkChanged(link)
        XCTAssertEqual(app.usbLink?.gateway, UsbLink.phoneGateway)
        app.usbLinkChanged(nil)
        XCTAssertNil(app.usbLink)
    }

    func testPeerPairedOfflineVariant() {
        let app = AppState()
        app.peerPaired(name: "P", live: false)
        XCTAssertEqual(app.connectionState, .pairedOffline)
    }

    func testConnectedDeviceMakerModel() {
        XCTAssertEqual(ConnectedDevice(name: "n", manufacturer: "Google", model: "Pixel 8", capabilities: []).makerModel, "Google Pixel 8")
        XCTAssertEqual(ConnectedDevice(name: "n", manufacturer: "", model: "Pixel 8", capabilities: []).makerModel, "Pixel 8")
        XCTAssertNil(ConnectedDevice(name: "n", manufacturer: "", model: "", capabilities: []).makerModel)
    }
}
