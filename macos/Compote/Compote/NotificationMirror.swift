import Foundation
import UserNotifications

/// Abstracts native macOS notification presentation so the live routing stays testable headless: a
/// `UNUserNotificationCenter` may not deliver — or even initialize — without a fully hosted app, so
/// the self-test injects a recording fake. The production implementation is `UserNotificationMirror`.
///
/// Not `@MainActor`: the underlying `UNUserNotificationCenter` is thread-safe and the delegate
/// callbacks arrive off-main, so `onDismiss` is `@Sendable` and hops to the main actor at the call
/// site. The app calls `present`/`remove`/`requestAuthorization` from the main actor.
protocol NotificationPresenting: AnyObject {
    /// Invoked when the user dismisses a mirrored notification on the Mac (swipe-away or a dismiss
    /// action). The app forwards this to the phone as a `NotificationAction{DISMISS}`.
    var onDismiss: (@Sendable (String) -> Void)? { get set }
    /// Ask for macOS notification authorization (idempotent — the system only ever prompts once).
    func requestAuthorization()
    /// Post or update the native notification mirroring this item (keyed by `key`).
    func present(_ notification: MirroredNotification)
    /// Remove any delivered and pending native notification for this key.
    func remove(key: String)
    /// Purge EVERY delivered/pending native notification this presenter has posted — the privacy
    /// sweep on notifications-capability-off / forget / fresh connect. Scoped strictly to the
    /// mirrored identifiers (never touches unrelated apps' notifications).
    func removeAllMirrored()
}

/// Bridges mirrored phone notifications to macOS Notification Center via `UNUserNotificationCenter`,
/// and reports Mac-side dismissals back so the phone can cancel the original. Content lives only in
/// the transient `UNNotificationRequest` — nothing is logged or persisted (privacy: the body may be
/// an SMS / 2FA / message preview).
///
/// `@unchecked Sendable`: the only mutable state (`onDismiss`, the once-flag) is guarded by `lock`;
/// everything else is the thread-safe `UNUserNotificationCenter`.
final class UserNotificationMirror: NSObject, NotificationPresenting, UNUserNotificationCenterDelegate,
                                    @unchecked Sendable {
    private let center = UNUserNotificationCenter.current()
    /// Category with a custom dismiss action so a swipe-away is reported to the delegate. Internal so
    /// the prior-run purge selection (`mirroredIdentifiers`) is unit-testable.
    static let categoryID = "app.compote.mirror"

    private let lock = NSLock()
    private var _onDismiss: (@Sendable (String) -> Void)?
    private var authRequested = false
    /// Identifiers we've posted, so `removeAllMirrored()` can purge exactly our banners (and nothing
    /// else) from Notification Center. Guarded by `lock`.
    private var postedKeys: Set<String> = []

    var onDismiss: (@Sendable (String) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onDismiss }
        set { lock.lock(); _onDismiss = newValue; lock.unlock() }
    }

    override init() {
        super.init()
        center.delegate = self
        let category = UNNotificationCategory(identifier: Self.categoryID, actions: [],
                                              intentIdentifiers: [], options: [.customDismissAction])
        center.setNotificationCategories([category])
    }

    func requestAuthorization() {
        lock.lock()
        if authRequested { lock.unlock(); return }
        authRequested = true
        lock.unlock()
        // A denial simply means no banners — the in-app recent list still shows (never crash).
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func present(_ notification: MirroredNotification) {
        requestAuthorization()   // lazily ensure we've asked at least once by the first mirror.
        let content = UNMutableNotificationContent()
        // Title/body/app — never logged. Fall back to the app label when there's no title.
        content.title = notification.title.isEmpty ? notification.app : notification.title
        content.body = notification.text
        if !notification.title.isEmpty && !notification.app.isEmpty { content.subtitle = notification.app }
        content.threadIdentifier = notification.app
        content.categoryIdentifier = Self.categoryID
        lock.lock(); postedKeys.insert(notification.key); lock.unlock()
        let request = UNNotificationRequest(identifier: notification.key, content: content, trigger: nil)
        center.add(request)   // fire-and-forget; a denied authorization simply no-ops.
    }

    func remove(key: String) {
        lock.lock(); postedKeys.remove(key); lock.unlock()
        center.removeDeliveredNotifications(withIdentifiers: [key])
        center.removePendingNotificationRequests(withIdentifiers: [key])
    }

    func removeAllMirrored() {
        lock.lock()
        let keys = Array(postedKeys)
        postedKeys.removeAll()
        lock.unlock()
        // Keys posted THIS run: remove immediately (covers pending, not-yet-delivered requests too).
        if !keys.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: keys)
            center.removePendingNotificationRequests(withIdentifiers: keys)
        }
        // M-P2-2: after a relaunch `postedKeys` is empty, so the in-memory sweep above misses banners a
        // PRIOR run left in Notification Center — leaving SMS/2FA previews visible and contradicting the
        // "disable/forget purges mirrored content" invariant. Enumerate the delivered notifications and
        // drop every one carrying OUR mirror category (scoped strictly to our identifier — never touches
        // other apps' notifications).
        center.getDeliveredNotifications { delivered in
            let ids = Self.mirroredIdentifiers(in: delivered.map {
                ($0.request.identifier, $0.request.content.categoryIdentifier)
            })
            guard !ids.isEmpty else { return }
            self.center.removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    /// Selects, from a list of `(identifier, categoryIdentifier)` pairs (as read off delivered
    /// notifications), exactly the identifiers that belong to OUR mirror category. Pure + `static` so
    /// the prior-run purge selection is unit-testable without a live `UNUserNotificationCenter`.
    static func mirroredIdentifiers(in delivered: [(identifier: String, category: String)]) -> [String] {
        delivered.filter { $0.category == categoryID }.map(\.identifier)
    }

    // MARK: - UNUserNotificationCenterDelegate (called off-main)

    /// Show banners even while Compote is frontmost.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    /// A tap or a swipe-away on a mirrored banner → tell the phone to cancel the original. Only the
    /// `Sendable` identifier + action id cross the isolation boundary (never the response object).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let key = response.notification.request.identifier
        let action = response.actionIdentifier
        if action == UNNotificationDismissActionIdentifier
            || action == UNNotificationDefaultActionIdentifier {
            onDismiss?(key)
        }
    }
}
