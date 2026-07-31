import XCTest
import CompoteProtocol
@testable import Compote

/// Ports `PluginStatesSelfTest` + the pure projections from `ConnectedSelfTest`/`PhotoGallerySelfTest`:
/// PluginContentState (denied/loading/empty/content precedence), LinkFreshness (live/reconnecting/
/// degraded/offline + stale/banner/tint), SmsPrivacy OTP masking, BatteryRingTone (green only while
/// live), SharedCapabilityViews openability, HubLayout regression, and PhotoSaveAffordance reveal.
@MainActor
final class PluginStatesTests: XCTestCase {

    // MARK: - PluginContentState precedence

    func testPluginContentStateResolve() {
        XCTAssertEqual(PluginContentState.resolve(enabled: false, loading: false, hasData: false), .denied)
        XCTAssertEqual(PluginContentState.resolve(enabled: false, loading: true, hasData: false), .denied)
        XCTAssertEqual(PluginContentState.resolve(enabled: true, loading: true, hasData: false), .loading)
        XCTAssertEqual(PluginContentState.resolve(enabled: true, loading: false, hasData: false), .empty)
        XCTAssertEqual(PluginContentState.resolve(enabled: true, loading: false, hasData: true), .content)
        XCTAssertEqual(PluginContentState.resolve(enabled: true, loading: true, hasData: true), .content)
    }

    func testPluginModelsDriveTheBranch() {
        let messages = MessagesModel()
        func mState(_ m: MessagesModel) -> PluginContentState {
            PluginContentState.resolve(enabled: m.enabled, loading: m.isLoadingConversations, hasData: !m.conversations.isEmpty)
        }
        XCTAssertEqual(mState(messages), .denied)
        messages.setEnabled(true)
        XCTAssertEqual(mState(messages), .empty)
        messages.setDemo()
        XCTAssertEqual(mState(messages), .content)
        messages.setEnabled(false)
        XCTAssertEqual(mState(messages), .denied)

        let photos = PhotoGalleryModel()
        XCTAssertEqual(PluginContentState.resolve(enabled: photos.enabled, loading: photos.isLoadingPage,
                                                  hasData: !photos.items.isEmpty), .denied)
        photos.setDemo()
        XCTAssertEqual(PluginContentState.resolve(enabled: photos.enabled, loading: photos.isLoadingPage,
                                                  hasData: !photos.items.isEmpty), .content)
    }

    // MARK: - LinkFreshness

    func testLinkFreshnessProjectionAndSemantics() {
        XCTAssertEqual(LinkFreshness(.connected), .live)
        XCTAssertEqual(LinkFreshness(.connecting), .reconnecting)
        XCTAssertEqual(LinkFreshness(.degraded), .degraded)
        XCTAssertEqual(LinkFreshness(.pairedOffline), .offline)
        XCTAssertEqual(LinkFreshness(.unpaired), .offline)

        XCTAssertFalse(LinkFreshness.live.isStale)
        XCTAssertFalse(LinkFreshness.live.showsBanner)
        XCTAssertTrue(LinkFreshness.reconnecting.isStale && LinkFreshness.reconnecting.showsBanner)
        XCTAssertTrue(LinkFreshness.offline.isStale && LinkFreshness.offline.showsBanner)
        XCTAssertFalse(LinkFreshness.degraded.isStale)
        XCTAssertTrue(LinkFreshness.degraded.showsBanner)

        XCTAssertEqual(LinkFreshness.reconnecting.tint, Compote.Palette.statusAmber)
        XCTAssertEqual(LinkFreshness.offline.tint, Compote.Palette.statusOffline)
        XCTAssertEqual(LinkFreshness.live.tint, Compote.Palette.statusConnected)
        XCTAssertFalse(LinkFreshness.offline.bannerDetail(peerName: "Pixel 8").isEmpty)
    }

    // MARK: - SmsPrivacy OTP masking

    func testOtpMaskingHeuristic() {
        XCTAssertTrue(SmsPrivacy.isLikelyOTP("Your verification code is 481920. Do not share it."))
        XCTAssertTrue(SmsPrivacy.isLikelyOTP("G-483920"))
        XCTAssertTrue(SmsPrivacy.isLikelyOTP("572013"))
        XCTAssertTrue(SmsPrivacy.isLikelyOTP("Your passcode: 8842"))

        XCTAssertFalse(SmsPrivacy.isLikelyOTP("Are we still on for lunch tomorrow?"))
        XCTAssertFalse(SmsPrivacy.isLikelyOTP("Call me when you get a chance"))
        XCTAssertFalse(SmsPrivacy.isLikelyOTP("Reach me at +1 (415) 555 0142 anytime, thanks so much!"))
        XCTAssertFalse(SmsPrivacy.isLikelyOTP(""))

        let masked = SmsPrivacy.listSnippet("Your verification code is 481920.")
        XCTAssertFalse(masked.contains("481920"))
        XCTAssertEqual(masked, "Verification code")
        XCTAssertEqual(SmsPrivacy.listSnippet("see you then"), "see you then")
    }

