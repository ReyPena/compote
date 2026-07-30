#if DEBUG
import Foundation
import AppKit

/// Argument-gated (`--appstate-selftest`) verification of the menu-bar wiring added in Task 4.
///
/// The Xcode app target has no XCTest bundle (the automation host can't run the usual test harness,
/// which is why the project verifies app-level glue via these in-process, PASS/FAIL-logging self-tests,
/// exactly like `LoopbackSelfTest`). Two layers:
///  A) PURE: `AppState`'s session→indicator projection + status strings (the `screenForResult` analogue).
///  B) LIVE: the same `PairingCoordinator → AppState` seam the app wires, driven by the loopback so the
///     indicator provably flips connected on a real PINNED and not-paired on Forget — no optimistic flag.
///
/// Compiled out of Release; never runs in a normal launch.
enum AppStateSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--appstate-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        pureTransitions()
        await liveWiring()
        NSLog("COMPOTE_APPSTATE_SELFTEST=DONE")
    }

    // MARK: - A) Pure transitions (unit-level, no transport)

    @MainActor private static func pureTransitions() {
        let app = AppState()

        // fresh → not paired
        check("fresh.indicator", app.connectionState == .unpaired)
        check("fresh.symbol", app.connectionState.symbolName == "circle.dashed")
        check("fresh.status", app.statusLine == "No device paired")
        check("fresh.name", app.pairedDeviceName == nil)

        // pair → connected
        app.peerPaired(name: "Pixel 8")
        check("pair.indicator", app.connectionState == .connected)
        check("pair.symbol", app.connectionState.symbolName == "checkmark.circle.fill")
        check("pair.status", app.statusLine == "Connected to Pixel 8")
        check("pair.name", app.pairedDeviceName == "Pixel 8")

        // session dropped → paired, offline
        app.peerWentOffline()
        check("offline.indicator", app.connectionState == .pairedOffline)
        check("offline.status", app.statusLine == "Pixel 8 — offline")

        // forget → not paired
        app.peerForgotten()
        check("forget.indicator", app.connectionState == .unpaired)
        check("forget.status", app.statusLine == "No device paired")
        check("forget.name", app.pairedDeviceName == nil)

        // projection is total + pure for every SessionStatus
        check("proj.connecting", ConnectionState(.connecting(name: "X")) == .connecting)
        check("proj.degraded", ConnectionState(.degraded(name: "X")) == .degraded)
    }

    // MARK: - B) Live wiring (PairingCoordinator → AppState, over the loopback)

    @MainActor private static func liveWiring() async {
        let app = AppState()
        let model = OnboardingModel()
        // Mirror CompoteApp's wiring seam.
        model.appState = app
        model.pairing.onConnected = { [weak model] peer in model?.enterConnected(peer) }
        model.pairing.onForgotten = { app.peerForgotten() }

        // pair→connected: real PINNED over the loopback flips the indicator.
        model.startLoopbackPairing(.pin)
        _ = await waitFor(model) { if case .awaitingLocalConfirm = $0 { return true }; return false }
        check("live.beforeConfirm", app.connectionState == .unpaired)   // no optimistic connect
        model.pairing.confirm()
        _ = await waitFor(model) { if case .success = $0 { return true }; return false }
        check("live.pair.indicator", app.connectionState == .connected)
        check("live.pair.name", app.pairedDeviceName == "Pixel 8")

        // forget→not-paired: MR2 unpin flips the indicator back the instant we forget.
        model.forgetAndPairAgain()
        check("live.forget.indicator", app.connectionState == .unpaired)
        check("live.forget.name", app.pairedDeviceName == nil)

        model.pairing.cancel()
    }

    // MARK: - helpers

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_APPSTATE_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }

    @MainActor private static func waitFor(_ model: OnboardingModel,
                                           _ predicate: (PairingPhase) -> Bool) async -> Bool {
        for _ in 0..<160 {
            if predicate(model.pairing.phase) { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}
#endif
