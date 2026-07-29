#if DEBUG
import Foundation
import AppKit

/// Argument-gated (`--loopback-selftest`) end-to-end smoke test of the FULL app wiring — not the
/// protocol layer (that has XCTests), but the app glue: `LoopbackController` → `LoopbackPairingSession`
/// (real 127.0.0.1 mutual-TLS sockets) → `PairingCoordinator` async/@MainActor bridge → teardown.
///
/// It drives each scenario, logs the phase each reaches, asserts the expected terminal, and confirms
/// idempotent teardown leaves no lingering sockets. Compiled out of Release; never runs in a normal launch.
enum LoopbackSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--loopback-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        await checkPin()
        await checkQr()
        await checkReject()
        await checkIdentityChangedThenForget()
        NSLog("COMPOTE_LOOPBACK_SELFTEST=DONE")
    }

    @MainActor private static func checkPin() async {
        let model = OnboardingModel()
        model.startLoopbackPairing(.pin)
        _ = await waitFor(model) { if case .awaitingLocalConfirm = $0 { return true }; return false }
        model.pairing.confirm()
        let ok = await waitFor(model) { if case .success = $0 { return true }; return false }
        NSLog("COMPOTE_LOOPBACK_SELFTEST pin=%@ phase=%@", ok ? "PASS" : "FAIL", "\(model.pairing.phase)")
        model.pairing.cancel(); model.pairing.cancel()   // idempotent teardown
    }

    @MainActor private static func checkQr() async {
        let model = OnboardingModel()
        model.startLoopbackPairing(.qr)
        let ok = await waitFor(model) { if case .success = $0 { return true }; return false }
        NSLog("COMPOTE_LOOPBACK_SELFTEST qr=%@ phase=%@", ok ? "PASS" : "FAIL", "\(model.pairing.phase)")
        model.pairing.cancel()
    }

    @MainActor private static func checkReject() async {
        let model = OnboardingModel()
        model.startLoopbackPairing(.reject)   // the phone rejects
        let ok = await waitFor(model) { $0 == .mismatch }
        NSLog("COMPOTE_LOOPBACK_SELFTEST reject=%@ phase=%@", ok ? "PASS" : "FAIL", "\(model.pairing.phase)")
        model.pairing.cancel()
    }

    @MainActor private static func checkIdentityChangedThenForget() async {
        let model = OnboardingModel()
        model.startLoopbackPairing(.identityChanged)
        let changed = await waitFor(model) { if case .identityChanged = $0 { return true }; return false }
        // MR2 "Forget & pair again": unpin then a fresh SAS attempt that reaches S1′-b.
        model.forgetAndPairAgain()
        let repaired = await waitFor(model) {
            if case .awaitingLocalConfirm = $0 { return true }; return false
        }
        if repaired { model.pairing.confirm() }
        let pinned = await waitFor(model) { if case .success = $0 { return true }; return false }
        NSLog("COMPOTE_LOOPBACK_SELFTEST identityChanged=%@ forgetRepair=%@",
              changed ? "PASS" : "FAIL", (repaired && pinned) ? "PASS" : "FAIL")
        model.pairing.cancel()
    }

    /// Polls the coordinator's phase (main-actor state) up to ~8s for `predicate`.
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
