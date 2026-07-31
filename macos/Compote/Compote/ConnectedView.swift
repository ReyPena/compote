import SwiftUI
import UniformTypeIdentifiers

/// Classifies which shared capabilities have their own plugin view, so the "What your phone shares"
/// panel can turn their *active* rows into tappable entry points (chevron + hover) instead of a static
/// "Active" label (A5). Battery / connection health / notifications / clipboard have no separate view
/// and stay as the teal "Active" label. Kept as a standalone, `nonisolated`-friendly classifier so the
/// self-test can assert the split without touching SwiftUI.
/// Layout contract for the resizable onboarding window + Connected hub (fix/macos-window-scroll).
/// Centralised so the view and `ConnectedSelfTest.hubLayoutUnit` read the SAME truth: a regression
/// (dropping the ScrollView or re-pinning a fixed content width) has to flip one of these flags, which
/// fails the self-test. `nonisolated`, SwiftUI-free so the self-test can assert it directly.
enum HubLayout {
    /// The onboarding window's step content is wrapped in a `ScrollView` (see `OnboardingView`) so a
    /// tall screen — chiefly the Connected hub (~1700pt: battery ring + the full "what your phone
    /// shares" list + Files/Messages/Contacts/Photos cards + buttons) — never clips on a normal
    /// display; a scrollbar appears on overflow. Flipping this off drops the scroll and fails the test.
    static let scrollWrapped = true
    /// The Connected hub content has NO fixed width cap: it fills the window width (killing the old
    /// 560-in-720 dead margin) and reflows as the user resizes the window. `nil` = track the window
    /// (bounded only by the window/onboarding min width + the container padding). Re-pinning a fixed
    /// width (a non-nil cap) fails the test.
    static let maxContentWidth: CGFloat? = nil
}

enum SharedCapabilityViews {
    /// Active capabilities the user can open into a dedicated view/panel (Messages, Photos, Contacts,
    /// Files). Files opens the send/drop flow already on the hub; the rest present their plugin sheet.
    static let openable: Set<String> = [
        Capability.messages, Capability.photos, Capability.contacts, Capability.files,
    ]

    /// Whether an *active* row for `capability` should be a tappable entry point (chevron) rather than
    /// a static "Active" label.
    static func opensView(_ capability: String) -> Bool { openable.contains(capability) }
}

/// The Connected home screen (post-pair main window). Fixes the "stuck on You're paired" screen by
/// giving the pairing a real destination: the phone's identity + live battery + connection status +
/// a "what it shares" permissions summary, with Disconnect (confirm) / Done / Forget.
///
/// Purely a projection of `AppState` (device / battery / connectionState) — it never stores connection
/// truth, so it can't drift from the live session. All controls are injected so the view stays
/// transport-agnostic and renders offscreen for snapshots.
struct ConnectedView: View {
    @Environment(AppState.self) private var model
    @Environment(\.compoteSnapshotMode) private var snapshotMode
    // Plugin models that back the openable views. Present in the live app (injected by OnboardingView's
    // `.connected` case) and in the Connected-hub snapshot; only ever *read* from `openCapability` /
    // the plugin sheet (both gated behind a live tap), so an offscreen still that omits them never
    // resolves them.
    @Environment(MessagesModel.self) private var messagesModel
    @Environment(ContactsModel.self) private var contactsModel
    @Environment(PhotoGalleryModel.self) private var photoGalleryModel

    var onDisconnect: () -> Void = {}
    var onReconnect: () -> Void = {}
    var onForget: () -> Void = {}
    var onDone: () -> Void = {}
    /// The shares panel's "Ask to enable" control: send an advisory `CapabilityRequest` for this id.
    var onAskCapability: (String) -> Void = { _ in }
    /// A mirrored notification's Dismiss control: dismiss it on the Mac AND on the phone (by key).
    var onDismissNotification: (String) -> Void = { _ in }
    /// The drop zone's "Send file…" button → present an `NSOpenPanel`.
    var onSendFile: () -> Void = {}
    /// Files dropped onto the drop zone → offer + stream them to the phone.
    var onDropFiles: ([URL]) -> Void = { _ in }
    /// The transfer card's Cancel control → cancel the in-flight transfer.
    var onCancelTransfer: () -> Void = {}

    /// `.confirmationDialog` presentation (Disconnect / Forget).
    @State private var confirmDisconnect = false
    @State private var confirmForget = false

    /// Which plugin view is currently presented (sheet). The SINGLE navigation path both the shares
    /// panel's active rows and the plugin cards below funnel through — there is no second sheet.
    private enum PluginRoute: String, Identifiable { case messages, photos, contacts
        var id: String { rawValue } }
    @State private var openPlugin: PluginRoute?

