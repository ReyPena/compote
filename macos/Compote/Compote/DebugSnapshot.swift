#if DEBUG
import SwiftUI
import AppKit
import CompoteTransport

/// Debug-only, argument-gated verification helper (`--snapshot`). `screencapture`
/// requires Screen Recording TCC (not granted to the automation host), so for
/// autonomous verification we (a) snapshot the app's OWN onboarding window via
/// `cacheDisplay` — which needs no Screen Recording entitlement because an app
/// may always render its own window — and (b) render faithful SwiftUI previews of
/// the menu + per-state indicator legend via `ImageRenderer`. Output goes to the
/// sandbox-writable container tmp (paths logged), then the harness copies it out.
/// Compiled out of Release builds; never runs in a normal launch.
enum DebugSnapshot {
    nonisolated static func runIfRequested() {
        if CommandLine.arguments.contains("--polish-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                performPolish()
            }
            return
        }
        if CommandLine.arguments.contains("--connected-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                performConnected()
            }
            return
        }
        if CommandLine.arguments.contains("--reconnecting-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                performReconnecting()
            }
            return
        }
        if CommandLine.arguments.contains("--usb-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                performUsb()
            }
            return
        }
        if CommandLine.arguments.contains("--shares-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                performShares()
            }
            return
        }
        if CommandLine.arguments.contains("--notifications-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                performNotifications()
            }
            return
        }
        if CommandLine.arguments.contains("--files-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                performFiles()
            }
            return
        }
        if CommandLine.arguments.contains("--photos-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                performPhotos()
            }
            return
        }
        if CommandLine.arguments.contains("--messages-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                performMessages()
            }
            return
        }
        if CommandLine.arguments.contains("--contacts-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                performContacts()
            }
            return
        }
        if CommandLine.arguments.contains("--empty-plugin-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                performEmptyPlugin()
            }
            return
        }
        if CommandLine.arguments.contains("--denied-plugin-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                performDeniedPlugin()
            }
            return
        }
        if CommandLine.arguments.contains("--updater-snapshot") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                performUpdater()
            }
            return
        }
        guard CommandLine.arguments.contains("--snapshot") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            perform()
        }
    }

    /// Visual-polish deliverable renders: onboarding M1, show-code M3, S1′ confirm,
    /// M6 success (seam-less), the menu, and Settings › Appearance — each in BOTH
    /// light and dark. Uses the `.regularMaterial` glass fallback (ImageRenderer
    /// composites it faithfully) and snapshot mode (no focus bar).
    @MainActor private static func performPolish() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_POLISH_DIR=%@", out.path)

        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"

            // M1 — onboarding welcome.
            let m1 = OnboardingModel(); m1.step = .welcome
            renderPolish(OnboardingView().environment(m1), 760, 660, scheme,
                         to: out.appendingPathComponent("task-b-macos-m1-onboarding-\(tag).png"))

            // M3 — show code (Fraunces title, JetBrains Mono SAS, opaque QR/SAS).
            let m3 = OnboardingModel(); m3.step = .showCode; m3.regenerate()
            renderPolish(OnboardingView().environment(m3), 760, 900, scheme,
                         to: out.appendingPathComponent("task-b-macos-m3-showcode-\(tag).png"))

            // S1′-b — responder confirm (codes match).
            renderPolishPairing(.awaitingLocalConfirm(sas: "822 646", peer: "Pixel 8"),
                                760, 720, scheme,
                                to: out.appendingPathComponent("task-b-macos-s1-confirm-\(tag).png"))

            // M6 — pairing success (seam-less; green check + neutral glass).
            renderPolishPairing(.success(peer: "Pixel 8", fileVaultOff: false),
                                760, 720, scheme,
                                to: out.appendingPathComponent("task-b-macos-m6-success-\(tag).png"))

            // MenuBarExtra menu (Connected).
            renderPolish(MenuPreviewView(state: .connected, peer: "Pixel 8"), 320, 300, scheme,
                         to: out.appendingPathComponent("task-b-macos-menu-\(tag).png"))

            // Settings › Appearance (Light / Dark / System control). A faithful still
            // of the settings content — the live `Form(.grouped)` needs a hosting
            // window and does not composite through the offscreen ImageRenderer.
            renderPolish(SettingsPreviewView(appearance: .system), 520, 380, scheme,
                         to: out.appendingPathComponent("task-b-macos-settings-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// Connected home screen deliverable renders (Task 3): the live Connected screen in light + dark
    /// driven by a representative `AppState` (Rey's Pixel 8 / Google Pixel 8 / 76% charging /
    /// connected), plus a faithful still of the Disconnect confirmation dialog (a real
    /// `.confirmationDialog` needs a hosting window and won't composite offscreen).
    @MainActor private static func performConnected() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_CONNECTED_DIR=%@", out.path)

        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"
            let app = AppState(); app.setConnectedDemo(live: true)
            // A fully-shared hub: the phone shares Messages/Photos/Contacts/Files (each an Active,
            // tappable entry-point row with a chevron), plus Clipboard (static "Active"); Notifications
            // stays Off with its "Ask to enable" control — exercising all three row treatments at once.
            app.updateEnabledCapabilities([Capability.battery, Capability.ping, Capability.clipboard,
                                           Capability.messages, Capability.photos, Capability.contacts,
                                           Capability.files])
            renderPolish(connectedHub(app), 760, 1760, scheme,
                         to: out.appendingPathComponent("connected-macos-\(tag).png"))
        }

        // Disconnect confirmation dialog (light) — faithful still.
        let app = AppState(); app.setConnectedDemo(live: true)
        let confirm = PairingBackdrop {
            DisconnectConfirmPreview().environment(app)
        }
        renderPolish(confirm, 760, 900, .light,
                     to: out.appendingPathComponent("connected-macos-disconnect-confirm.png"))

        NSApp.terminate(nil)
    }

    /// Steady-state deliverable render (this sub-project): the Connected screen for a *remembered*
    /// device that hasn't re-linked yet — "<name> · offline" with the **Reconnect** affordance — in
    /// light + dark. Driven by an `AppState` in the paired-offline state (device known, session not
    /// live), exactly the state a relaunch settles into if the pinned peer isn't nearby.
    @MainActor private static func performReconnecting() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_RECONNECTING_DIR=%@", out.path)
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"

            // Primary: the RECONNECTING hub (P1 item 9 / item 2) — amber "Reconnecting…" banner, dimmed
            // battery, "Reconnect to open" plugin rows, and the mirrored notifications marked "Last
            // synced" (stale) so a non-technical user never trusts them as current.
            let reconnecting = AppState(); reconnecting.setReconnectingDemo()
            renderPolish(connectedHub(reconnecting), 760, 1180, scheme,
                         to: out.appendingPathComponent("reconnecting-macos-\(tag).png"))

            // Variant: the paired-OFFLINE hub — gray "Offline" banner + the Reconnect affordance.
            let offline = AppState(); offline.setConnectedDemo(live: false)
            renderPolish(connectedHub(offline), 760, 900, scheme,
                         to: out.appendingPathComponent("reconnecting-macos-offline-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// USB-tethering deliverable render (`feat/usb`): the Connected screen for a live peer connected
    /// **over USB** — the subtle "over USB" transport badge beside the status pill — in light + dark.
    @MainActor private static func performUsb() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_USB_DIR=%@", out.path)
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"
            let app = AppState(); app.setUsbDemo(live: true)
            let view = connectedHub(app)
            renderPolish(view, 760, 900, scheme,
                         to: out.appendingPathComponent("usb-macos-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// Task-3 deliverable render: the interactive "What your phone shares" panel driven by a live
    /// `CapabilityUpdate` demo — Battery/Connection health/Notifications/Clipboard Active, Messages
    /// freshly "Asked", the rest Off with an "Ask to enable" control — in light + dark.
    @MainActor private static func performShares() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_SHARES_DIR=%@", out.path)
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"
            let app = AppState(); app.setSharesDemo(live: true)
            let view = connectedHub(app)
            renderPolish(view, 760, 980, scheme,
                         to: out.appendingPathComponent("shares-panel-macos-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// Notifications deliverable render (Task 3): the Connected screen with the "Recent notifications"
    /// section populated by a `setNotificationsDemo` `AppState` (notifications live-enabled + a few
    /// mirrored items), in light + dark.
    @MainActor private static func performNotifications() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_NOTIFICATIONS_DIR=%@", out.path)
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"
            let app = AppState(); app.setNotificationsDemo(live: true)
            let view = connectedHub(app)
            renderPolish(view, 760, 1120, scheme,
                         to: out.appendingPathComponent("notifications-macos-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// Task-3 (files) deliverable render: the Connected screen with the `files` capability live — the
    /// primary pair shows an in-progress incoming transfer (name + progress bar + Cancel), and a
    /// `-dropzone` variant shows the idle Finder drop zone + "Send file…". Light + dark.
    @MainActor private static func performFiles() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_FILES_DIR=%@", out.path)
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"

            // Primary: an in-progress transfer.
            let busy = AppState(); busy.setFilesDemo(live: true)
            renderPolish(connectedHub(busy), 760, 1060, scheme,
                         to: out.appendingPathComponent("files-macos-\(tag).png"))

            // Variant: the idle drop zone (files enabled, no active transfer).
            let idle = AppState(); idle.setConnectedDemo(live: true)
            idle.updateEnabledCapabilities([Capability.battery, Capability.ping, Capability.files])
            renderPolish(connectedHub(idle), 760, 1020, scheme,
                         to: out.appendingPathComponent("files-macos-dropzone-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// Photos deliverable render (Task 3): the gallery grid — a lazy thumbnail grid (newest-first)
    /// driven by a demo `PhotoGalleryModel` (decoded JPEG thumbnails + a video badge/duration), in
    /// light + dark. The full-screen browser is rendered directly (the live app reaches it via the
    /// Connected screen's Photos panel → a sheet, which needs a hosting window to composite).
    @MainActor private static func performPhotos() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_PHOTOS_DIR=%@", out.path)
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"
            let gallery = PhotoGalleryModel(); gallery.setDemo()
            let view = PhotoGalleryView(peerName: "Rey's Pixel 8")
                .environment(gallery)
            renderPolish(view, 760, 720, scheme,
                         to: out.appendingPathComponent("photos-macos-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// Messages deliverable render (Task 3): the two-column Messages screen — the conversation list
    /// (name/snippet/time/unread, newest-first) alongside an open thread of SMS chat bubbles (inbound
    /// left / outbound right, one mid-send) with the compose bar — driven by a demo `MessagesModel`, in
    /// light + dark. The full screen is rendered directly (the live app reaches it via the Connected
    /// screen's Messages panel → a sheet, which needs a hosting window to composite). Clearly SMS
    /// (green/neutral bubbles, never the blue "iMessage" style).
    @MainActor private static func performMessages() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_MESSAGES_DIR=%@", out.path)
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"
            let messages = MessagesModel(); messages.setDemo()
            let view = MessagesView(peerName: "Rey's Pixel 8")
                .environment(messages)
            renderPolish(view, 840, 620, scheme,
                         to: out.appendingPathComponent("sms-macos-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// Contacts deliverable render (Task 3): the two-column Contacts browser — a search box over an
    /// alphabetically-sectioned list (monogram/avatar, name, primary number/email) alongside the open
    /// contact's detail (all phones/emails/org, labeled) — driven by a demo `ContactsModel`, in light +
    /// dark. The full screen is rendered directly (the live app reaches it via the Connected screen's
    /// Contacts panel → a sheet, which needs a hosting window to composite). Read-only. Neutral glass.
    @MainActor private static func performContacts() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_CONTACTS_DIR=%@", out.path)
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"
            let contacts = ContactsModel(); contacts.setDemo()
            let view = ContactsView(peerName: "Rey's Pixel 8")
                .environment(contacts)
            renderPolish(view, 840, 620, scheme,
                         to: out.appendingPathComponent("contacts-macos-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// "Check for Updates" deliverable render (`feat/release-prep`): the About row's honest
    /// status line in each state — up-to-date, update-available, and check-failed — proving
    /// the `UpdateStatusLabel` renders. Simple HStack/Label content composites faithfully via
    /// ImageRenderer (unlike the live `Form(.grouped)`, which needs a hosting window).
    @MainActor private static func performUpdater() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_UPDATER_DIR=%@", out.path)
        let url = URL(string: "https://github.com/compote-app/compote/releases/latest")!
        let states: [(String, UpdateChecker.State)] = [
            ("uptodate", .upToDate(current: "0.1.0")),
            ("available", .updateAvailable(latest: "0.2.0", url: url)),
            ("failed", .failed("Couldn't reach the update server. Check your connection and try again.")),
        ]
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"
            let view = VStack(alignment: .leading, spacing: 16) {
                Text("Check for Updates — states").font(.headline)
                ForEach(states, id: \.0) { name, state in
                    HStack(spacing: 12) {
                        Text(name).font(.system(.caption, design: .monospaced))
                            .frame(width: 90, alignment: .leading).foregroundStyle(.secondary)
                        UpdateStatusLabel(state: state)
                    }
                }
            }
            .padding(24)
            .frame(width: 460, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor))
            renderPolish(view, 460, 220, scheme,
                         to: out.appendingPathComponent("updater-macos-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// Empty-state deliverable render (`feat/ux-p0`): a plugin window with nothing to show yet — the
    /// friendly "No messages yet" empty state (never a blank window). Light + dark. Proves §empty-states.
    @MainActor private static func performEmptyPlugin() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_EMPTY_PLUGIN_DIR=%@", out.path)
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"
            let messages = MessagesModel()   // pristine: no conversations, not loading → empty state
            let view = MessagesView(peerName: "Rey's Pixel 8")
                .environment(messages)
            renderPolish(view, 760, 520, scheme,
                         to: out.appendingPathComponent("plugin-empty-messages-macos-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    /// Denied-state deliverable render (P1 item 9): a plugin window whose capability the phone isn't
    /// sharing — the recovery "Messages are off on your phone — turn it on" state (NOT a blank list),
    /// distinct from the empty state. A pristine (disabled) `MessagesModel` resolves to `.denied`.
    /// Light + dark; plus a Photos-denied variant to evidence the shared `PluginDeniedState` sibling.
    @MainActor private static func performDeniedPlugin() {
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_DENIED_PLUGIN_DIR=%@", out.path)
        for scheme in [ColorScheme.light, .dark] {
            let tag = scheme == .light ? "light" : "dark"

            let messages = MessagesModel()   // pristine: enabled == false → denied recovery state
            renderPolish(MessagesView(peerName: "Rey's Pixel 8").environment(messages), 760, 520, scheme,
                         to: out.appendingPathComponent("plugin-denied-messages-macos-\(tag).png"))

            let photos = PhotoGalleryModel()   // pristine: enabled == false → denied recovery state
            renderPolish(PhotoGalleryView(peerName: "Rey's Pixel 8").environment(photos), 760, 520, scheme,
                         to: out.appendingPathComponent("plugin-denied-photos-macos-\(tag).png"))
        }
        NSApp.terminate(nil)
    }

    @MainActor private static func renderPolishPairing(
        _ phase: PairingPhase, _ w: CGFloat, _ h: CGFloat, _ scheme: ColorScheme, to url: URL
    ) {
        let coordinator = PairingCoordinator(phase: phase)
        let view = PairingBackdrop { PairingView().environment(coordinator) }
            .frame(width: w, height: h)
        renderPolish(view, w, h, scheme, to: url)
    }

    /// Wraps `ConnectedView` for an offscreen still with the plugin models it now declares always
    /// present (Messages/Contacts/Photos) — matching the live app, where OnboardingView injects them —
    /// so no snapshot resolves a missing environment. The models are pristine (never read here: the
    /// hub only touches them on a live tap, which stills don't perform).
    @MainActor private static func connectedHub(_ app: AppState) -> some View {
        PairingBackdrop {
            ConnectedView().environment(app)
                .environment(MessagesModel())
                .environment(ContactsModel())
                .environment(PhotoGalleryModel())
        }
    }

    @MainActor private static func renderPolish(
        _ view: some View, _ w: CGFloat, _ h: CGFloat, _ scheme: ColorScheme, to url: URL
    ) {
        let composed = view
            .frame(width: w, height: h)
            .environment(\.compoteForceMaterialGlass, true)
            .environment(\.compoteSnapshotMode, true)
            .environment(\.colorScheme, scheme)
            .tint(Compote.Palette.ctaTeal)
        render(composed, to: url)
    }

    @MainActor private static func perform() {
        NSApp.activate(ignoringOtherApps: true)
        let out = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        NSLog("COMPOTE_SNAPSHOT_DIR=%@ windows=%d", out.path, NSApp.windows.count)

        // (a) Onboarding shell. Rendered via ImageRenderer because SwiftUI's
        //     Metal-backed window content isn't capturable via `cacheDisplay`,
        //     and `screencapture` needs Screen Recording TCC (unavailable to the
        //     automation host). Two variants:
        //   • -glass: the real macOS-26 `glassEffect` panel (glass material
        //     visible; offscreen ImageRenderer can't composite the foreground
        //     content through it — the live window does).
        //   • (content): the `.regularMaterial` fallback path, which ImageRenderer
        //     renders faithfully incl. all text/controls — shows the actual shell.
        render(OnboardingView().frame(width: 760, height: 620),
               to: out.appendingPathComponent("snap-onboarding-glass.png"))
        render(OnboardingView().frame(width: 760, height: 620)
                    .environment(\.compoteForceMaterialGlass, true),
               to: out.appendingPathComponent("snap-onboarding.png"))

        // Task 2 flow screens (material fallback path — ImageRenderer composites
        // the QR bitmap + all text faithfully; the live window uses real glass).
        let m2 = OnboardingModel(); m2.step = .localNetwork; m2.localNetworkGrant = .denied
        render(OnboardingView().frame(width: 760, height: 760)
                    .environment(\.compoteForceMaterialGlass, true)
                    .environment(m2),
               to: out.appendingPathComponent("task2-m2-localnet.png"))

        let m3 = OnboardingModel(); m3.step = .showCode; m3.regenerate()
        render(OnboardingView().frame(width: 760, height: 860)
                    .environment(\.compoteForceMaterialGlass, true)
                    .environment(m3),
               to: out.appendingPathComponent("task2-m3-showcode.png"))

        verifyQR(m3)

        // Task 3 responder pairing screens. The PairingCoordinator is constructed directly in each
        // target phase (the live app reaches them via the loopback initiator); ImageRenderer then
        // composites the material-glass path faithfully.
        renderPairing(.waitingForPeer(peer: "Pixel 8"), 760, 720,
                      to: out.appendingPathComponent("task3-s1a-waiting.png"))
        renderPairing(.awaitingLocalConfirm(sas: "822 646", peer: "Pixel 8"), 760, 720,
                      to: out.appendingPathComponent("task3-s1b-confirm.png"))
        renderPairing(.success(peer: "Pixel 8", fileVaultOff: true), 760, 720,
                      to: out.appendingPathComponent("task3-m6-success.png"))
        renderPairing(.identityChanged(peer: "Pixel 8"), 760, 640,
                      to: out.appendingPathComponent("task3-mr2-identity.png"))
        render(PairingBackdrop { FileVaultNoticeCard().compoteGlass(cornerRadius: 28) }
                    .frame(width: 620, height: 340)
                    .environment(\.compoteForceMaterialGlass, true),
               to: out.appendingPathComponent("task3-m7-filevault.png"))

        // (b) Faithful menu + indicator-legend renders.
        render(MenuPreviewView(state: .connected, peer: "Pixel 8"),
               to: out.appendingPathComponent("snap-menu.png"))
        render(IndicatorLegendView(), to: out.appendingPathComponent("snap-indicator-legend.png"))

        NSApp.terminate(nil)
    }

    /// Asserts the rendered M3 QR is a REAL code: regenerate → build a bitmap via
    /// CoreImage → decode via CIDetector → round-trip through `QrToken.parse` and
    /// confirm the decoded token/deviceID match what the model built.
    @MainActor private static func verifyQR(_ model: OnboardingModel) {
        guard let image = QRCodeView.generate(model.qrURI),
              let decoded = QRCodeView.decode(image) else {
            NSLog("COMPOTE_QR_VERIFY=FAIL could-not-decode uri=%@", model.qrURI)
            return
        }
        do {
            let parsed = try QrToken.parse(decoded)
            let ok = decoded == model.qrURI
                && parsed.token == model.token
                && parsed.deviceID == (model.identity?.deviceID ?? "")
            NSLog("COMPOTE_QR_VERIFY=%@ decoded=%@ id=%@ port=%d",
                  ok ? "PASS" : "MISMATCH", decoded, parsed.deviceID, parsed.port)
        } catch {
            NSLog("COMPOTE_QR_VERIFY=FAIL parse-error=%@ decoded=%@",
                  String(describing: error), decoded)
        }
    }

    @MainActor private static func renderPairing(_ phase: PairingPhase, _ w: CGFloat, _ h: CGFloat, to url: URL) {
        let coordinator = PairingCoordinator(phase: phase)
        let view = PairingBackdrop { PairingView().environment(coordinator) }
            .frame(width: w, height: h)
            .environment(\.compoteForceMaterialGlass, true)
            .environment(\.compoteSnapshotMode, true)
        render(view, to: url)
    }

    @MainActor private static func render(_ view: some View, to url: URL) {
        let renderer = ImageRenderer(content: view.environment(AppState()).environment(OnboardingModel()))
        renderer.scale = 2
        if let img = renderer.nsImage,
           let tiff = img.tiffRepresentation,
           let bmp = NSBitmapImageRep(data: tiff),
           let png = bmp.representation(using: .png, properties: [:]) {
            try? png.write(to: url)
            NSLog("COMPOTE_SNAPSHOT_WROTE=%@", url.path)
        }
    }
}

/// The onboarding gradient backdrop, so glass surfaces composite against a real colourful field in
/// snapshots (mirrors `OnboardingView`).
private struct PairingBackdrop<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        ZStack {
            OnboardingBackdrop()
            content.padding(40)
        }
    }
}

/// A faithful still of the Connected screen with the Disconnect confirmation dialog on top (the real
/// `.confirmationDialog` sheet needs a hosting window, so this draws an equivalent card for review).
private struct DisconnectConfirmPreview: View {
    @Environment(AppState.self) private var model
    var body: some View {
        ZStack {
            ConnectedView()
                .blur(radius: 6)
                .opacity(0.6)
            VStack(spacing: 14) {
                Text("Disconnect from \(model.device?.name ?? "your phone")?")
                    .font(.headline).multilineTextAlignment(.center)
                Text("This ends the live connection but keeps \(model.device?.name ?? "your phone") paired. You can reconnect any time.")
                    .font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 320)
                HStack(spacing: 12) {
                    Text("Cancel")
                        .frame(width: 120, height: 24)
                        .padding(6)
                        .background(.quaternary, in: .rect(cornerRadius: 8))
                    Text("Disconnect")
                        .frame(width: 120, height: 24)
                        .padding(6)
                        .foregroundStyle(.white)
                        .background(Compote.Palette.statusError, in: .rect(cornerRadius: 8))
                }
                .font(.body.weight(.medium))
            }
            .padding(24)
            .frame(width: 380)
            .background(Color(nsColor: .windowBackgroundColor), in: .rect(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.primary.opacity(0.12)))
            .shadow(color: .black.opacity(0.3), radius: 20, y: 8)
        }
    }
}

/// A faithful still of the MenuBarExtra menu contents for verification renders.
private struct MenuPreviewView: View {
    let state: ConnectionState
    let peer: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            row(Label {
                Text(state.statusLine(peerName: peer)).foregroundStyle(.secondary)
            } icon: {
                Image(systemName: state.symbolName).foregroundStyle(state.tint)
            })
            Divider().padding(.vertical, 4)
            row(Label("Open Compote", systemImage: "macwindow"))
            // Active plugins listed directly (A5) while connected.
            if state == .connected {
                row(Label("Messages", systemImage: "message"))
                row(Label("Photos", systemImage: "photo"))
                row(Label("Contacts", systemImage: "person.crop.circle"))
            }
            row(Label("Send File…", systemImage: "doc.badge.arrow.up").foregroundStyle(.tertiary))
            Divider().padding(.vertical, 4)
            row(Label("Settings…", systemImage: "gearshape"))
            row(Label("About Compote", systemImage: "info.circle"))
            Divider().padding(.vertical, 4)
            row(Label("Quit Compote", systemImage: "power"))
        }
        .font(.system(size: 13))
        .padding(10)
        .frame(width: 260, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.15)))
        .padding(20)
        .background(OnboardingBackdrop())
    }

    private func row(_ content: some View) -> some View {
        HStack { content; Spacer(minLength: 0) }
            .padding(.horizontal, 8).padding(.vertical, 5)
    }
}

/// A faithful still of the Settings content (Appearance segmented control + status
/// rows) for verification renders. Mirrors `SettingsView`; used because the live
/// `Form(.grouped)` needs a hosting window and won't composite offscreen.
private struct SettingsPreviewView: View {
    let appearance: Appearance

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            groupCard(title: "Appearance") {
                HStack {
                    Text("Theme")
                    Spacer(minLength: 0)
                    // Faux segmented control: NSSegmentedControl (the real .segmented
                    // Picker) needs a hosting window and won't composite offscreen, so
                    // the still draws equivalent capsule segments (System selected).
                    HStack(spacing: 0) {
                        ForEach(Appearance.allCases) { option in
                            Text(option.label)
                                .font(.system(size: 12, weight: option == appearance ? .semibold : .regular))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .background {
                                    if option == appearance {
                                        RoundedRectangle(cornerRadius: 6)
                                            .fill(Color(nsColor: .controlColor))
                                            .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                                    }
                                }
                        }
                    }
                    .padding(2)
                    .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 8))
                    .frame(width: 230)
                }
            }
            groupCard(title: "Connection") {
                HStack {
                    Text("Status"); Spacer(minLength: 0)
                    Label("Connected", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Compote.Palette.statusConnected)
                }
                Divider()
                HStack { Text("Paired device"); Spacer(minLength: 0); Text("Pixel 8").foregroundStyle(.secondary) }
            }
        }
        .padding(24)
        .frame(width: 460, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder private func groupCard<C: View>(title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 8) { content() }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        }
    }
}

/// Evidences that the menu-bar glyph differs per connection state.
private struct IndicatorLegendView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("MenuBarExtra indicator — per-state glyph")
                .font(.headline)
            ForEach(ConnectionState.allCases, id: \.self) { s in
                HStack(spacing: 14) {
                    Image(systemName: s.symbolName)
                        .font(.system(size: 22))
                        .frame(width: 30)
                    Text(s.indicatorLabel).frame(width: 150, alignment: .leading)
                    Text(s.symbolName).font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(24)
        .frame(width: 460, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
#endif
