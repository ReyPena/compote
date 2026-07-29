import SwiftUI
import Network

/// T′ — Mac-side connection doctor (§5.7). The progressive ladder from the Mac's vantage: port
/// bindable? mDNS registered? same subnet as the peer? VPN interface up? plus the always-available
/// "add this Mac by address" escape and Export diagnostics.
///
/// Honesty note: the real probes (an actual bind attempt, an `NWListener`/`NWBrowser` registration
/// check, a live peer-subnet comparison) are wired with discovery in a later sub-project. Until then
/// each rung is labelled with its real status — `.informational` for the checks that aren't probing
/// yet — so the UI never claims a verification it didn't perform. The address rung and Export are real.
struct ConnectionDoctorView: View {
    var deviceName: String
    var host: String
    var port: Int
    var onBack: () -> Void = {}

    private var address: String { "\(host):\(port)" }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Phone not connecting?")
                    .font(.compoteDisplay(28))
                Spacer()
                Button("Done", action: onBack).buttonStyle(.plain).foregroundStyle(.secondary)
            }

            VStack(spacing: 10) {
                rung(.informational, "Same network",
                     "Your phone must be on the same Wi-Fi as this Mac. If the Mac is on Ethernet or a different subnet, they can't see each other.")
                rung(.informational, "VPN",
                     "A VPN on either device usually hides local devices. Turn it off on both and retry.")
                rung(.informational, "Guest / AP isolation",
                     "Some networks (guest Wi-Fi, hotels, offices) stop devices from seeing each other. Try a home network.")
                rung(.informational, "mDNS advertising",
                     "Compote advertises on _compote._tcp. A live registration check lands with discovery wiring.")
                addressRung
            }

            HStack {
                Spacer()
                Button {
                    exportDiagnostics()
                } label: {
                    Label("Export diagnostics", systemImage: "square.and.arrow.up")
                }
                .compoteGlassButton()
            }
        }
        .padding(30)
        .frame(maxWidth: 560)
        .compoteGlass(cornerRadius: 28)
    }

    private enum Status { case informational, ok, warn }

    private func rung(_ status: Status, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol(status))
                .foregroundStyle(color(status))
                .font(.title3)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(title).font(.callout.weight(.semibold))
                    if status == .informational {
                        Text("check pending")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: .capsule)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title). \(status == .informational ? "Check pending. " : "")\(detail)")
    }

    // The always-completable rung: the phone can add this Mac by address (§6-F). This is real data.
    private var addressRung: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "network")
                .foregroundStyle(.tint).font(.title3).frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Add this Mac by address").font(.callout.weight(.semibold))
                Text("On your phone's troubleshooter, type this Mac's address:")
                    .font(.caption).foregroundStyle(.secondary)
                Text(address)
                    .font(.system(.body, design: .monospaced).weight(.semibold))
                    .textSelection(.enabled)
                    .padding(.top, 1)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.tint.opacity(0.08), in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.tint.opacity(0.25)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Add this Mac by address. \(deviceName), address \(address).")
    }

    private func symbol(_ s: Status) -> String {
        switch s {
        case .informational: return "info.circle"
        case .ok:            return "checkmark.circle.fill"
        case .warn:          return "exclamationmark.triangle.fill"
        }
    }
    private func color(_ s: Status) -> Color {
        switch s {
        case .informational: return .secondary
        case .ok:            return Compote.Palette.statusConnected
        case .warn:          return Compote.Palette.statusAmber
        }
    }

    /// Writes a small plain-text diagnostics snapshot to a user-chosen location. The real probe
    /// values fill in with discovery wiring; today it captures what the app honestly knows.
    private func exportDiagnostics() {
        let text = """
        Compote connection diagnostics
        Generated: \(ISO8601DateFormatter().string(from: Date()))
        This Mac: \(deviceName)
        Advertised address: \(address)
        Note: same-network / VPN / AP-isolation / mDNS probes are not yet wired (informational).
        """
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "compote-diagnostics.txt"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? text.data(using: .utf8)?.write(to: url)
        }
    }
}