    /// Open a capability's plugin view — the ONE open action reused by the shares-panel rows and the
    /// plugin entry cards. Messages/Photos/Contacts request their first page then present their sheet;
    /// Files reuses the hub's send/drop flow (`onSendFile`). A no-op for capabilities without a view.
    private func openCapability(_ capability: String) {
        switch capability {
        case Capability.messages: messagesModel.requestConversations(); openPlugin = .messages
        case Capability.contacts: contactsModel.requestContacts();      openPlugin = .contacts
        case Capability.photos:   photoGalleryModel.requestFirstPage(); openPlugin = .photos
        case Capability.files:    onSendFile()
        default: break
        }
    }

    private var peerName: String { model.device?.name ?? model.pairedDeviceName ?? "your phone" }
    private var isLive: Bool { model.connectionState == .connected }
    /// Live vs reconnecting vs offline — drives the stale-data banner + dimming so a non-technical
    /// user never trusts mirrored data as current while the link isn't live (P1 item 9 / item 2).
    private var freshness: LinkFreshness { LinkFreshness(model.connectionState) }
    /// Auto-reconnect in flight (launch resume / manual re-check): show "Reconnecting…" rather than an
    /// idle Reconnect button while the pinned peer's re-dial is still awaited.
    private var isReconnecting: Bool { model.connectionState == .connecting }
    private var batteryNegotiated: Bool {
        model.device?.capabilities.contains(AppState.batteryCapability) ?? false
    }

