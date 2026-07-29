import SwiftUI

/// Settings scene. Exposes the connection status, the paired device, the app
/// version, and the Light / Dark / System appearance preference.
struct SettingsView: View {
    @Environment(AppState.self) private var model

    /// Persisted theme preference. The same `@AppStorage("appearance")` key is read
    /// at every scene root in `CompoteApp`, so a change here re-applies live.
    @AppStorage("appearance") private var appearance: Appearance = .system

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
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 320)
        .compoteGlass(cornerRadius: 0)
    }
}
