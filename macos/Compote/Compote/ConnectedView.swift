import SwiftUI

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

    var onDisconnect: () -> Void = {}
    var onReconnect: () -> Void = {}
    var onForget: () -> Void = {}
    var onDone: () -> Void = {}

    /// `.confirmationDialog` presentation (Disconnect / Forget).
    @State private var confirmDisconnect = false
    @State private var confirmForget = false

    private var peerName: String { model.device?.name ?? model.pairedDeviceName ?? "your phone" }
    private var isLive: Bool { model.connectionState == .connected }
    /// Auto-reconnect in flight (launch resume / manual re-check): show "Reconnecting…" rather than an
    /// idle Reconnect button while the pinned peer's re-dial is still awaited.
    private var isReconnecting: Bool { model.connectionState == .connecting }
    private var batteryNegotiated: Bool {
        model.device?.capabilities.contains(AppState.batteryCapability) ?? false
    }

    var body: some View {
        VStack(spacing: 24) {
            header
            if batteryNegotiated { BatteryRingView(reading: model.battery, live: isLive) }
            SharesPanel(peerName: peerName, capabilities: model.device?.capabilities ?? [])
            footer
        }
        .padding(36)
        .frame(maxWidth: 560)
        .compoteGlass(cornerRadius: 28)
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

            StatusPill(state: model.connectionState)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(peerName), \(model.device?.makerModel ?? ""), \(model.connectionState.indicatorLabel)")
    }

    // MARK: - Footer (Disconnect / Reconnect / Done / Forget)

    private var footer: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                if isLive {
                    Button {
                        confirmDisconnect = true
                    } label: {
                        Text("Disconnect").font(.headline).frame(width: 170, height: 30)
                    }
                    .compoteGlassButton()
                    .accessibilityHint("Ends the live connection but keeps \(peerName) paired.")
                } else if isReconnecting {
                    Label("Reconnecting…", systemImage: "arrow.triangle.2.circlepath")
                        .font(.headline)
                        .frame(width: 170, height: 30)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Reconnecting to \(peerName)")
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

                Button {
                    onDone()
                } label: {
                    Text("Done").font(.headline).frame(width: 170, height: 30)
                }
                .compoteGlassButton(prominent: true)
                .keyboardShortcut(.defaultAction)
                .accessibilityHint("Puts Compote back in the menu bar.")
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

// MARK: - Battery ring

/// A battery ring: fill proportional to level, a bolt when charging, an amber low hint. Shows "—"
/// until the first report arrives, and dims when the session is offline (last-known reading).
private struct BatteryRingView: View {
    let reading: BatteryReading?
    let live: Bool

    private var fraction: Double { Double(reading?.level ?? 0) / 100.0 }
    private var ringColor: Color {
        guard let reading else { return Compote.Palette.statusOffline }
        if reading.low { return Compote.Palette.statusAmber }
        if reading.charging { return Compote.Palette.statusConnected }
        return .primary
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
                            .foregroundStyle(Compote.Palette.statusConnected)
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

/// The permissions / capabilities summary. Negotiated capabilities show as active rows; the not-yet
/// features show as "Coming soon" so the user sees what's allowed now and what's on the way.
private struct SharesPanel: View {
    let peerName: String
    let capabilities: Set<String>

    private struct Feature: Identifiable {
        let id: String
        let icon: String
        let title: String
        let active: String        // subtitle when negotiated/active
        let soon: String          // subtitle when not-yet
        let capability: String?   // negotiated id that activates it, or nil for always "coming soon"
    }

    private var features: [Feature] {
        [
            Feature(id: "battery", icon: "battery.100", title: "Battery",
                    active: "Live level and charging status", soon: "",
                    capability: Capability.battery),
            Feature(id: "ping", icon: "wave.3.right", title: "Connection health",
                    active: "Heartbeat keeps the link alive", soon: "",
                    capability: Capability.ping),
            Feature(id: "notifications", icon: "bell.badge", title: "Notifications",
                    active: "", soon: "Coming soon", capability: nil),
            Feature(id: "messages", icon: "message", title: "Messages",
                    active: "", soon: "Coming soon", capability: nil),
            Feature(id: "files", icon: "folder", title: "Files & photos",
                    active: "", soon: "Coming soon", capability: nil),
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("What \(peerName) shares")
                .font(.headline)
            VStack(spacing: 0) {
                ForEach(Array(features.enumerated()), id: \.element.id) { index, feature in
                    if index > 0 { Divider() }
                    row(feature)
                }
            }
            .padding(4)
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 16))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func row(_ feature: Feature) -> some View {
        let isActive = feature.capability.map { capabilities.contains($0) } ?? false
        HStack(spacing: 12) {
            Image(systemName: feature.icon)
                .font(.system(size: 18))
                .frame(width: 26)
                .foregroundStyle(isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            VStack(alignment: .leading, spacing: 1) {
                Text(feature.title).font(.body.weight(.medium))
                Text(isActive ? feature.active : feature.soon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if isActive {
                Text("Active")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Compote.Palette.statusConnected)
            } else {
                Image(systemName: "hourglass")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 9)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(feature.title): \(isActive ? feature.active : feature.soon)")
    }
}