    var body: some View {
        VStack(spacing: 24) {
            header
            // Live vs reconnecting vs offline: a subtle amber/gray banner whenever the link isn't live,
            // so mirrored data below is never silently trusted as current (P1 item 9 / item 2).
            if freshness.showsBanner {
                LinkStatusBanner(freshness: freshness, peerName: peerName)
            }
            if batteryNegotiated { BatteryRingView(reading: model.battery, live: isLive) }
            SharesPanel(peerName: peerName,
                        confirmed: model.confirmedCapabilities,
                        requested: model.requestedCapabilities,
                        canAsk: isLive,
                        onAsk: onAskCapability,
                        onOpen: openCapability)
            // File transfer: an in-flight transfer's progress+cancel, else a Finder drop zone +
            // "Send file…". Shown while the phone shares `files`, OR whenever a transfer is active —
            // a photo download (gated on `photos`) rides the same receiver and surfaces here too.
            // Sending stays gated on `files` (a photos-only session can receive but not push files).
            if model.filesEnabled || model.activeTransfer != nil {
                FileTransferPanel(peerName: peerName,
                                  transfer: model.activeTransfer,
                                  canSend: isLive && model.filesEnabled,
                                  onSendFile: onSendFile,
                                  onDropFiles: onDropFiles,
                                  onCancel: onCancelTransfer)
            }
            // Messages: read + reply to the phone's SMS. Shown only while the phone shares `messages`
            // (gated on the capability — never rendered otherwise; a Play-flavor phone never confirms
            // it, so a Play-paired phone simply never shows Messages).
            if model.messagesEnabled {
                MessagesPanel(peerName: peerName, canOpen: isLive,
                              onOpen: { openCapability(Capability.messages) })
            }
            // Contacts: browse + search the phone's contacts (read-only). Shown only while the phone
            // shares `contacts` (gated on the capability — never rendered/enumerated otherwise).
            if model.contactsEnabled {
                ContactsPanel(peerName: peerName, canOpen: isLive,
                              onOpen: { openCapability(Capability.contacts) })
            }
            // Photos: browse the phone's gallery (thumbnails + download). Shown only while the phone
            // shares `photos` (gated on the capability — never enumerated/rendered otherwise).
            if model.photosEnabled {
                PhotosPanel(peerName: peerName, canBrowse: isLive,
                            onOpen: { openCapability(Capability.photos) })
            }
            // Only surface mirrored notifications when the phone currently shares them.
            if model.notificationsEnabled {
                RecentNotificationsPanel(notifications: model.recentNotifications,
                                         stale: freshness.isStale,
                                         peerName: peerName,
                                         onDismiss: onDismissNotification)
            }
            footer
        }
        .padding(36)
        // Track the window width (no fixed 560 cap) so the hub fills the resizable window with no dead
        // horizontal margin; the onboarding container's padding keeps a readable inset. See `HubLayout`.
        .frame(maxWidth: HubLayout.maxContentWidth ?? .infinity)
        .compoteGlass(cornerRadius: 28)
        // Viewing the hub clears the "new" attention pips (kept in stills so the pip is visible).
        .onAppear { if !snapshotMode { model.markNotificationsRead() } }
        .confirmationDialog("Disconnect from \(peerName)?",
                            isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive, action: onDisconnect)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This ends the live connection but keeps \(peerName) paired. You can reconnect any time.")
        }
        .confirmationDialog("Forget \(peerName)?",
                            isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget device", role: .destructive, action: onForget)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the pairing. You'll need to scan a code again to reconnect.")
        }
        // The one plugin-view presentation, shared by the shares-panel rows and the plugin cards.
        .sheet(item: $openPlugin) { route in
            switch route {
            case .messages:
                MessagesView(peerName: peerName, onClose: { openPlugin = nil })
                    .environment(messagesModel)
                    .frame(minWidth: 720, minHeight: 560)
            case .contacts:
                ContactsView(peerName: peerName, onClose: { openPlugin = nil })
                    .environment(contactsModel)
                    .frame(minWidth: 720, minHeight: 560)
            case .photos:
                PhotoGalleryView(peerName: peerName, onClose: { openPlugin = nil })
                    .environment(photoGalleryModel)
                    .frame(minWidth: 640, minHeight: 560)
            }
        }
        .animation(.smooth(duration: 0.3), value: isLive)
    }

    // MARK: - Header (device + status)

    private var header: some View {
        VStack(spacing: 14) {
            Image(systemName: "iphone.gen3")
                .font(.system(size: 46, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.primary)
                .accessibilityHidden(true)

            VStack(spacing: 4) {
                Text(peerName)
                    .font(.compoteDisplay(34))
                    .multilineTextAlignment(.center)
                if let makerModel = model.device?.makerModel {
                    Text(makerModel)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                StatusPill(state: model.connectionState)
                // Subtle, neutral-glass transport hint — only while a live session is on a known link.
                if isLive, let transport = model.activeTransport {
                    TransportBadge(transport: transport)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(peerName), \(model.device?.makerModel ?? ""), \(model.connectionState.indicatorLabel)\(isLive && model.activeTransport != nil ? ", connected \(model.activeTransport!.label)" : "")")
    }

    // MARK: - Footer (Disconnect / Reconnect / Done / Forget)

    private var footer: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                if isLive {
                    // Disconnect is a SECONDARY action (outline/tinted) — a reversible action must not
                    // match the primary's weight (A4). `.glass` (non-prominent) is the real secondary
                    // style; the snapshot draws the equivalent outline label.
                    if snapshotMode {
                        secondaryButtonLabel("Disconnect")
                    } else {
                        Button {
                            confirmDisconnect = true
                        } label: {
                            Text("Disconnect").font(.headline).frame(width: 170, height: 30)
                        }
                        .compoteGlassButton()
                        .accessibilityHint("Ends the live connection but keeps \(peerName) paired.")
                    }
                } else if isReconnecting {
                    Label("Reconnecting…", systemImage: "arrow.triangle.2.circlepath")
                        .font(.headline)
                        .frame(width: 170, height: 30)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Reconnecting to \(peerName)")
                } else if snapshotMode {
                    secondaryButtonLabel("Reconnect")
                } else {
                    // Paired · offline (user Disconnect OR the launch/liveness reconnect window
                    // elapsed): re-arm inbound so the pinned peer's next dial re-links.
                    Button {
                        onReconnect()
                    } label: {
                        Text("Reconnect").font(.headline).frame(width: 170, height: 30)
                    }
                    .compoteGlassButton()
                    .accessibilityHint("Allows \(peerName) to reconnect when it's nearby.")
                }

                // Done is the ONE primary action — teal CTA fill, white text.
                if snapshotMode {
                    primaryButtonLabel("Done")
                } else {
                    Button {
                        onDone()
                    } label: {
                        Text("Done").font(.headline).frame(width: 170, height: 30)
                    }
                    .compoteGlassButton(prominent: true)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityHint("Puts Compote back in the menu bar.")
                }
            }

            // `.buttonStyle(.link)` renders as a stray bar without a hosting window, so the offscreen
            // snapshot path draws equivalent styled text (the live app always uses the real link).
            if snapshotMode {
                Text("Forget this device")
                    .font(.callout)
                    .foregroundStyle(Compote.Palette.statusError)
            } else {
                Button { confirmForget = true } label: {
                    Text("Forget this device").foregroundStyle(Compote.Palette.statusError)
                }
                .buttonStyle(.link)
                .font(.callout)
                .accessibilityHint("Removes the pairing entirely.")
            }
        }
    }

    // Static button labels for the offscreen snapshot path (real `.buttonStyle`s need a hosting
    // window). The primary reads as a filled teal CTA; the secondary as a low-weight outline — so the
    // deliverable stills show the primary/secondary hierarchy the live glass buttons render.
    private func primaryButtonLabel(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.white)
            .frame(width: 170, height: 34)
            .background(Compote.Palette.ctaTeal, in: .rect(cornerRadius: 9))
    }

    private func secondaryButtonLabel(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.primary)
            .frame(width: 170, height: 34)
            .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.primary.opacity(0.20), lineWidth: 1))
    }
}

