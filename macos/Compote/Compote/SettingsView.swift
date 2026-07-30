import SwiftUI

/// Settings scene. Exposes the connection status, the paired device, the app
/// version, and the Light / Dark / System appearance preference.
struct SettingsView: View {
    @Environment(AppState.self) private var model

    /// Persisted theme preference. The same `@AppStorage("appearance")` key is read
    /// at every scene root in `CompoteApp`, so a change here re-applies live.
    @AppStorage("appearance") private var appearance: Appearance = .system

    /// Lightweight GitHub-releases update check (no Sparkle / zero heavy deps). Owned
    /// by the view; state resets each time Settings reopens (in-memory, no telemetry).
    @State private var updater = UpdateChecker()

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appearance) {
                    ForEach(Appearance.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Appearance theme")
            }
            Section("Connection") {
                LabeledContent("Status") {
                    Label(model.connectionState.indicatorLabel,
                          systemImage: model.connectionState.symbolName)
                        .foregroundStyle(model.connectionState.tint)
                        .labelStyle(.titleAndIcon)
                }
                LabeledContent("Paired device", value: model.pairedDeviceName ?? "None")
            }
            Section("About") {
                LabeledContent("Version", value: model.versionDisplay)
                updateRow
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 360)
        .compoteGlass(cornerRadius: 0)
    }

    /// "Check for Updates…" row with honest states (idle / checking / up-to-date /
    /// update available / failed). The button title and trailing status both reflect
    /// `updater.state`; when an update exists the button opens the release page.
    @ViewBuilder private var updateRow: some View {
        LabeledContent("Updates") {
            HStack(spacing: 10) {
                updateStatus
                Button(updateButtonTitle) { updateButtonAction() }
                    .disabled(updater.state == .checking)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var updateStatus: some View {
        UpdateStatusLabel(state: updater.state)
    }

    private var updateButtonTitle: String {
        if case .updateAvailable = updater.state { return "Download…" }
        return "Check for Updates…"
    }

    private func updateButtonAction() {
        if case .updateAvailable = updater.state {
            updater.openLatest()
        } else {
            Task { await updater.check() }
        }
    }
}

/// The honest per-state status line beside the "Check for Updates…" button, factored out
/// so it can be rendered standalone (DebugSnapshot) and kept in sync with the live row.
struct UpdateStatusLabel: View {
    let state: UpdateChecker.State

    var body: some View {
        switch state {
        case .idle:
            EmptyView()
        case .checking:
            ProgressView().controlSize(.small)
        case .upToDate:
            Label("Up to date", systemImage: "checkmark.circle.fill")
                .foregroundStyle(Compote.Palette.statusConnected)
                .labelStyle(.titleAndIcon)
        case .updateAvailable(let latest, _):
            Label("Version \(latest) available", systemImage: "arrow.down.circle.fill")
                .foregroundStyle(Compote.Palette.cta)
                .labelStyle(.titleAndIcon)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(Compote.Palette.statusError)
                .labelStyle(.titleAndIcon)
                .font(.caption)
                .lineLimit(2)
        }
    }
}
