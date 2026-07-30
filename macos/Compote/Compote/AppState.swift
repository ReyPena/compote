import Foundation
import Observation

/// Wire capability ids (PROTOCOL.md §8.1). Nonisolated so both the (MainActor) UI and the identity
/// builders can reference them. `battery` is the id the phone advertises outgoing + the Mac
/// advertises incoming so `Battery` reports are negotiated; `ping` is the liveness heartbeat. The
/// `notifications`…`clipboard` ids are the user-permission-gated plugin capabilities the phone can
/// toggle on and advertise live via `CapabilityUpdate` (never a trust input — §8.2).
enum Capability {
    static let battery = "battery"
    static let ping = "ping"
    static let notifications = "notifications"
    static let messages = "messages"
    static let contacts = "contacts"
    static let files = "files"
    static let photos = "photos"
    static let clipboard = "clipboard"

    /// Handshake-negotiated infra capabilities that are NOT user-permission-gated: their Active truth
    /// is the negotiated `Identity` set (a real confirmation from the phone), not the toggle-driven
    /// `CapabilityUpdate`. Kept out of the "ask to enable" flow.
    static let infra: Set<String> = [battery, ping]
}

/// Static, display-only device metadata for the paired peer (from `Identity`, PROTOCOL.md §4).
/// NEVER a trust input — pinning stays on the leaf cert + `device_id`. `capabilities` is the
/// negotiated set (usable in at least one direction) that drives the "What <phone> shares" panel.
struct ConnectedDevice: Equatable, Sendable {
    /// Friendly name to show (`Identity.display_name`, else manufacturer+model, else a fallback).
    var name: String
    /// e.g. "Google" (`Identity.manufacturer`); may be empty.
    var manufacturer: String
    /// e.g. "Pixel 8" (`Identity.model`); may be empty.
    var model: String
    /// Negotiated capabilities (usable in ≥1 direction) — the permissions summary source.
    var capabilities: Set<String>