// MARK: - Status pill

/// Green "Connected" / gray "Paired · offline". Icon + label, never color-alone (§3).
private struct StatusPill: View {
    let state: ConnectionState

    private var label: String {
        switch state {
        case .connected:     return "Connected"
        case .pairedOffline: return "Paired · offline"
        case .connecting:    return "Reconnecting…"
        default:             return state.indicatorLabel
        }
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: state.symbolName)
                .font(.system(size: 13, weight: .semibold))
            Text(label).font(.callout.weight(.medium))
        }
        .foregroundStyle(state.tint)
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(state.tint.opacity(0.12), in: .capsule)
        .overlay(Capsule().strokeBorder(state.tint.opacity(0.30)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
    }
}

// MARK: - Transport badge

/// A subtle, neutral-glass "over Wi-Fi" / "over USB" hint shown beside the status pill while a live
/// session is up. Icon + label (never color-alone, §3); purely informational — USB and Wi-Fi carry the
/// identical pinned-mTLS session, so this signals throughput/link, never a security difference.
private struct TransportBadge: View {
    let transport: ConnectionTransport

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: transport.symbolName)
                .font(.system(size: 12, weight: .semibold))
            Text(transport.label).font(.callout.weight(.medium))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(.quaternary.opacity(0.5), in: .capsule)
        .overlay(Capsule().strokeBorder(.primary.opacity(0.10)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Connected \(transport.label)")
    }
}

// MARK: - Battery ring

/// The battery ring's color *intent*, decoupled from SwiftUI so the self-test can assert that an
/// offline link never resolves to the green "charging" tone. When the link isn't live the reading is
/// last-known/away, so it forces `.offline` (gray) regardless of the reading — green reads as a live
/// connection and must never appear in an offline/reconnecting view (matches the already-grayed
/// reconnecting state).
enum BatteryRingTone: Equatable {
    case none       // no reading yet ("—") — gray
    case offline    // last-known / not live — gray
    case low        // amber low hint (live)
    case charging   // green charging (live only)
    case normal     // primary (live, on battery)

    static func resolve(reading: BatteryReading?, live: Bool) -> BatteryRingTone {
        guard let reading else { return .none }
        guard live else { return .offline }       // offline/reconnecting → gray, never green
        if reading.low { return .low }
        if reading.charging { return .charging }
        return .normal
    }
}

/// A battery ring: fill proportional to level, a bolt when charging, an amber low hint. Shows "—"
/// until the first report arrives, and grays + dims when the session is offline (last-known reading).
private struct BatteryRingView: View {
    let reading: BatteryReading?
    let live: Bool

    private var fraction: Double { Double(reading?.level ?? 0) / 100.0 }
    private var tone: BatteryRingTone { BatteryRingTone.resolve(reading: reading, live: live) }
    private var ringColor: Color {
        switch tone {
        case .none, .offline: return Compote.Palette.statusOffline
        case .low:            return Compote.Palette.statusAmber
        case .charging:       return Compote.Palette.statusConnected
        case .normal:         return .primary
        }
    }
    /// The charging bolt's tint — green only while live+charging, else grayed to match the ring so no
    /// green survives into an offline view.
    private var boltColor: Color {
        tone == .charging ? Compote.Palette.statusConnected : Compote.Palette.statusOffline
    }

