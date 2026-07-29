#if DEBUG
import Foundation
import AppKit
import CompoteTransport

/// Argument-gated (`--identity-selftest`) proof that the persisted `DeviceIdentity` is stable: it
/// loads the identity twice and asserts byte-identical cert DER + deviceID, and logs the cert
/// fingerprint (SHA-256 of leaf DER) so two separate launches can be compared for equality. On the
/// first launch this also persists the identity; every later launch must log the SAME fingerprint.
enum IdentitySelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--identity-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            let a = IdentityStore.loadOrCreate()
            let backend = IdentityStore.lastBackend
            let b = IdentityStore.loadOrCreate()   // second load must match the first exactly
            let same = a.certificateDER == b.certificateDER && a.deviceID == b.deviceID
            let fp = QrToken.fingerprint(Data(a.certificateDER))
            NSLog("COMPOTE_IDENTITY_SELFTEST=%@ deviceID=%@ fp=%@ backend=%@",
                  same ? "PASS" : "FAIL", a.deviceID, fp, backend)
            NSApp.terminate(nil)
        }
    }
}
#endif