    /// "Google Pixel 8" / "Pixel 8" / "Google" — the maker+model subtitle, or nil when both empty.
    var makerModel: String? {
        let parts = [manufacturer, model].filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

/// A single mirrored phone notification, held in MEMORY ONLY — never persisted, never logged — and
/// carrying just the minimum needed to render the Connected screen's recent list. `time` is derived
/// from the phone's `Notification.posted_at_ms`. `key` is the phone's stable id (dedupe + dismiss
/// correlation); content (`title`/`text`) is sensitive (SMS/2FA/message previews).
struct MirroredNotification: Equatable, Sendable, Identifiable {
    /// The phone's stable `Notification.key` — the dedupe key and the dismiss correlation id.
    var id: String { key }
    var key: String
    /// Human app label, e.g. "Messages" (no icon transferred).
    var app: String
    /// Notification title (may be empty).
    var title: String
    /// Body/preview text (may be empty).
    var text: String
    /// Phone wall-clock post time (from `posted_at_ms`), or the arrival time if unset.
    var time: Date
    /// Unread/new since the user last looked at the hub — drives a small warm-amber attention pip
    /// (P2 item 5). A freshly-mirrored notification is unread; it clears when the user views the hub
    /// or dismisses it. NEVER a primary/fill — the pip is the ONLY use of the attention amber.
    var unread: Bool = true
}

/// Progress + lifecycle of the single in-flight file transfer (MVP: one at a time), held in MEMORY
/// ONLY to drive the Connected screen's transfer card. Carries a display BASENAME (already sanitized)
/// and byte counts — NEVER file contents or a full path.
struct FileTransferProgress: Equatable, Sendable, Identifiable {
    enum Direction: Sendable { case sending, receiving }
    /// `waiting` (offer sent/awaiting accept) → `transferring` → a terminal phase.
    enum Phase: Sendable { case waiting, transferring, completed, failed, cancelled, interrupted }
    /// The `transfer_id` (dedupe + cancel correlation).
    var id: String
    var direction: Direction
    /// Display basename only (no directory, no contents).
    var name: String
    var bytesTransferred: Int64
    var totalBytes: Int64
    var phase: Phase
    /// 0…1 fill for the progress bar (0 when the size is unknown).
    var fraction: Double { totalBytes > 0 ? min(1, max(0, Double(bytesTransferred) / Double(totalBytes))) : 0 }
    /// True once the transfer has reached a terminal outcome (drives the "clear after a beat" logic).
    var isTerminal: Bool {
        switch phase { case .waiting, .transferring: return false; default: return true }
    }
}

/// The physical link the current live session is running over — surfaced on the Connected screen as a
/// small "over Wi-Fi" / "over USB" indicator. NEVER a trust/security input: USB reuses the identical
/// pinned-mTLS session as Wi-Fi (see `UsbDialer`), so this is display-only and can't widen exposure.
enum ConnectionTransport: String, Equatable, Sendable {
    case wifi
    case usb

    /// Short user-facing suffix for the Connected screen ("Connected over USB").
    var label: String { self == .usb ? "over USB" : "over Wi-Fi" }
    /// SF Symbol reinforcing the label (never color-alone).
    var symbolName: String { self == .usb ? "cable.connector" : "wifi" }
}

/// A live battery report (PROTOCOL.md `Battery`). `low` is an OS hint, NOT derived from `level`.
struct BatteryReading: Equatable, Sendable {
    /// 0…100.
    var level: Int
    var charging: Bool
    var low: Bool
}

/// Semantic pairing/session lifecycle, independent of its menu-bar *presentation*.
/// This is the model of record; `ConnectionState` is a pure projection of it
/// (`ConnectionState(_:)`). Real mDNS discovery + session-liveness monitoring feed
/// these same cases later — today the only writers are `PairingCoordinator`
/// (pair/forget) and, in DEBUG, a manual demo setter.
enum SessionStatus: Equatable, Sendable {
    /// No peer paired — first-run resting state.
    case none
    /// A trusted (pinned) peer exists. `live` distinguishes an active session
    /// (connected) from a paired-but-unreachable peer (paired-offline).
    case paired(name: String, live: Bool)
    /// A handshake / reconnect attempt is in flight for a known peer.
    case connecting(name: String)
    /// Connected but impaired (e.g. Local Network blocked, degraded transport).
    case degraded(name: String)

    /// Paired peer display name, or nil when nothing is paired.
    var peerName: String? {
        switch self {
        case .none:                       return nil
        case .paired(let n, _):           return n
        case .connecting(let n):          return n
        case .degraded(let n):            return n
        }
    }
}

/// App-wide observable state — the single source of truth the `MenuBarExtra`
/// indicator + status line observe. UI-facing values (`connectionState`,
/// `pairedDeviceName`, `statusLine`) are *derived*, never stored, so the indicator
/// can never drift out of sync with the real pairing/session truth (no optimistic
/// "connected" flag).
@MainActor
@Observable
final class AppState {
    /// The one stored fact. Everything the menu shows is projected from this.
    private(set) var session: SessionStatus = .none

    /// Static device info for the connected/paired peer (from `Identity`), or nil when nothing is
    /// paired. Kept across a session drop (paired-offline) and cleared only on forget.
    private(set) var device: ConnectedDevice?

    /// The link the current live session is on (Wi-Fi or USB), or nil when there is no live session.
    /// Display-only — drives the Connected screen's "over USB"/"over Wi-Fi" indicator. Cleared the
    /// instant the session goes offline so the indicator can never claim a transport with no session.
    private(set) var activeTransport: ConnectionTransport?

    /// The currently-available USB-tether link (phone gateway + our tether address), or nil when no USB
    /// tether is up. Independent of the session: it reflects link availability, set by the USB link
    /// monitor. Never a trust input.
    private(set) var usbLink: UsbLink?

    /// Latest battery report from the peer, or nil until the first report / when unavailable.
    private(set) var battery: BatteryReading?

    /// The phone's AUTHORITATIVE live-enabled permission capabilities from the latest `CapabilityUpdate`
    /// (PROTOCOL.md §8.3). Nil until the first update arrives this session — before that, no permission
    /// capability is claimed Active (never over-claimed from the handshake). Once set it SUPERSEDES the
    /// handshake `Identity` caps for the permission features; infra caps (battery/ping) are unaffected.
    private(set) var enabledCapabilities: Set<String>?

    /// Permission capabilities the user has asked the phone to enable (a `CapabilityRequest` was sent)
    /// that the phone hasn't yet confirmed via a `CapabilityUpdate`. Drives the transient "Asked…" row
    /// state — NOT Active — so a request never masquerades as a granted capability. Cleared for a
    /// capability once a `CapabilityUpdate` confirms it (→ Active), and on fresh connect / forget.
    private(set) var requestedCapabilities: Set<String> = []

    /// Bound on the in-memory recent-notifications ring — the oldest is evicted past this. Privacy:
    /// nothing is ever persisted; the ring exists only for the live Connected-screen display.
    static let maxRecentNotifications = 20

    /// Mirrored phone notifications, most-recent-first, held in MEMORY ONLY (no plaintext cache /
    /// file). Populated ONLY while the `notifications` capability is live-enabled; cleared the instant
    /// it turns off, on a fresh connect, and on forget. Drives the "Recent notifications" section.
    private(set) var recentNotifications: [MirroredNotification] = []

    /// Whether the phone currently shares notifications (the latest `CapabilityUpdate` enabled it).
    /// Gates the recent list, the macOS-authorization ask, and the mirrored section's visibility —
    /// nothing mirrors or is retained when this is false (PROTOCOL.md §8.3).
    var notificationsEnabled: Bool { (enabledCapabilities ?? []).contains(Capability.notifications) }

    /// Whether the phone currently shares the clipboard (the latest `CapabilityUpdate` enabled it).
    /// Gates the `ClipboardSync` poller/apply — nothing flows in either direction when this is false
    /// (PROTOCOL.md §8.3/§8.6).
    var clipboardEnabled: Bool { (enabledCapabilities ?? []).contains(Capability.clipboard) }

    /// Whether the phone currently shares files (the latest `CapabilityUpdate` enabled it). Gates the
    /// Connected screen's drop zone / send controls AND the receive path — nothing transfers in either
    /// direction when this is false (PROTOCOL.md §8.3 / §8.7).
    var filesEnabled: Bool { (enabledCapabilities ?? []).contains(Capability.files) }

    /// Whether the phone currently shares messages/SMS (the latest `CapabilityUpdate` enabled it).
    /// Gates the Connected screen's Messages panel AND the whole Messages screen — nothing is listed,
    /// threaded, or rendered when this is false (PROTOCOL.md §8.3 / §8.9). The phone's Play flavor never
    /// confirms `messages`, so a Play-paired phone simply never shows Messages.
    var messagesEnabled: Bool { (enabledCapabilities ?? []).contains(Capability.messages) }

    /// Whether the phone currently shares its contacts (the latest `CapabilityUpdate` enabled it).
    /// Gates the Connected screen's Contacts panel AND the whole Contacts screen — nothing is listed,
    /// searched, or rendered when this is false (PROTOCOL.md §8.3 / §8.10). Read-only from the Mac.
    var contactsEnabled: Bool { (enabledCapabilities ?? []).contains(Capability.contacts) }

    /// Whether the phone currently shares its photo library (the latest `CapabilityUpdate` enabled it).
    /// Gates the Connected screen's Photos panel AND the gallery browser — nothing is enumerated,
    /// thumbnailed, or rendered when this is false (PROTOCOL.md §8.3 / §8.8).
    var photosEnabled: Bool { (enabledCapabilities ?? []).contains(Capability.photos) }

    /// The single in-flight file transfer's progress, or nil when idle. Held in memory only; cleared on
    /// a fresh connect / forget and (by the owner) a beat after it reaches a terminal phase.
    private(set) var activeTransfer: FileTransferProgress?

    /// Fired whenever the in-memory mirrored list is CLEARED for privacy (notifications capability
    /// toggled off, a fresh connect resets, or forget). The owner uses it to also purge the matching
    /// delivered/pending macOS Notification Center banners so mirrored content can't linger in NC
    /// after the user disabled it. AppState stays NC-agnostic — it just announces the clear.
    @ObservationIgnored var onMirroredNotificationsCleared: (() -> Void)?

    /// The capability id the peer uses to stream battery reports (PROTOCOL.md §8). Present in the
    /// negotiated set iff the Mac advertised `battery` incoming and the phone advertised it outgoing.
    static let batteryCapability = Capability.battery

    /// The capabilities the phone has CONFIRMED it currently shares — the shares panel's ONLY Active
    /// source. Permission caps come from the latest live `CapabilityUpdate` (authoritative; empty until
    /// the first one arrives — never inferred from the handshake). Infra caps (battery/ping) come from
    /// the handshake-negotiated `Identity` set. Never claims a capability the phone hasn't confirmed.
    var confirmedCapabilities: Set<String> {
        let negotiatedInfra = (device?.capabilities ?? []).intersection(Capability.infra)
        return (enabledCapabilities ?? []).union(negotiatedInfra)
    }

    /// Menu-bar glyph state — a pure projection of `session` (like Android's
    /// `screenForResult`): the same session always yields the same indicator.
    var connectionState: ConnectionState { ConnectionState(session) }

    /// Paired peer display name, or nil when nothing is paired.
    var pairedDeviceName: String? { session.peerName }

    /// Human-readable status line for the top of the menu, derived from `session`.
    var statusLine: String { connectionState.statusLine(peerName: pairedDeviceName) }

    // MARK: - Writers (fed by PairingCoordinator / discovery)

    /// A peer became trusted/paired. `live` reflects whether a session is currently
    /// active (connected) vs. paired-but-unreachable (paired-offline). Loopback
    /// pairing today implies a live session, so callers default to `true`.
    func peerPaired(name: String, live: Bool = true) {
        session = .paired(name: name, live: live)
    }

    /// A peer reached a live, trusted session: publish its static device info and flip the indicator
    /// connected. Whether `battery` is negotiated is carried in `device.capabilities`; the actual
    /// reading arrives asynchronously via `updateBattery`. A reconnect to the same peer keeps any
    /// last-known battery reading until the peer re-reports.
    func peerConnected(_ device: ConnectedDevice, transport: ConnectionTransport = .wifi) {
        self.device = device
        session = .paired(name: device.name, live: true)
        activeTransport = transport
        // A fresh session: discard any stale live-capability state and await the phone's first
        // `CapabilityUpdate`. Until it arrives, only handshake-negotiated infra caps read Active.
        enabledCapabilities = nil
        requestedCapabilities = []
        recentNotifications = []   // a fresh session starts with no mirrored content.
        activeTransfer = nil       // and with no carried-over transfer card.
        onMirroredNotificationsCleared?()   // purge any lingering NC banners from a prior session.
        if !device.capabilities.contains(Self.batteryCapability) { battery = nil }
    }

    /// A fresh battery report from the peer over the live session.
    func updateBattery(_ reading: BatteryReading) {
        battery = reading
    }

    /// A file-transfer progress/lifecycle tick from `FileTransferService` (hopped to the main actor).
    /// Drives the Connected screen's transfer card.
    func updateTransfer(_ progress: FileTransferProgress) {
        activeTransfer = progress
    }

    /// Clears the transfer card iff it still shows `id` (the owner calls this a beat after a terminal
    /// outcome, so the result stays visible briefly without wedging a stale card).
    func clearTransfer(id: String) {
        if activeTransfer?.id == id { activeTransfer = nil }
    }

    /// A live `CapabilityUpdate` from the phone (PROTOCOL.md §8.3): the AUTHORITATIVE enabled set,
    /// superseding the handshake caps for the permission features for the rest of the session. Any
    /// capability the phone just confirmed clears its pending "Asked…" state (asked → Active).
    func updateEnabledCapabilities(_ capabilities: Set<String>) {
        enabledCapabilities = capabilities
        requestedCapabilities.subtract(capabilities)
        // Privacy: if the phone stopped sharing notifications, drop any mirrored content at once —
        // both the in-memory list and (via the hook) the delivered macOS Notification Center banners.
        if !capabilities.contains(Capability.notifications) {
            recentNotifications.removeAll()
            onMirroredNotificationsCleared?()
        }
    }

    /// A mirrored notification posted/updated on the phone (PROTOCOL.md `Notification`). Held in
    /// memory only. A no-op unless the `notifications` capability is live-enabled — content is NEVER
    /// retained for a disabled capability. Re-posting the same `key` updates in place and moves it to
    /// the front; the ring is bounded to `maxRecentNotifications` (oldest evicted).
    func noteNotification(_ notification: MirroredNotification) {
        guard notificationsEnabled else { return }
        recentNotifications.removeAll { $0.key == notification.key }
        recentNotifications.insert(notification, at: 0)
        if recentNotifications.count > Self.maxRecentNotifications {
            recentNotifications.removeLast(recentNotifications.count - Self.maxRecentNotifications)
        }
    }

    /// A notification removed on the phone (`NotificationRemoved`) or dismissed on the Mac: drop it
    /// from the in-memory recent list.
    func removeNotification(key: String) {
        recentNotifications.removeAll { $0.key == key }
    }

    /// The user looked at the Connected hub — clear the "new" attention pips (P2 item 5). Content is
    /// untouched; only the unread flag is cleared, so the amber pip is a one-shot "look here" glint.
    func markNotificationsRead() {
        guard recentNotifications.contains(where: { $0.unread }) else { return }
        recentNotifications = recentNotifications.map {
            var n = $0; n.unread = false; return n
        }
    }

    /// Count of unread/new mirrored notifications (drives, e.g., the hub section's attention affordance).
    var unreadNotificationCount: Int { recentNotifications.filter(\.unread).count }

    /// The user asked the phone to enable a capability from the shares panel (a `CapabilityRequest`
    /// was sent). Records the transient "Asked…" state — NOT Active. A no-op if the phone has already
    /// confirmed the capability (it's Active), so a redundant ask never downgrades a live capability.
    func markCapabilityRequested(_ capability: String) {
        guard !confirmedCapabilities.contains(capability) else { return }
        requestedCapabilities.insert(capability)
    }

    /// A remembered (pinned) peer being auto-reconnected on launch / after a manual Reconnect: publish
    /// its display-only info and show the *connecting* indicator, so the Connected screen renders the
    /// device immediately from the persisted roster while the pinned re-dial is awaited. No live
    /// session yet — `peerConnected` flips it to connected once the peer actually re-links.
    func peerReconnecting(_ device: ConnectedDevice) {
        self.device = device
        session = .connecting(name: device.name)
        activeTransport = nil   // no live session yet — the indicator hides until one is adopted.
    }

    /// Publishes USB-tether link availability (from the USB link monitor). nil ⇒ no tether. Display-only
    /// availability; adopting a session over it stays gated on the pinned dial (`UsbDialer`).
    func usbLinkChanged(_ link: UsbLink?) {
        usbLink = link
    }

    /// A known peer's session dropped, or the bounded reconnect window elapsed with no re-dial: the
    /// pin is intact, so flip to paired-offline (from either a live `.paired` or a `.connecting`
    /// reconnect attempt). Device info + the last battery reading are retained so the Connected screen
    /// can still show who's paired and offer Reconnect.
    func peerWentOffline() {
        switch session {
        case .paired(let name, _):  session = .paired(name: name, live: false)
        case .connecting(let name): session = .paired(name: name, live: false)
        case .degraded(let name):   session = .paired(name: name, live: false)
        case .none:                 break
        }
        activeTransport = nil   // no live session → no transport claim.
    }

    /// The peer was forgotten / unpaired — back to the first-run resting state; clears all peer state.
    func peerForgotten() {
        session = .none
        device = nil
        activeTransport = nil
        battery = nil
        enabledCapabilities = nil
        requestedCapabilities = []
        recentNotifications = []
        activeTransfer = nil
        onMirroredNotificationsCleared?()   // purge delivered NC banners on unpair (privacy).
    }

    // MARK: - Version (read from the bundle Info.plist, never hardcoded in Swift)

    /// Marketing version, e.g. `1.0.0-beta.1` (`CFBundleShortVersionString`).
    var shortVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    /// Build number (`CFBundleVersion`).
    var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
    }

    var versionDisplay: String { "Version \(shortVersion) (\(buildNumber))" }

    #if DEBUG
    /// Debug-only setter so the menu's "Demo: connection state" submenu can drive
    /// the indicator to any state for screenshots / manual verification. The real
    /// indicator is driven by `peerPaired`/`peerForgotten`, not this.
    func setDemo(_ state: ConnectionState) {
        switch state {
        case .connected:     session = .paired(name: "Pixel 8", live: true)
        case .pairedOffline: session = .paired(name: "Pixel 8", live: false)
        case .connecting:    session = .connecting(name: "Pixel 8")
        case .degraded:      session = .degraded(name: "Pixel 8")
        case .unpaired:      session = .none
        }
    }

    /// Drives the full Connected home screen for screenshots / self-tests with a representative peer
    /// (no live phone required). `live` toggles connected vs. paired-offline.
    func setConnectedDemo(live: Bool = true) {
        device = ConnectedDevice(
            name: "Rey's Pixel 8", manufacturer: "Google", model: "Pixel 8",
            capabilities: [Capability.battery, Capability.ping])
        session = .paired(name: "Rey's Pixel 8", live: live)
        battery = BatteryReading(level: 76, charging: true, low: false)
    }

    /// Drives the Connected screen's transport indicator for the USB snapshot: a live peer connected
    /// over the USB tether (the "Connected over USB" affordance), with a USB link available.
    func setUsbDemo(live: Bool = true) {
        setConnectedDemo(live: live)
        activeTransport = live ? .usb : nil
        usbLink = UsbLink(interfaceName: "en6", localAddress: "192.168.42.87", gateway: UsbLink.phoneGateway)
    }

    /// Drives the interactive shares panel for the Task-3 snapshot: battery + ping + notifications +
    /// clipboard confirmed Active (via a live `CapabilityUpdate`), Messages freshly "Asked" (pending),
    /// the remaining permission caps Off / askable — exercising all three row states at once.
    func setSharesDemo(live: Bool = true) {
        setConnectedDemo(live: live)
        updateEnabledCapabilities([Capability.battery, Capability.ping,
                                   Capability.notifications, Capability.clipboard])
        markCapabilityRequested(Capability.messages)
    }

    /// Drives the Connected screen's "Recent notifications" section for the snapshot / self-test:
    /// a representative peer with notifications live-enabled and a few mirrored items (most recent
    /// first). Content is synthetic demo copy — no real device required.
    func setNotificationsDemo(live: Bool = true) {
        setConnectedDemo(live: live)
        updateEnabledCapabilities([Capability.battery, Capability.ping, Capability.notifications])
        let now = Date()
        // Note oldest → newest so the newest ends up at the front of the ring.
        noteNotification(MirroredNotification(key: "n3", app: "Slack", title: "#design",
            text: "Maya: pushed the new glass tokens — take a look when you get a sec",
            time: now.addingTimeInterval(-900)))
        noteNotification(MirroredNotification(key: "n2", app: "Gmail", title: "Dr. Ramirez",
            text: "Your appointment is confirmed for Friday at 2:00 PM",
            time: now.addingTimeInterval(-260), unread: false))
        noteNotification(MirroredNotification(key: "n1", app: "Messages", title: "Alex",
            text: "Are we still on for lunch tomorrow?", time: now.addingTimeInterval(-40)))
    }

    /// Drives the Connected hub in the RECONNECTING state for the snapshot / self-test: a remembered
    /// peer whose live session dropped and is being re-dialed (`.connecting`). The last-synced
    /// capabilities + a few mirrored notifications are retained so the amber "Reconnecting…" banner +
    /// the dimmed/"last synced" affordance can be shown over stale data (P1 item 9 / item 2).
    func setReconnectingDemo() {
        device = ConnectedDevice(
            name: "Rey's Pixel 8", manufacturer: "Google", model: "Pixel 8",
            capabilities: [Capability.battery, Capability.ping])
        session = .connecting(name: "Rey's Pixel 8")
        battery = BatteryReading(level: 76, charging: false, low: false)
        // Capabilities that were live before the drop — shown as last-synced (not re-negotiated yet).
        updateEnabledCapabilities([Capability.battery, Capability.ping, Capability.notifications,
                                   Capability.messages, Capability.photos])
        let now = Date()
        noteNotification(MirroredNotification(key: "r2", app: "Slack", title: "#design",
            text: "Maya: pushed the new glass tokens — take a look", time: now.addingTimeInterval(-600),
            unread: false))
        noteNotification(MirroredNotification(key: "r1", app: "Messages", title: "Alex",
            text: "Are we still on for lunch tomorrow?", time: now.addingTimeInterval(-90)))
    }

    /// Drives the Connected screen's file-transfer card for the snapshot / self-test: a representative
    /// peer with `files` live-enabled and an incoming transfer mid-stream (~65% of a photo).
    func setFilesDemo(live: Bool = true) {
        setConnectedDemo(live: live)
        updateEnabledCapabilities([Capability.battery, Capability.ping, Capability.files])
        updateTransfer(FileTransferProgress(id: "demo", direction: .receiving, name: "Sunset-hike.heic",
                                            bytesTransferred: 3_400_000, totalBytes: 5_200_000,
                                            phase: .transferring))
    }

    /// Drives the Connected screen's Photos panel for the snapshot / self-test: a representative peer
    /// with the `photos` capability live-enabled (the gallery grid itself is driven by a demo
    /// `PhotoGalleryModel`).
    func setPhotosDemo(live: Bool = true) {
        setConnectedDemo(live: live)
        updateEnabledCapabilities([Capability.battery, Capability.ping, Capability.photos])
    }

    /// Drives the Connected screen's Messages panel for the snapshot / self-test: a representative peer
    /// with the `messages` capability live-enabled (the Messages screen itself is driven by a demo
    /// `MessagesModel`).
    func setMessagesDemo(live: Bool = true) {
        setConnectedDemo(live: live)
        updateEnabledCapabilities([Capability.battery, Capability.ping, Capability.messages])
    }

    /// Drives the Connected screen's Contacts panel for the snapshot / self-test: a representative peer
    /// with the `contacts` capability live-enabled (the Contacts screen itself is driven by a demo
    /// `ContactsModel`).
    func setContactsDemo(live: Bool = true) {
        setConnectedDemo(live: live)
        updateEnabledCapabilities([Capability.battery, Capability.ping, Capability.contacts])
    }
    #endif
}