    var body: some View {
        HStack(spacing: 18) {
            ZStack {
                Circle().stroke(.quaternary, lineWidth: 10)
                Circle()
                    .trim(from: 0, to: reading == nil ? 0 : fraction)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 0) {
                    if reading?.charging == true {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(boltColor)
                    }
                    Text(reading.map { "\($0.level)" } ?? "—")
                        .font(.system(size: 26, weight: .semibold, design: .rounded).monospacedDigit())
                    Text("%").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(width: 96, height: 96)
            .opacity(live ? 1 : 0.55)

            VStack(alignment: .leading, spacing: 4) {
                Text("Battery").font(.headline)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityText)
    }

    private var subtitle: String {
        guard let reading else { return "Waiting for the first report…" }
        var parts: [String] = [reading.charging ? "Charging" : "On battery"]
        if reading.low { parts.append("Low") }
        if !live { parts.append("last known") }
        return parts.joined(separator: " · ")
    }

    private var accessibilityText: String {
        guard let reading else { return "Battery level not reported yet" }
        var s = "Battery \(reading.level) percent, \(reading.charging ? "charging" : "on battery")"
        if reading.low { s += ", low" }
        if !live { s += ", last known" }
        return s
    }
}

// MARK: - "What <phone> shares" panel

/// The interactive permissions / capabilities summary. Each known capability reflects the phone's
/// LIVE state: **Active** (in the phone's confirmed set — a real `CapabilityUpdate`, or the negotiated
/// handshake for the infra caps), **Asked…** (a `CapabilityRequest` was sent, pending the phone's
/// grant — NOT yet Active), or **Off** with an **Ask to enable** control for the permission caps the
/// phone could offer. Active is only ever shown from a confirmation — never from a pending ask (§7.3).
private struct SharesPanel: View {
    let peerName: String
    /// Capabilities the phone has CONFIRMED (the only Active source).
    let confirmed: Set<String>
    /// Capabilities asked-but-not-yet-confirmed (transient "Asked…" state).
    let requested: Set<String>
    /// Whether the live session can carry an ask (only show the control while connected).
    let canAsk: Bool
    let onAsk: (String) -> Void
    /// Open an *active* capability's plugin view (Messages/Photos/Contacts/Files). Reuses the hub's one
    /// open action (see `ConnectedView.openCapability`) so there's no second navigation path.
    let onOpen: (String) -> Void

    /// One known capability the panel can show. `askable` infra caps (battery/ping) never expose an
    /// "Ask to enable" control — they're transport-negotiated, not user-permission-gated.
    fileprivate struct Feature: Identifiable {
        let id: String            // the wire capability id
        let icon: String
        let title: String
        let activeBlurb: String   // subtitle when Active
        let offBlurb: String      // subtitle when Off / askable
        let askable: Bool         // false for infra (battery/ping): no ask control, no "Off" ask
    }

    private var features: [Feature] {
        [
            Feature(id: Capability.battery, icon: "battery.100", title: "Battery",
                    activeBlurb: "Live level and charging status",
                    offBlurb: "Not shared", askable: false),
            Feature(id: Capability.ping, icon: "wave.3.right", title: "Connection health",
                    activeBlurb: "Heartbeat keeps the link alive",
                    offBlurb: "Not shared", askable: false),
            Feature(id: Capability.notifications, icon: "bell.badge", title: "Notifications",
                    activeBlurb: "Phone notifications mirror here",
                    offBlurb: "Ask to mirror phone notifications", askable: true),
            Feature(id: Capability.messages, icon: "message", title: "Messages",
                    activeBlurb: "SMS and messaging shared",
                    offBlurb: "Ask to share messages", askable: true),
            Feature(id: Capability.contacts, icon: "person.crop.circle", title: "Contacts",
                    activeBlurb: "Contacts shared",
                    offBlurb: "Ask to share contacts", askable: true),
            Feature(id: Capability.files, icon: "folder", title: "Files",
                    activeBlurb: "File browsing shared",
                    offBlurb: "Ask to share files", askable: true),
            Feature(id: Capability.photos, icon: "photo", title: "Photos",
                    activeBlurb: "Photos and videos shared",
                    offBlurb: "Ask to share photos", askable: true),
            Feature(id: Capability.clipboard, icon: "doc.on.clipboard", title: "Clipboard",
                    activeBlurb: "Clipboard shared",
                    offBlurb: "Ask to share clipboard", askable: true),
        ]
    }

    @Environment(\.compoteSnapshotMode) private var snapshotMode

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("What \(peerName) shares")
                .font(.headline)
            VStack(spacing: 0) {
                ForEach(Array(features.enumerated()), id: \.element.id) { index, feature in
                    if index > 0 { Divider() }
                    ShareRow(feature: feature,
                             rowState: state(for: feature),
                             peerName: peerName,
                             canAsk: canAsk,
                             snapshotMode: snapshotMode,
                             onAsk: onAsk,
                             onOpen: onOpen)
                }
            }
            .padding(4)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 16))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    fileprivate enum RowState { case active, asked, off }

    private func state(for feature: Feature) -> RowState {
        if confirmed.contains(feature.id) { return .active }   // Active ONLY from a real confirmation.
        if requested.contains(feature.id) { return .asked }
        return .off
    }

