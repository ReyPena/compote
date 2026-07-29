import Foundation
import Observation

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

    /// A known peer's session dropped but the pin is intact — paired, offline.
    func peerWentOffline() {
        if case .paired(let name, _) = session {
            session = .paired(name: name, live: false)
        }
    }

    /// The peer was forgotten / unpaired — back to the first-run resting state.
    func peerForgotten() {
        session = .none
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
    #endif
}
