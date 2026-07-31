import SwiftUI
import CompoteProtocol
import CompoteTransport

@main
struct CompoteApp: App {
    @State private var model: AppState
    @State private var onboarding: OnboardingModel

    /// Light / Dark / System theme preference (Settings › Appearance). Read here so
    /// changing it in Settings re-applies `.preferredColorScheme` to every scene live.
    @AppStorage("appearance") private var appearance: Appearance = .system

    init() {
        // Register the bundled OFL display/code faces (Fraunces, JetBrains Mono)
        // before any view resolves a font, and log the family names that resolved.
        CompoteFonts.registerBundledFonts()

        let appState = AppState()
        let onboarding = OnboardingModel()
        // Wire the pairing flow → the app-level state. This is the whole
        // "PairingCoordinator feeds AppState" seam: a real PINNED (or reconnect) publishes the peer's
        // device info + starts the live session (advancing to the Connected screen and flipping the
        // glyph to connected); MR2/Forget flips it back to not-paired. `appState` is handed to the
        // onboarding model so the live session it owns can publish battery/liveness into it.
        onboarding.appState = appState
        onboarding.pairing.onConnected = { [weak onboarding] peer in onboarding?.enterConnected(peer) }
        onboarding.pairing.onForgotten = { appState.peerForgotten() }
        // Launch routing: skip onboarding + auto-reconnect if a device was paired in a prior run,
        // else run the M1→M3 onboarding flow. Done after the AppState wiring so the resume path can
        // publish the remembered device straight into it.
        onboarding.routeOnLaunch()
        _model = State(initialValue: appState)
        _onboarding = State(initialValue: onboarding)

        #if DEBUG
        DebugSnapshot.runIfRequested()
        LoopbackSelfTest.runIfRequested()
        RealListenerSelfTest.runIfRequested()
        ListenerPortSelfTest.runIfRequested()
        IdentitySelfTest.runIfRequested()
        AppStateSelfTest.runIfRequested()
        ConnectedSelfTest.runIfRequested()
        NotificationsSelfTest.runIfRequested()
        ClipboardSelfTest.runIfRequested()
        FileTransferSelfTest.runIfRequested()
        PhotoGallerySelfTest.runIfRequested()
        MessagesSelfTest.runIfRequested()
        ContactsSelfTest.runIfRequested()
        PluginStatesSelfTest.runIfRequested()
        LaunchRoutingSelfTest.runIfRequested()
        StrayInboundSelfTest.runIfRequested()
        UsbConnectivitySelfTest.runIfRequested()
        UpdaterSelfTest.runIfRequested()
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
                .tint(Compote.Palette.ctaTeal)   // Signal Teal accent + CTA fill enters via .tint
                .preferredColorScheme(appearance.colorScheme)
        }
        // User-resizable window (was `.contentSize`, which locked the window to the content's ideal
        // size — so a tall screen like the Connected hub couldn't grow and clipped with no scrollbar).
        // `.contentMinSize` keeps the OnboardingView min (660×640) as the floor but lets the user resize
        // freely; the step content now scrolls (OnboardingView) so nothing clips. A sensible default so
        // the hub opens tall enough to show most of it before scrolling.
        .windowResizability(.contentMinSize)
        .defaultSize(width: 720, height: 860)

        // Menu-bar home base. Icon reflects the connection state.
        MenuBarExtra {
            MenuBarContent()
                .environment(model)
                .tint(Compote.Palette.ctaTeal)
                .preferredColorScheme(appearance.colorScheme)
        } label: {
            MenuBarLabel(state: model.connectionState)
        }
        .menuBarExtraStyle(.menu)

        // Settings scene (⌘, / SettingsLink target).
        Settings {
            SettingsView()
                .environment(model)
                .tint(Compote.Palette.ctaTeal)
                .preferredColorScheme(appearance.colorScheme)
        }
    }
}

// Prove the local SPM package links: reference public transport/protocol types.
// (No runtime behavior — real establishment lands in Task 3.)
private enum _LinkageCheck {
    static let identityType: DeviceIdentity.Type = DeviceIdentity.self
    static let codecType: FrameCodec.Type = FrameCodec.self
}