    /// One capability row. When the capability is Active AND has its own plugin view (Messages/Photos/
    /// Contacts/Files) on a live session, the whole row becomes a tappable entry point — a `chevron.right`
    /// trailing accent with a hover/pressed highlight (A5) — that reuses the hub's one open action.
    /// Active infra rows (Battery/Connection health) and clipboard keep the static teal "Active" label;
    /// Off rows keep the existing "Ask to enable" affordance.
    fileprivate struct ShareRow: View {
        let feature: Feature
        let rowState: RowState
        let peerName: String
        let canAsk: Bool
        let snapshotMode: Bool
        let onAsk: (String) -> Void
        let onOpen: (String) -> Void

        @State private var hovering = false

        /// Active + backed by its own view + a live session → the row opens that view.
        private var openable: Bool {
            rowState == .active && canAsk && SharedCapabilityViews.opensView(feature.id)
        }

        var body: some View {
            // A real `.plain` button + `.onHover` need a hosting window; the offscreen snapshot path
            // draws the static row (chevron + hover-off) — the chevron/teal still read as an entry point.
            if openable && !snapshotMode {
                Button { onOpen(feature.id) } label: { content }
                    .buttonStyle(PressDimButtonStyle())
                    .onHover { hovering = $0 }
                    .accessibilityLabel("\(feature.title): \(accessibilityText)")
                    .accessibilityHint("Opens \(feature.title.lowercased())")
                    .accessibilityAddTraits(.isButton)
            } else {
                content
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(feature.title): \(accessibilityText)")
                    .accessibilityAddTraits(openable ? .isButton : [])
            }
        }

        private var content: some View {
            HStack(spacing: 12) {
                Image(systemName: feature.icon)
                    .font(.system(size: 18))
                    .frame(width: 26)
                    .foregroundStyle(rowState == .active ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                VStack(alignment: .leading, spacing: 1) {
                    Text(feature.title).font(.body.weight(.medium))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                trailing
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            // Hover highlight for tappable rows — the same neutral-glass + brand wash the plugin cards use.
            .background(openable && hovering ? AnyShapeStyle(Compote.Palette.brand.opacity(0.10))
                                             : AnyShapeStyle(.clear),
                        in: .rect(cornerRadius: 12))
            .contentShape(.rect(cornerRadius: 12))
        }

        private var subtitle: String {
            switch rowState {
            case .active: return feature.activeBlurb
            case .asked:  return "Grant it on \(peerName) to turn this on"
            case .off:    return feature.offBlurb
            }
        }

        @ViewBuilder private var trailing: some View {
            switch rowState {
            case .active:
                if openable {
                    // Tappable entry point → a teal chevron (AA-safe `tealText`, ≥4.5:1) instead of the
                    // static "Active" label. The row itself carries the affordance.
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Compote.Palette.tealText)
                        .accessibilityHidden(true)
                } else {
                    // Teal (brand/interaction), NOT green — green is reserved for the literal connection
                    // state (the Connected pill / battery charging / success checks).
                    Text("Active")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Compote.Palette.tealText)
                }
            case .asked:
                Label("Asked", systemImage: "hourglass")
                    .font(.caption.weight(.medium))
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(Compote.Palette.statusAmber)
            case .off:
                if feature.askable && canAsk {
                    // Live control: send a CapabilityRequest for this id. Snapshot mode draws the styled
                    // pill without a hosting window (the live app always uses the real button).
                    if snapshotMode {
                        askPillLabel
                    } else {
                        Button { onAsk(feature.id) } label: { askPillLabel }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Ask \(peerName) to enable \(feature.title)")
                    }
                } else {
                    Text("Off")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.tertiary)
                }
            }
        }

        private var askPillLabel: some View {
            Text("Ask to enable")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.tint.opacity(0.12), in: .capsule)
                .overlay(Capsule().strokeBorder(.tint.opacity(0.30)))
        }

        private var accessibilityText: String {
            switch rowState {
            case .active: return openable ? "Active. \(feature.activeBlurb). Opens." : "Active. \(feature.activeBlurb)"
            case .asked:  return "Asked. Grant it on \(peerName) to turn this on"
            case .off:    return feature.askable && canAsk ? "Off. \(feature.offBlurb)" : "Off"
            }
        }

        /// A gentle pressed affordance for the tappable rows — the label dims briefly on press, layered
        /// over the `.onHover` background (`.plain` gives no press feedback). Accent/tone only.
        private struct PressDimButtonStyle: ButtonStyle {
            func makeBody(configuration: Configuration) -> some View {
                configuration.label.opacity(configuration.isPressed ? 0.6 : 1)
            }
        }
    }
}

// MARK: - Recent notifications

/// The in-app mirror of the phone's recent notifications, most-recent-first, on neutral glass. Purely
/// a projection of `AppState.recentNotifications` (held in memory only — never persisted). Each row
/// carries a Dismiss control that dismisses the notification on BOTH the Mac and the phone (by key).
/// Shown only while the `notifications` capability is live (gated by the caller).
private struct RecentNotificationsPanel: View {
    let notifications: [MirroredNotification]
    /// The link isn't live — dim the list + add a "last synced" note so mirrored notifications aren't
    /// mistaken for current (P1 item 9).
    var stale: Bool = false
    var peerName: String = "your phone"
    let onDismiss: (String) -> Void

