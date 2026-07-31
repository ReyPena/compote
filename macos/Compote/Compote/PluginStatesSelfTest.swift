#if DEBUG
import Foundation
import AppKit
import CompoteProtocol

/// Argument-gated (`--plugin-states-selftest`) verification of the P1/P2 UX state-completeness work:
///   1. `PluginContentState.resolve` distinguishes denied vs loading vs empty vs content (and denied
///      takes precedence) — the branch the plugin windows use so an off capability reads as "turn it
///      on", never a blank "no data" list.
///   2. `LinkFreshness` maps the connection state to live / reconnecting / degraded / offline with the
///      right stale/banner/tint semantics — so mirrored data is never silently trusted as current.
///   3. `SmsPrivacy` masks a one-time-code / verification body in the conversation-LIST snippet
///      (heuristic) while leaving ordinary messages untouched.
///   4. `PhotoDay` / `PhotoGalleryModel.sections` group the grid into date sections with sane headers,
///      and each `PhotoGridItem` exposes a save-capable id (the Photos save/date affordance data).
///   5. A freshly-mirrored notification is `unread` (the attention pip) and `markNotificationsRead`
///      clears it.
///
/// Pure/model-level assertions (no SwiftUI), mirroring `ConnectedSelfTest`. Compiled out of Release;
/// never runs in a normal launch. NEVER logs message bodies.
enum PluginStatesSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--plugin-states-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() {
        contentStateUnit()
        pluginModelStateUnit()
        linkFreshnessUnit()
        otpMaskingUnit()
        photosDateUnit()
        notificationPipUnit()
        NSLog("COMPOTE_PLUGIN_STATES_SELFTEST=DONE")
    }

    // MARK: - 1) denied vs loading vs empty vs content (+ denied precedence)

    @MainActor private static func contentStateUnit() {
        check("state.denied-when-off",
              PluginContentState.resolve(enabled: false, loading: false, hasData: false) == .denied)
        check("state.denied-precedes-loading",
              PluginContentState.resolve(enabled: false, loading: true, hasData: false) == .denied)
        check("state.loading",
              PluginContentState.resolve(enabled: true, loading: true, hasData: false) == .loading)
        check("state.empty",
              PluginContentState.resolve(enabled: true, loading: false, hasData: false) == .empty)
        check("state.content",
              PluginContentState.resolve(enabled: true, loading: false, hasData: true) == .content)
        // Content wins over a stale loading flag once data is present.
        check("state.content-over-loading",
              PluginContentState.resolve(enabled: true, loading: true, hasData: true) == .content)
    }

    // MARK: - 1b) the plugin models drive the branch: pristine (off) → denied, demo → content

    @MainActor private static func pluginModelStateUnit() {
        let messages = MessagesModel()
        check("messages.pristine-denied", state(for: messages) == .denied)
        messages.setEnabled(true)
        check("messages.enabled-empty", state(for: messages) == .empty)
        messages.setDemo()
        check("messages.demo-content", state(for: messages) == .content)
        messages.setEnabled(false)
        check("messages.off-clears-to-denied", state(for: messages) == .denied)

        let photos = PhotoGalleryModel()
        check("photos.pristine-denied",
              PluginContentState.resolve(enabled: photos.enabled, loading: photos.isLoadingPage,
                                         hasData: !photos.items.isEmpty) == .denied)
        photos.setDemo()
        check("photos.demo-content",
              PluginContentState.resolve(enabled: photos.enabled, loading: photos.isLoadingPage,
                                         hasData: !photos.items.isEmpty) == .content)

        // Contacts uses `!enabled` as its denied condition (mid-search-safe).
        check("contacts.pristine-denied", ContactsModel().enabled == false)
        let contacts = ContactsModel(); contacts.setDemo()
        check("contacts.demo-enabled", contacts.enabled == true)
    }

    @MainActor private static func state(for m: MessagesModel) -> PluginContentState {
        PluginContentState.resolve(enabled: m.enabled, loading: m.isLoadingConversations,
                                   hasData: !m.conversations.isEmpty)
    }

    // MARK: - 2) LinkFreshness: live / reconnecting / degraded / offline

    @MainActor private static func linkFreshnessUnit() {
        check("fresh.live", LinkFreshness(.connected) == .live)
        check("fresh.reconnecting", LinkFreshness(.connecting) == .reconnecting)
        check("fresh.degraded", LinkFreshness(.degraded) == .degraded)
        check("fresh.offline-paired", LinkFreshness(.pairedOffline) == .offline)
        check("fresh.offline-unpaired", LinkFreshness(.unpaired) == .offline)

        // Live: no banner, not stale. Reconnecting/offline: banner + stale. Degraded: banner, NOT stale.
        check("fresh.live-fresh", !LinkFreshness.live.isStale && !LinkFreshness.live.showsBanner)
        check("fresh.reconnecting-stale", LinkFreshness.reconnecting.isStale && LinkFreshness.reconnecting.showsBanner)
        check("fresh.offline-stale", LinkFreshness.offline.isStale && LinkFreshness.offline.showsBanner)
        check("fresh.degraded-not-stale", !LinkFreshness.degraded.isStale && LinkFreshness.degraded.showsBanner)

        // Amber for reconnecting/degraded, gray for offline, green for live — each distinct.
        check("fresh.reconnecting-amber", LinkFreshness.reconnecting.tint == Compote.Palette.statusAmber)
        check("fresh.offline-gray", LinkFreshness.offline.tint == Compote.Palette.statusOffline)
        check("fresh.live-green", LinkFreshness.live.tint == Compote.Palette.statusConnected)
        check("fresh.detail-nonempty", !LinkFreshness.offline.bannerDetail(peerName: "Pixel 8").isEmpty)
    }

    // MARK: - 3) OTP masking heuristic (list snippet only)

    @MainActor private static func otpMaskingUnit() {
        // Positive: keyword + digit run, and short digit-heavy bodies.
        check("otp.verification", SmsPrivacy.isLikelyOTP("Your verification code is 481920. Do not share it."))
        check("otp.g-code", SmsPrivacy.isLikelyOTP("G-483920"))
        check("otp.bare-digits", SmsPrivacy.isLikelyOTP("572013"))
        check("otp.passcode", SmsPrivacy.isLikelyOTP("Your passcode: 8842"))

        // Negative: ordinary conversation, and a phone number / long id shouldn't trip it.
        check("otp.plain-ignored", !SmsPrivacy.isLikelyOTP("Are we still on for lunch tomorrow?"))
        check("otp.name-ignored", !SmsPrivacy.isLikelyOTP("Call me when you get a chance"))
        check("otp.phone-ignored", !SmsPrivacy.isLikelyOTP("Reach me at +1 (415) 555 0142 anytime, thanks so much!"))
        check("otp.empty-ignored", !SmsPrivacy.isLikelyOTP(""))

        // Masking replaces the code snippet but keeps a meaningful hint; plain snippets pass through.
        let masked = SmsPrivacy.listSnippet("Your verification code is 481920.")
        check("otp.masked-hides-digits", !masked.contains("481920"))
        check("otp.masked-keeps-hint", masked == "Verification code")
        check("otp.plain-passthrough",
              SmsPrivacy.listSnippet("see you then") == "see you then")
    }

    // MARK: - 4) Photos date sectioning + save-capable ids

    @MainActor private static func photosDateUnit() {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let yesterday = cal.date(byAdding: .day, value: -1, to: today)!
        let older = cal.date(byAdding: .day, value: -40, to: today)!

        func ms(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1000) }

        // Keys group per calendar day; undated items get the sentinel.
        check("photos.daykey-groups",
              PhotoDay.key(forMs: ms(today.addingTimeInterval(3600)))
              == PhotoDay.key(forMs: ms(today.addingTimeInterval(7200))))
        check("photos.daykey-distinct",
              PhotoDay.key(forMs: ms(today)) != PhotoDay.key(forMs: ms(yesterday)))
        check("photos.daykey-undated", PhotoDay.key(forMs: 0) == PhotoDay.undatedKey)

        // Headers read naturally.
        check("photos.label-today", PhotoDay.label(forKey: PhotoDay.key(forMs: ms(today))) == "Today")
        check("photos.label-yesterday",
              PhotoDay.label(forKey: PhotoDay.key(forMs: ms(yesterday))) == "Yesterday")
        check("photos.label-older",
              PhotoDay.label(forKey: PhotoDay.key(forMs: ms(older)))
                != "Today" && PhotoDay.label(forKey: PhotoDay.key(forMs: ms(older))) != "Yesterday")
        check("photos.label-undated", PhotoDay.label(forKey: PhotoDay.undatedKey) == "Date unknown")

        // The model groups the loaded items into sections, order-preserving (newest day first).
        let gallery = PhotoGalleryModel()
        gallery.setEnabled(true)
        var listing = CompotePhotoListingFixture.two(todayMs: ms(today.addingTimeInterval(3600)),
                                                     todayMs2: ms(today.addingTimeInterval(1800)),
                                                     yesterdayMs: ms(yesterday.addingTimeInterval(3600)))
        gallery.applyListing(listing)
        let sections = gallery.sections
        check("photos.two-sections", sections.count == 2)
        check("photos.today-first", sections.first?.label == "Today")
        check("photos.today-two-items", sections.first?.items.count == 2)
        check("photos.yesterday-one-item", sections.last?.items.count == 1)
        // Each cell is save-capable (the download uses the item id; ids are non-empty).
        check("photos.items-save-capable", gallery.items.allSatisfy { !$0.id.isEmpty })
        _ = listing
    }

    // MARK: - 5) Notification attention pip (unread) + read clearing

    @MainActor private static func notificationPipUnit() {
        let app = AppState()
        app.setConnectedDemo(live: true)
        app.updateEnabledCapabilities([Capability.notifications, Capability.battery, Capability.ping])

        app.noteNotification(MirroredNotification(key: "p1", app: "Messages", title: "Alex",
                                                  text: "hey", time: Date()))
        check("pip.new-is-unread", app.recentNotifications.first?.unread == true)
        check("pip.unread-count", app.unreadNotificationCount == 1)

        // Viewing the hub clears the pip; content is untouched.
        app.markNotificationsRead()
        check("pip.read-clears", app.recentNotifications.first?.unread == false)
        check("pip.count-zero", app.unreadNotificationCount == 0)
        check("pip.content-kept", app.recentNotifications.count == 1)
    }

    // MARK: - helpers

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_PLUGIN_STATES_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }
}

/// Minimal photo-listing fixture for the date-sectioning assertion (no wire round-trip needed).
private enum CompotePhotoListingFixture {
    static func two(todayMs: Int64, todayMs2: Int64, yesterdayMs: Int64) -> CompotePhotoListing {
        var listing = CompotePhotoListing()
        listing.items = [
            item(id: "t1", ms: todayMs),
            item(id: "t2", ms: todayMs2),
            item(id: "y1", ms: yesterdayMs),
        ]
        listing.nextCursor = ""
        return listing
    }

    private static func item(id: String, ms: Int64) -> CompotePhotoItem {
        var p = CompotePhotoItem()
        p.id = id; p.name = "\(id).jpg"; p.takenAtMs = ms; p.size = 1_000_000
        p.mime = "image/jpeg"; p.width = 4032; p.height = 3024
        return p
    }
}
#endif
