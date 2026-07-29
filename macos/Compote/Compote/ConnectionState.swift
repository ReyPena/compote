import SwiftUI

/// Local UI-facing view of the connection lifecycle used to drive the menu-bar
/// indicator. This is a Task-1 stub: it is toggled by an in-app control today and
/// will be wired to the real `CompoteTransport` `ConnectionState` machine in Task 4.
///
/// The raw `ConnectionState` in the transport package is expressed through
/// `Established`/`Session` today; the steady-state machine lands with the
/// menu-bar wiring, so we keep a thin app-owned mirror here to avoid a premature
/// dependency on internals still in flux.
enum ConnectionState: String, CaseIterable, Sendable {
    /// A paired peer is connected and healthy.
    case connected
    /// A known/paired peer exists but is currently unreachable.
    case pairedOffline
    /// A connection attempt / handshake is in flight.
    case connecting
    /// Connected but impaired (e.g. Local Network blocked, degraded transport).
    case degraded
    /// No peer paired yet — first-run resting state.
    case unpaired

    /// SF Symbol for the menu-bar glyph. Each state uses a visibly distinct glyph
    /// so the indicator reads at a glance even in monochrome template rendering.
    var symbolName: String {
        switch self {
        case .connected:     return "checkmark.circle.fill"
        case .pairedOffline: return "pause.circle.fill"
        case .connecting:    return "arrow.triangle.2.circlepath.circle"
        case .degraded:      return "exclamationmark.triangle.fill"
        case .unpaired:      return "circle.dashed"
        }
    }

    /// Status color for the glyph + label (green/gray/amber/red). Color is redundant
    /// reinforcement of the distinct `symbolName` + `indicatorLabel`, never the sole
    /// signal (§3 "never color-alone"). Offline/unpaired are neutral gray — a merely-
    /// away or not-yet-paired device is not an error.
    var tint: Color {
        switch self {
        case .connected:                  return Compote.Palette.statusConnected
        case .pairedOffline, .unpaired:   return Compote.Palette.statusOffline
        case .connecting, .degraded:      return Compote.Palette.statusAmber
        }
    }

    /// Accessibility / tooltip label for the glyph.
    var indicatorLabel: String {
        switch self {
        case .connected:     return "Connected"
        case .pairedOffline: return "Paired, offline"
        case .connecting:    return "Connecting"
        case .degraded:      return "Connection degraded"
        case .unpaired:      return "Not paired"
        }
    }

    /// Pure projection of the semantic `SessionStatus` onto the menu-bar indicator
    /// (like Android's `screenForResult`): total, side-effect-free, and the single
    /// place the app-level truth becomes a glyph. Keeping this pure means the
    /// indicator can never claim "connected" without a live paired session.
    init(_ session: SessionStatus) {
        switch session {
        case .none:                self = .unpaired
        case .paired(_, let live): self = live ? .connected : .pairedOffline
        case .connecting:          self = .connecting
        case .degraded:            self = .degraded
        }
    }

    /// Human-readable status line for the top of the menu.
    func statusLine(peerName: String?) -> String {
        switch self {
        case .connected:     return "Connected to \(peerName ?? "device")"
        case .pairedOffline: return "\(peerName ?? "Device") — offline"
        case .connecting:    return "Connecting…"
        case .degraded:      return "Connected (degraded)"
        case .unpaired:      return "No device paired"
        }
    }
}
