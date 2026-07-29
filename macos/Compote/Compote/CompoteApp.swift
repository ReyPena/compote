import SwiftUI
import CompoteProtocol
import CompoteTransport

@main
struct CompoteApp: App {
    @State private var model = AppModel()
    @State private var onboarding = OnboardingModel()

    init() {
        #if DEBUG
        DebugSnapshot.runIfRequested()
        LoopbackSelfTest.runIfRequested()
        #endif
    }

    var body: some Scene {
        // Onboarding window — first scene, so it opens at launch on first run.
        // (The app becomes menu-bar-resident afterwards; window can be reopened
        // from the menu's "Open Compote".)
        Window("Welcome to Compote", id: "onboarding") {
            OnboardingView()
                .environment(model)
                .environment(onboarding)
        }
        .windowResizability(.contentSize)

        // Menu-bar home base. Icon reflects the (stubbed) connection state.
        MenuBarExtra {
            MenuBarContent()
                .environment(model)
        } label: {
            Image(systemName: model.connectionState.symbolName)
                .accessibilityLabel(Text("Compote — \(model.connectionState.indicatorLabel)"))
        }
        .menuBarExtraStyle(.menu)

        // Settings scene (⌘, / SettingsLink target).
        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

// Prove the local SPM package links: reference public transport/protocol types.
// (No runtime behavior — real establishment lands in Task 3.)
private enum _LinkageCheck {
    static let identityType: DeviceIdentity.Type = DeviceIdentity.self
    static let codecType: FrameCodec.Type = FrameCodec.self
}
