import XCTest
import CompoteProtocol
import CompoteTransport
@testable import Compote

/// Ports `NotificationsSelfTest`: the privacy sweep (list-clear → native-center purge on capability
/// off / forget / fresh connect) driven through a recording `NotificationPresenting`, plus the live
/// route → listed + posted and NotificationRemoved → dropped end-to-end over a real `LiveSession`.
@MainActor
final class NotificationsTests: XCTestCase {

    private final class FakePresenter: NotificationPresenting, @unchecked Sendable {
        private let lock = NSLock()
        private var _presented: [String] = []
        private var _removed: [String] = []
        private var _removeAllMirroredCount = 0
        var onDismiss: (@Sendable (String) -> Void)?
        func requestAuthorization() {}
        func present(_ notification: MirroredNotification) { lock.lock(); _presented.append(notification.key); lock.unlock() }
        func remove(key: String) { lock.lock(); _removed.append(key); lock.unlock() }
        func removeAllMirrored() { lock.lock(); _removeAllMirroredCount += 1; lock.unlock() }
        var presented: [String] { lock.lock(); defer { lock.unlock() }; return _presented }
        var removed: [String] { lock.lock(); defer { lock.unlock() }; return _removed }
        var removeAllMirroredCount: Int { lock.lock(); defer { lock.unlock() }; return _removeAllMirroredCount }
    }

    private func sample(key: String) -> MirroredNotification {
        MirroredNotification(key: key, app: "Messages", title: "Alex", text: "hi", time: Date())
    }

    func testPrivacySweepPurgesNativeCenterOnClears() {
        let app = AppState()
        let presenter = FakePresenter()
        app.onMirroredNotificationsCleared = { presenter.removeAllMirrored() }

        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])
        app.noteNotification(sample(key: "k1"))
        presenter.present(sample(key: "k1"))

        app.updateEnabledCapabilities([Capability.battery, Capability.ping])   // notifications off
        XCTAssertEqual(presenter.removeAllMirroredCount, 1)
        XCTAssertTrue(app.recentNotifications.isEmpty)

        app.peerForgotten()
        XCTAssertEqual(presenter.removeAllMirroredCount, 2)

        app.peerConnected(ConnectedDevice(name: "Pixel 8", manufacturer: "Google", model: "Pixel 8",
                                          capabilities: [Capability.battery, Capability.ping]))
        XCTAssertEqual(presenter.removeAllMirroredCount, 3)
    }

    func testLiveRoutePostsAndRemoval() async {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])
        let presenter = FakePresenter()
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil), sendHeartbeat: false,
            onBattery: { _ in },
            onNotification: { n in Task { @MainActor in app.noteNotification(n); presenter.present(n) } },
            onNotificationRemoved: { key in Task { @MainActor in app.removeNotification(key: key); presenter.remove(key: key) } },
            onDrop: {})

        var post = CompoteEnvelope()
        var n = CompoteNotification()
        n.key = "abc"; n.appName = "Messages"; n.title = "Alex"; n.text = "hey"; n.postedAtMs = 1_700_000_000_000
        post.notification = n
        session.route(post)
        expectTrue(await waitUntil { app.recentNotifications.first?.key == "abc" && presenter.presented.contains("abc") })

        var removed = CompoteEnvelope()
        var r = CompoteNotificationRemoved(); r.key = "abc"; removed.notificationRemoved = r
        session.route(removed)
        expectTrue(await waitUntil { app.recentNotifications.isEmpty && presenter.removed.contains("abc") })

        transport.close(); session.end()
    }

    /// Exercises the concrete `UserNotificationMirror` against the real (host-app-hosted)
    /// `UNUserNotificationCenter`: present/remove/removeAllMirrored/requestAuthorization all run
    /// fire-and-forget, so they execute regardless of the authorization outcome (banners may or may not
    /// actually deliver in the test host — the code paths are what we cover).
    func testUserNotificationMirrorLifecycle() {
        let mirror = UserNotificationMirror()
        mirror.onDismiss = { _ in }
        mirror.requestAuthorization()
        mirror.requestAuthorization()   // idempotent (once-flag)
        mirror.present(MirroredNotification(key: "u1", app: "Messages", title: "Alex", text: "hi", time: Date()))
        mirror.present(MirroredNotification(key: "u2", app: "Gmail", title: "", text: "body", time: Date()))
        mirror.remove(key: "u1")
        mirror.removeAllMirrored()
        mirror.removeAllMirrored()   // nothing left ⇒ early return
    }

    /// M-P2-2 regression: the prior-run purge selects delivered banners by OUR mirror category (so a
    /// relaunch's sweep catches banners left behind when `postedKeys` is empty), and never touches
    /// other apps' notifications.
    func testMirroredIdentifierSelectionScopedToOurCategory() {
        let delivered: [(identifier: String, category: String)] = [
            ("prior-sms-1", UserNotificationMirror.categoryID),   // left over from a previous run
            ("prior-2fa-2", UserNotificationMirror.categoryID),
            ("calendar-x", "com.apple.calendar"),                 // unrelated app — must NOT be purged
            ("no-category", "")
        ]
        let ids = UserNotificationMirror.mirroredIdentifiers(in: delivered)
        XCTAssertEqual(Set(ids), ["prior-sms-1", "prior-2fa-2"])
        XCTAssertFalse(ids.contains("calendar-x"))
        XCTAssertTrue(UserNotificationMirror.mirroredIdentifiers(in: []).isEmpty)
    }

    func testNotificationWithoutPostedAtUsesArrivalTime() async {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications])
        let transport = QueueFrameTransport(frames: [], eofWhenDrained: false)
        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil), sendHeartbeat: false,
            onBattery: { _ in },
            onNotification: { n in Task { @MainActor in app.noteNotification(n) } },
            onDrop: {})
        var post = CompoteEnvelope()
        var n = CompoteNotification(); n.key = "k"; n.appName = "A"; n.title = ""; n.text = ""   // postedAtMs unset
        post.notification = n
        session.route(post)
        let ok = await waitUntil { app.recentNotifications.first?.key == "k" }
        XCTAssertTrue(ok)
        XCTAssertGreaterThan(app.recentNotifications.first?.time.timeIntervalSince1970 ?? 0, 0)
        transport.close(); session.end()
    }
}
