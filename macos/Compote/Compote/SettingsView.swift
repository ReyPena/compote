import SwiftUI

/// Minimal Settings scene placeholder (Task 1). Real settings land later.
struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            Section("Connection") {
                LabeledContent("Status", value: model.connectionState.indicatorLabel)
                LabeledContent("Paired device", value: model.pairedDeviceName ?? "None")
            }
            Section("About") {
                LabeledContent("Version", value: model.versionDisplay)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 260)
        .compoteGlass(cornerRadius: 0)
    }
}