    @Environment(\.compoteSnapshotMode) private var snapshotMode

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Recent notifications").font(.headline)
                Spacer(minLength: 0)
                if stale {
                    Text("Last synced")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(.quaternary.opacity(0.5), in: .capsule)
                        .accessibilityLabel("Showing the last synced notifications from \(peerName)")
                }
            }
            if notifications.isEmpty {
                Text("Notifications from your phone will appear here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 12)
                    .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 16))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(notifications.enumerated()), id: \.element.id) { index, notification in
                        if index > 0 { Divider() }
                        row(notification)
                    }
                }
                .padding(4)
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 16))
                // Stale link → dim the mirrored list so it doesn't read as live.
                .opacity(stale ? 0.6 : 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func row(_ notification: MirroredNotification) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "bell.fill")
                .font(.system(size: 14))
                .frame(width: 24)
                .foregroundStyle(.tint)
                // A small warm-amber attention pip for a new/unread notification only (P2 item 5) —
                // subtle, never a primary. The bell + text already carry the content; this is a glint.
                .overlay(alignment: .topTrailing) {
                    if notification.unread {
                        Circle()
                            .fill(Compote.Palette.attention)
                            .frame(width: 7, height: 7)
                            .offset(x: 2, y: -1)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(notification.app.isEmpty ? "Phone" : notification.app)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text(notification.time, style: .time)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
                if !notification.title.isEmpty {
                    Text(notification.title).font(.body.weight(.medium)).lineLimit(1)
                }
                if !notification.text.isEmpty {
                    Text(notification.text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            dismissControl(notification)
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibility(notification))
    }

    @ViewBuilder private func dismissControl(_ notification: MirroredNotification) -> some View {
        // `.buttonStyle(.plain)` needs a hosting window to render correctly; the offscreen snapshot
        // path draws the equivalent glyph (the live app always uses the real button).
        if snapshotMode {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(.tertiary)
        } else {
            Button { onDismiss(notification.key) } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss \(notification.app.isEmpty ? "phone" : notification.app) notification")
        }
    }

    private func accessibility(_ notification: MirroredNotification) -> String {
        let app = notification.app.isEmpty ? "Phone" : notification.app
        let new = notification.unread ? "New " : ""
        return "\(new)\(app) notification. \(notification.title). \(notification.text)"
    }
}

// MARK: - Link freshness banner

/// A subtle top-of-hub banner shown whenever the link isn't a clean live session: amber "Reconnecting…"
/// / "Connection degraded", gray "Offline". Reassures a non-technical user that the mirrored info below
/// is the LAST SYNCED snapshot, not live (P1 item 9 / item 2). Icon + label, never color-alone (§3).
private struct LinkStatusBanner: View {
    let freshness: LinkFreshness
    let peerName: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: freshness.symbolName)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(freshness.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(freshness.bannerTitle).font(.callout.weight(.semibold))
                Text(freshness.bannerDetail(peerName: peerName))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(freshness.tint.opacity(0.10), in: .rect(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(freshness.tint.opacity(0.30)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(freshness.bannerTitle). \(freshness.bannerDetail(peerName: peerName))")
    }
}

// MARK: - File transfer

/// The Connected screen's file-transfer surface (§7.5). Idle: a Finder drop zone + a "Send file…"
/// button (both send a picked/dropped file to the phone). Busy: a progress card (name + bar + byte
/// counts) with a Cancel control, or a terminal result line. Purely a projection of
/// `AppState.activeTransfer` + injected closures — never stores transfer truth, renders offscreen.
private struct FileTransferPanel: View {
    let peerName: String
    let transfer: FileTransferProgress?
    /// Whether a send can start right now (live session + files enabled).
    let canSend: Bool
    let onSendFile: () -> Void
    let onDropFiles: ([URL]) -> Void
    let onCancel: () -> Void

    @Environment(\.compoteSnapshotMode) private var snapshotMode
    @State private var isTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Files").font(.headline)
            Group {
                if let transfer, !transfer.isTerminal {
                    progressCard(transfer)
                } else if let transfer, transfer.isTerminal {
                    resultCard(transfer)
                } else {
                    dropZone
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 16))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Idle — drop zone + Send file…

    private var dropZone: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.up.doc.on.clipboard")
                    .font(.system(size: 22))
                    .foregroundStyle(isTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Drag a file here to send to \(peerName)")
                        .font(.body.weight(.medium))
                    Text(canSend ? "Or choose one with Send file…"
                                 : "Reconnect to send a file")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                sendButton
            }
            .padding(14)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    .foregroundStyle(isTargeted ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            )
            .background(isTargeted ? Compote.Palette.brand.opacity(0.10) : Color.clear,
                        in: .rect(cornerRadius: 12))
        }
        // `.onDrop` isn't composited by the offscreen snapshot renderer (draws a spurious drop-target
        // artifact), so it's attached only in the live app; the snapshot shows the static zone.
        .modifier(DropTarget(enabled: canSend && !snapshotMode, isTargeted: $isTargeted,
                             onURLs: loadURLs))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Send a file to \(peerName). Drag a file here or use Send file.")
    }

    @ViewBuilder private var sendButton: some View {
        // `.buttonStyle` needs a hosting window; the offscreen snapshot path draws a styled label.
        if snapshotMode {
            sendButtonLabel
        } else {
            Button(action: onSendFile) { sendButtonLabel }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("Send file to \(peerName)")
        }
    }

    private var sendButtonLabel: some View {
        Text("Send file…")
            .font(.caption.weight(.semibold))
            .foregroundStyle(canSend ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background((canSend ? Color.accentColor : .gray).opacity(0.12), in: .capsule)
            .overlay(Capsule().strokeBorder((canSend ? Color.accentColor : .gray).opacity(0.30)))
    }

    private func loadURLs(_ providers: [NSItemProvider]) {
        let box = URLCollector()
        let group = DispatchGroup()
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { box.append(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) { let urls = box.all; if !urls.isEmpty { onDropFiles(urls) } }
    }

    // MARK: Busy — progress + cancel

    private func progressCard(_ transfer: FileTransferProgress) -> some View {
        HStack(spacing: 12) {
            Image(systemName: transfer.direction == .sending ? "arrow.up.circle" : "arrow.down.circle")
                .font(.system(size: 22))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(transfer.name).font(.body.weight(.medium)).lineLimit(1)
                progressBar(transfer.fraction)
                Text(byteLine(transfer)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            cancelControl
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(transfer.direction == .sending ? "Sending" : "Receiving") \(transfer.name), \(Int(transfer.fraction * 100)) percent")
    }

    @ViewBuilder private var cancelControl: some View {
        if snapshotMode {
            Image(systemName: "xmark.circle.fill").font(.system(size: 18)).foregroundStyle(.tertiary)
        } else {
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 18)).foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel transfer")
        }
    }

    private func resultCard(_ transfer: FileTransferProgress) -> some View {
        HStack(spacing: 12) {
            Image(systemName: resultIcon(transfer.phase))
                .font(.system(size: 20))
                .foregroundStyle(resultTint(transfer.phase))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(transfer.name).font(.body.weight(.medium)).lineLimit(1)
                Text(resultText(transfer)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(transfer.name). \(resultText(transfer))")
    }

    /// A custom-drawn determinate bar (a native `ProgressView(value:)` isn't composited by the
    /// offscreen snapshot renderer). Track + green fill, proportional to `fraction`.
    private func progressBar(_ fraction: Double) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(Compote.Palette.statusConnected)
                    .frame(width: max(0, min(1, fraction)) * geo.size.width)
            }
        }
        .frame(height: 6)
    }

    private func byteLine(_ t: FileTransferProgress) -> String {
        let done = ByteCountFormatter.string(fromByteCount: t.bytesTransferred, countStyle: .file)
        let total = ByteCountFormatter.string(fromByteCount: t.totalBytes, countStyle: .file)
        let verb = t.direction == .sending ? "Sending" : "Receiving"
        return "\(verb) · \(done) of \(total)"
    }

    private func resultIcon(_ phase: FileTransferProgress.Phase) -> String {
        switch phase {
        case .completed: return "checkmark.circle.fill"
        case .cancelled, .interrupted: return "xmark.circle.fill"
        default: return "exclamationmark.triangle.fill"
        }
    }

    private func resultTint(_ phase: FileTransferProgress.Phase) -> Color {
        switch phase {
        case .completed: return Compote.Palette.statusConnected
        case .cancelled, .interrupted: return Compote.Palette.statusOffline
        default: return Compote.Palette.statusError
        }
    }

    private func resultText(_ t: FileTransferProgress) -> String {
        switch t.phase {
        case .completed: return t.direction == .sending ? "Sent to \(peerName)" : "Saved to Downloads"
        case .cancelled: return "Cancelled"
        case .interrupted: return "Interrupted — will resume when reconnected"
        case .failed: return "Couldn't complete the transfer"
        default: return ""
        }
    }
}

/// Attaches the Finder drop target only when `enabled` (live app + files sendable). Extracted so the
/// offscreen snapshot path can omit `.onDrop` entirely (which the renderer doesn't composite).
private struct DropTarget: ViewModifier {
    let enabled: Bool
    @Binding var isTargeted: Bool
    let onURLs: ([NSItemProvider]) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
                onURLs(providers); return true
            }
        } else {
            content
        }
    }
}

/// Thread-safe accumulator for the async `NSItemProvider.loadObject` callbacks.
private final class URLCollector: @unchecked Sendable {
    private let lock = NSLock(); private var urls: [URL] = []
    func append(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
    var all: [URL] { lock.lock(); defer { lock.unlock() }; return urls }
}
