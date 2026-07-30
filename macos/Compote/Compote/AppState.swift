import Foundation
import Observation

/// Wire capability ids (PROTOCOL.md §8.1). Nonisolated so both the (MainActor) UI and the identity
/// builders can reference them. `battery` is the id the phone advertises outgoing + the Mac
/// advertises incoming so `Battery` reports are negotiated; `ping` is the liveness heartbeat. The
/// `notifications`…`clipboard` ids are the user-permission-gated plugin capabilities the phone can
/// toggle on and advertise live via `CapabilityUpdate` (never a trust input — §8.2).
enum Capability {
    static let battery = "battery"
    static let ping = "compote.ping"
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
    func peerConnected(_ device: ConnectedDevice) {
        self.device = device
        session = .paired(name: device.name, live: true)
        // A fresh session: discard any stale live-capability state and await the phone's first
        // `CapabilityUpdate`. Until it arrives, only handshake-negotiated infra caps read Active.
        enabledCapabilities = nil
        requestedCapabilities = []
        if !device.capabilities.contains(Self.batteryCapability) { battery = nil }
    }

    /// A fresh battery report from the peer over the live session.
    func updateBattery(_ reading: BatteryReading) {
        battery = reading
    }

    /// A live `CapabilityUpdate` from the phone (PROTOCOL.md §8.3): the AUTHORITATIVE enabled set,
    /// superseding the handshake caps for the permission features for the rest of the session. Any
    /// capability the phone just confirmed clears its pending "Asked…" state (asked → Active).
    func updateEnabledCapabilities(_ capabilities: Set<String>) {
        enabledCapabilities = capabilities
        requestedCapabilities.subtract(capabilities)
    }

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
    }

    /// The peer was forgotten / unpaired — back to the first-run resting state; clears all peer state.
    func peerForgotten() {
        session = .none
        device = nil
        battery = nil
        enabledCapabilities = nil
        requestedCapabilities = []
    }

    // MARK: - Version (read from the bundle Info.plist, never hardcoded in Swift)

    /// Marketing version, e.g. `0.1.0` (`CFBundleShortVersionString`).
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

    /// Drives the interactive shares panel for the Task-3 snapshot: battery + ping + notifications +
    /// clipboard confirmed Active (via a live `CapabilityUpdate`), Messages freshly "Asked" (pending),
    /// the remaining permission caps Off / askable — exercising all three row states at once.
    func setSharesDemo(live: Bool = true) {
        setConnectedDemo(live: live)
        updateEnabledCapabilities([Capability.battery, Capability.ping,
                                   Capability.notifications, Capability.clipboard])
        markCapabilityRequested(Capability.messages)
    }
    #endif
}