    // MARK: - BatteryRingTone (green only while live)

    func testBatteryRingTone() {
        let charging = BatteryReading(level: 82, charging: true, low: false)
        let low = BatteryReading(level: 8, charging: false, low: true)
        let onBattery = BatteryReading(level: 60, charging: false, low: false)

        XCTAssertEqual(BatteryRingTone.resolve(reading: charging, live: true), .charging)
        XCTAssertEqual(BatteryRingTone.resolve(reading: low, live: true), .low)
        XCTAssertEqual(BatteryRingTone.resolve(reading: onBattery, live: true), .normal)

        XCTAssertEqual(BatteryRingTone.resolve(reading: charging, live: false), .offline)
        XCTAssertEqual(BatteryRingTone.resolve(reading: low, live: false), .offline)
        XCTAssertEqual(BatteryRingTone.resolve(reading: onBattery, live: false), .offline)
        XCTAssertNotEqual(BatteryRingTone.resolve(reading: charging, live: false), .charging)
        XCTAssertEqual(BatteryRingTone.resolve(reading: nil, live: true), BatteryRingTone.none)
    }

    // MARK: - SharedCapabilityViews openability + HubLayout regression

    func testSharedCapabilityViewsOpenability() {
        for cap in [Capability.messages, Capability.photos, Capability.contacts, Capability.files] {
            XCTAssertTrue(SharedCapabilityViews.opensView(cap), "\(cap) opens its plugin view")
        }
        for cap in [Capability.battery, Capability.ping, Capability.notifications, Capability.clipboard] {
            XCTAssertFalse(SharedCapabilityViews.opensView(cap), "\(cap) stays a static Active label")
        }

        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.battery, Capability.ping, Capability.clipboard, Capability.messages])
        func openable(_ cap: String) -> Bool { app.confirmedCapabilities.contains(cap) && SharedCapabilityViews.opensView(cap) }
        XCTAssertTrue(openable(Capability.messages))
        XCTAssertFalse(openable(Capability.clipboard), "active but view-less ⇒ not an entry point")
        XCTAssertFalse(openable(Capability.photos), "inactive plugin ⇒ not an entry point")
    }

    func testHubLayoutRegressionGuards() {
        XCTAssertTrue(HubLayout.scrollWrapped, "hub must stay scroll-wrapped so it can't clip")
        XCTAssertNil(HubLayout.maxContentWidth, "width tracks the window (no fixed cap)")
    }

    // MARK: - PhotoSaveAffordance reveal

    func testPhotoSaveAffordanceReveal() {
        XCTAssertFalse(PhotoSaveAffordance.revealed(hovering: false, focused: false, voiceOver: false, snapshot: false))
        XCTAssertTrue(PhotoSaveAffordance.revealed(hovering: true, focused: false, voiceOver: false, snapshot: false))
        XCTAssertTrue(PhotoSaveAffordance.revealed(hovering: false, focused: true, voiceOver: false, snapshot: false))
        XCTAssertTrue(PhotoSaveAffordance.revealed(hovering: false, focused: false, voiceOver: true, snapshot: false))
        XCTAssertTrue(PhotoSaveAffordance.revealed(hovering: false, focused: false, voiceOver: false, snapshot: true))
    }

    // MARK: - Notification attention pip

    func testNotificationPip() {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])
        app.noteNotification(MirroredNotification(key: "p1", app: "Messages", title: "Alex", text: "hey", time: Date()))
        XCTAssertEqual(app.recentNotifications.first?.unread, true)
        XCTAssertEqual(app.unreadNotificationCount, 1)
        app.markNotificationsRead()
        XCTAssertEqual(app.recentNotifications.first?.unread, false)
        XCTAssertEqual(app.unreadNotificationCount, 0)
        XCTAssertEqual(app.recentNotifications.count, 1)
    }

    // MARK: - ConnectionState glyph/tint metadata

    func testConnectionStateSymbolsCoverAllCases() {
        for s in ConnectionState.allCases {
            XCTAssertFalse(s.symbolName.isEmpty)
            XCTAssertFalse(s.indicatorLabel.isEmpty)
            _ = s.tint
        }
    }

    // MARK: - ConnectionTransport labels

    func testConnectionTransportLabels() {
        XCTAssertEqual(ConnectionTransport.usb.label, "over USB")
        XCTAssertEqual(ConnectionTransport.wifi.label, "over Wi-Fi")
        XCTAssertEqual(ConnectionTransport.usb.symbolName, "cable.connector")
        XCTAssertEqual(ConnectionTransport.wifi.symbolName, "wifi")
    }
}
