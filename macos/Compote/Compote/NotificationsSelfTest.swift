#if DEBUG
import Foundation
import AppKit
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--notifications-selftest`) verification of the notification-mirroring plumbing
/// (Task 3): the in-memory recent list is capability-gated + bounded + deduped; `LiveSession.route`
/// turns an inbound `Notification` into a listed + posted mirror and a `NotificationRemoved` drops it;
/// and a Mac-side dismiss emits a `NotificationAction{DISMISS}` on the wire.
///
/// A `UNUserNotificationCenter` may not deliver in a headless self-test, so the "post attempted"
/// assertion goes through an injected recording `NotificationPresenting` fake rather than the real
/// Notification Center — the model/list + the emitted action are asserted directly. The SAME
/// `LiveSession.route` the production channel runs is exercised over an in-memory transport.
///
/// Compiled out of Release; never runs in a normal launch (mirrors `ConnectedSelfTest`).
enum NotificationsSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--notifications-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        gatingUnit()
        listUnit()
        clearPurgesNativeCenter()
        await routeAndPost()
        await dismissRoundTrip()
        NSLog("COMPOTE_NOTIFICATIONS_SELFTEST=DONE")
    }

    // MARK: - A2) Privacy sweep: clearing the list purges delivered NC banners (off / forget / reset)

    @MainActor private static func clearPurgesNativeCenter() {
        let app = AppState()
        let presenter = FakePresenter()
        // The exact wiring OnboardingModel installs: a list clear → purge our NC banners.
        app.onMirroredNotificationsCleared = { presenter.removeAllMirrored() }

        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])
        app.noteNotification(sample(key: "k1"))
        presenter.present(sample(key: "k1"))   // mirror the native post the app would make

        // Capability toggled OFF → list cleared AND the presenter purged.
        app.updateEnabledCapabilities([Capability.battery, Capability.ping])
        check("clear.purge-on-capability-off", presenter.removeAllMirroredCount == 1)
        check("clear.list-empty-on-off", app.recentNotifications.isEmpty)

        // Forget → another purge.
        app.peerForgotten()
        check("clear.purge-on-forget", presenter.removeAllMirroredCount == 2)

        // Fresh connect (resets the list) → another purge.
        app.peerConnected(ConnectedDevice(name: "Pixel 8", manufacturer: "Google", model: "Pixel 8",
                                          capabilities: [Capability.battery, Capability.ping]))
        check("clear.purge-on-fresh-connect", presenter.removeAllMirroredCount == 3)
    }

    // MARK: - A) Capability gating: nothing retained/shown when notifications is off

    @MainActor private static func gatingUnit() {
        let app = AppState()
        app.setConnectedDemo(live: true)   // handshake caps only — no CapabilityUpdate yet
        check("gate.off-by-default", !app.notificationsEnabled)

        // A notification arriving while the capability is off is dropped (nothing shown).
        app.noteNotification(sample(key: "k1"))
        check("gate.ignored-when-off", app.recentNotifications.isEmpty)

        // The phone enables notifications → now retained.
        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])
        check("gate.on-after-update", app.notificationsEnabled)
        app.noteNotification(sample(key: "k1"))
        check("gate.added-when-on", app.recentNotifications.count == 1)

        // The phone disables it again → content is dropped immediately (privacy).
        app.updateEnabledCapabilities([Capability.battery, Capability.ping])
        check("gate.cleared-when-disabled", app.recentNotifications.isEmpty && !app.notificationsEnabled)
    }

    // MARK: - B) In-memory list: bound + most-recent-first + dedupe/update + remove

    @MainActor private static func listUnit() {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications])

        for i in 0..<25 {
            app.noteNotification(MirroredNotification(key: "k\(i)", app: "App", title: "T\(i)",
                text: "x", time: Date().addingTimeInterval(Double(i))))
        }
        check("list.bounded", app.recentNotifications.count == AppState.maxRecentNotifications)
        check("list.most-recent-first", app.recentNotifications.first?.key == "k24")

        // Re-posting a key updates in place (no duplicate) and moves it to the front.
        app.noteNotification(MirroredNotification(key: "k10", app: "App", title: "updated",
            text: "x", time: Date()))
        check("list.dedupe", app.recentNotifications.filter { $0.key == "k10" }.count == 1)
        check("list.update-moves-front", app.recentNotifications.first?.key == "k10")

        app.removeNotification(key: "k10")
        check("list.remove", !app.recentNotifications.contains { $0.key == "k10" })
    }

    // MARK: - C) Live route: Notification → listed + posted; NotificationRemoved → dropped

    @MainActor private static func routeAndPost() async {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])

        let presenter = FakePresenter()
        let transport = BlockingFrameTransport()
        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil),
            sendHeartbeat: false,
            onBattery: { _ in },
            onNotification: { n in Task { @MainActor in app.noteNotification(n); presenter.present(n) } },
            onNotificationRemoved: { key in
                Task { @MainActor in app.removeNotification(key: key); presenter.remove(key: key) }
            },
            onDrop: {})

        var post = CompoteEnvelope()
        var n = CompoteNotification()
        n.key = "abc"; n.appName = "Messages"; n.title = "Alex"; n.text = "hey"
        n.postedAtMs = 1_700_000_000_000
        post.notification = n
        session.route(post)

        let listed = await waitFor {
            app.recentNotifications.first?.key == "abc" && presenter.presented.contains("abc")
        }
        check("route.notification-listed", app.recentNotifications.first?.key == "abc")
        check("route.notification-posted", presenter.presented.contains("abc"))
        _ = listed

        var removed = CompoteEnvelope()
        var r = CompoteNotificationRemoved(); r.key = "abc"
        removed.notificationRemoved = r
        session.route(removed)

        let dropped = await waitFor {
            app.recentNotifications.isEmpty && presenter.removed.contains("abc")
        }
        check("route.removed-drops-list", app.recentNotifications.isEmpty)
        check("route.removed-removes-native", presenter.removed.contains("abc"))
        _ = dropped

        transport.close()
        session.end()
    }

    // MARK: - D) Dismiss round-trip: a Mac dismiss emits NotificationAction{key, DISMISS}

    @MainActor private static func dismissRoundTrip() async {
        let transport = BlockingFrameTransport()
        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil),
            sendHeartbeat: false,
            onBattery: { _ in },
            onDrop: {})

        session.dismissNotification(key: "xyz")
        let actions = transport.writtenNotificationActions
        check("dismiss.emits-one-action", actions.count == 1)
        check("dismiss.action-key", actions.first?.key == "xyz")
        check("dismiss.action-is-dismiss", actions.first?.action == .dismiss)

        transport.close()
        session.end()
    }

    // MARK: - helpers

    private static func sample(key: String) -> MirroredNotification {
        MirroredNotification(key: key, app: "Messages", title: "Alex", text: "hi", time: Date())
    }

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_NOTIFICATIONS_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }

    @MainActor private static func waitFor(_ predicate: @escaping () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}

/// Recording `NotificationPresenting` fake: captures presented / removed keys instead of touching the
/// real (headless-unreliable) `UNUserNotificationCenter`. `@unchecked Sendable` — all state behind a lock.
private final class FakePresenter: NotificationPresenting, @unchecked Sendable {
    private let lock = NSLock()
    private var _presented: [String] = []
    private var _removed: [String] = []
    private var _removeAllMirroredCount = 0
    var onDismiss: (@Sendable (String) -> Void)?

    func requestAuthorization() {}
    func present(_ notification: MirroredNotification) {
        lock.lock(); _presented.append(notification.key); lock.unlock()
    }
    func remove(key: String) { lock.lock(); _removed.append(key); lock.unlock() }
    func removeAllMirrored() { lock.lock(); _removeAllMirroredCount += 1; lock.unlock() }

    var presented: [String] { lock.lock(); defer { lock.unlock() }; return _presented }
    var removed: [String] { lock.lock(); defer { lock.unlock() }; return _removed }
    var removeAllMirroredCount: Int { lock.lock(); defer { lock.unlock() }; return _removeAllMirroredCount }
}

/// In-memory `FrameTransport` that BLOCKS `readFrame` (no queued frames) until `close()`, so the
/// session's read loop stays parked while the test drives `route(_:)` / `dismissNotification(_:)`
/// directly and inspects the written frames. Mirrors a live, open socket with no inbound traffic.
private final class BlockingFrameTransport: FrameTransport, @unchecked Sendable {
    private let cond = NSCondition()
    private var writes: [CompoteEnvelope] = []
    private var closed = false

    func writeFrame(_ env: CompoteEnvelope) throws {
        cond.lock(); writes.append(env); cond.unlock()
    }

    func readFrame() throws -> CompoteEnvelope? {
        cond.lock(); defer { cond.unlock() }
        while !closed { cond.wait() }
        return nil   // clean EOF once closed
    }

    func close() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }

    /// Every `NotificationAction` this transport was asked to write, in order.
    var writtenNotificationActions: [CompoteNotificationAction] {
        cond.lock(); defer { cond.unlock() }
        return writes.compactMap { env in
            if case .notificationAction(let a) = env.body { return a }
            return nil
        }
    }
}
#endif
