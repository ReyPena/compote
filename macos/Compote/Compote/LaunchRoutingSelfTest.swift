#if DEBUG
import Foundation
import AppKit
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--launch-routing-selftest`) verification of the steady-state launch routing added
/// for remembered devices: a device paired in a prior run SKIPS onboarding and resumes to the
/// Connected/Reconnecting screen; a first run (no pair) runs onboarding; and a real pair persists the
/// remembered device so the next launch shows it before reconnect completes.
///
/// Two layers, mirroring `AppStateSelfTest`:
///  A) PURE: `LaunchRoute.decide(remembered:)` — the testable routing function (paired→resume,
///     unpaired/empty→onboarding).
///  B) MODEL: `OnboardingModel.routeOnLaunch()` over an injected in-memory store — asserts the resume
///     path sets `.connected` + the "Reconnecting…" indicator + the remembered device, the onboarding
///     path stays on `.welcome`, and that `enterConnected` persists the device for a later relaunch.
///
/// Compiled out of Release; never runs in a normal launch.
enum LaunchRoutingSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--launch-routing-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() {
        pureDecision()
        modelRouting()
        NSLog("COMPOTE_LAUNCH_ROUTING_SELFTEST=DONE")
    }

    // MARK: - A) Pure routing decision

    @MainActor private static func pureDecision() {
        let pinned: (String) -> Bool = { _ in true }
        let unpinned: (String) -> Bool = { _ in false }
        check("decide.nil", LaunchRoute.decide(remembered: nil, isPinned: pinned) == .onboarding)
        let empty = RememberedDevice(deviceID: "", name: "x", manufacturer: "", model: "", capabilities: [])
        check("decide.empty-id", LaunchRoute.decide(remembered: empty, isPinned: pinned) == .onboarding)
        let dev = RememberedDevice(deviceID: "phone-1", name: "Rey's Pixel 8",
                                   manufacturer: "Google", model: "Pixel 8", capabilities: [Capability.battery])
        check("decide.paired", LaunchRoute.decide(remembered: dev, isPinned: pinned) == .resume(dev))
        // Roster present but NO matching pin → onboarding (never a dead resume).
        check("decide.unpinned", LaunchRoute.decide(remembered: dev, isPinned: unpinned) == .onboarding)
    }

    // MARK: - B) Model-level routing + persistence

    @MainActor private static func modelRouting() {
        // Unpaired: empty store → onboarding, no network, resting on .welcome.
        let emptyStore = InMemoryRememberedDeviceStore()
        let app1 = AppState()
        let model1 = OnboardingModel(rememberedStore: emptyStore)
        model1.appState = app1
        let route1 = model1.routeOnLaunch()
        check("unpaired.route", route1 == .onboarding)
        check("unpaired.step", model1.step == .welcome)
        check("unpaired.device-nil", app1.device == nil)
        check("unpaired.indicator", app1.connectionState == .unpaired)

        // Persist: a real pair (enterConnected) writes the remembered device.
        let store = InMemoryRememberedDeviceStore()
        let app2 = AppState()
        let model2 = OnboardingModel(rememberedStore: store)
        model2.appState = app2
        let peer = PairedPeer(deviceID: "phone-xyz", name: "Rey's Pixel 8", manufacturer: "Google",
                              model: "Pixel 8", capabilities: [Capability.battery, Capability.ping],
                              channel: nil)
        model2.enterConnected(peer)
        check("persist.saved-id", store.load()?.deviceID == "phone-xyz")
        check("persist.saved-name", store.load()?.name == "Rey's Pixel 8")

        // Roster present but the pin is GONE (external trust clear / partial loss): must NOT resume
        // into a dead reconnect — fall back to onboarding.
        let appNoPin = AppState()
        let modelNoPin = OnboardingModel(rememberedStore: store, trustStore: InMemoryTrustStore())
        modelNoPin.appState = appNoPin
        let routeNoPin = modelNoPin.routeOnLaunch()
        check("unpinned.route", routeNoPin == .onboarding)
        check("unpinned.step", modelNoPin.step == .welcome)
        check("unpinned.device-nil", appNoPin.device == nil)

        // Relaunch WITH the pin still present: a fresh model over the SAME store + a trust store that
        // holds the pin resumes to Connected/Reconnecting and shows the device immediately
        // (indicator "Connecting" == reconnecting).
        let trust = InMemoryTrustStore()
        try? trust.pin(deviceID: "phone-xyz", certificateDER: [0x30, 0x01, 0x02])
        let app3 = AppState()
        let model3 = OnboardingModel(rememberedStore: store, trustStore: trust)
        model3.appState = app3
        let route3 = model3.routeOnLaunch()
        if case .resume(let r) = route3 { check("resume.route", r.deviceID == "phone-xyz") }
        else { check("resume.route", false) }
        check("resume.step", model3.step == .connected)
        check("resume.indicator", app3.connectionState == .connecting)
        check("resume.device-name", app3.device?.name == "Rey's Pixel 8")
        check("resume.device-id", model3.connectedDeviceID == "phone-xyz")
        model3.listener.stop()   // tear down the listener the resume path started (no leak).

        // Forget: clears the remembered device so the NEXT launch runs onboarding again.
        model3.forgetPeer()
        check("forget.cleared", store.load() == nil)
        check("forget.reroutes-onboarding",
              LaunchRoute.decide(remembered: store.load(), isPinned: { _ in true }) == .onboarding)
    }

    // MARK: - helpers

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_LAUNCH_ROUTING_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }
}
#endif
