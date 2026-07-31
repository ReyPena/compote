#if DEBUG
import Foundation
import Network
import AppKit
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--listener-port-selftest`) proof of the STABLE-listener-port fix (architect H3):
/// the Mac used to bind a fresh ephemeral port each launch, advertised only over mDNS, so a paired
/// phone's stored `host:port` went stale after a Mac restart on an mDNS-blocked network. Now the port
/// is persisted and reused. This drives the REAL `ListenerService` and asserts:
///
///  A. `FileListenerPortStore` round-trips a saved port (and rejects the `0` sentinel).
///  B. Two successive `ListenerService` inits sharing one store bind the SAME port (this FAILS on the
///     old ephemeral behavior, where each launch drew a different port).
///  C. The advertised port equals the bound port equals the persisted port.
///  D. A persisted port already TAKEN by a live listener makes a second `ListenerService` fall back to
///     a fresh port and RE-PERSIST it (so the phone can re-link via mDNS / re-pair).
///
/// Compiled out of Release.
enum ListenerPortSelfTest {
    private final class Box<T>: @unchecked Sendable { var value: T? }

    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--listener-port-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    private static func awaitValue<T>(_ box: Box<T>, timeout: TimeInterval) async -> T? {
        let steps = Int(timeout / 0.05)
        for _ in 0..<steps {
            if let v = box.value { return v }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return box.value
    }

    /// Starts a `ListenerService` on `store` and returns the port it ends up advertising (nil on
    /// timeout — e.g. Local-Network denied in the environment). Captures the advertised port for the
    /// advertised==bound check.
    @MainActor private static func startAndAwaitPort(
        _ store: ListenerPortStoring, name: String
    ) -> (service: ListenerService, portBox: Box<UInt16>) {
        let device = (try? DeviceIdentity.generate(deviceID: "mac-\(name)"))!
        let service = ListenerService(device: device, identity: identity("mac-\(name)"),
                                      trustStore: InMemoryTrustStore(),
                                      friendlyName: "Compote-\(name)", portStore: store)
        let portBox = Box<UInt16>()
        service.onAdvertising = { _, port in if portBox.value == nil { portBox.value = port } }
        service.start()
        return (service, portBox)
    }

    @MainActor private static func perform() async {
        var pass = true

        // A. File store round-trip (+ rejects the 0 sentinel).
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("compote-portstore-\(UUID().uuidString).json")
        let fileStore = FileListenerPortStore(url: tmp)
        fileStore.save(49_712)
        let roundTrip = fileStore.load() == 49_712
        fileStore.save(0)                                   // sentinel: must NOT overwrite
        let rejectsZero = fileStore.load() == 49_712
        try? FileManager.default.removeItem(at: tmp)
        pass = pass && roundTrip && rejectsZero
        NSLog("COMPOTE_PORT_SELFTEST A roundTrip=%@ rejectsZero=%@",
              roundTrip ? "yes" : "no", rejectsZero ? "yes" : "no")

        // B + C. Same port across two inits sharing one store; advertised == bound == persisted.
        let store = InMemoryListenerPortStore()
        let first = startAndAwaitPort(store, name: "first")
        guard let portA = await awaitValue(first.portBox, timeout: 10) else {
            NSLog("COMPOTE_PORT_SELFTEST=FAIL reason=first-never-advertised (Local-Network denied?)")
            return
        }
        let advEqualsBoundA = first.service.boundPort == portA
        let persistedA = store.load()
        first.service.stop()
        try? await Task.sleep(for: .milliseconds(150))       // let the port free before rebinding it

        let second = startAndAwaitPort(store, name: "second")
        guard let portB = await awaitValue(second.portBox, timeout: 10) else {
            NSLog("COMPOTE_PORT_SELFTEST=FAIL reason=second-never-advertised"); return
        }
        let stablePort = (portA == portB)
        let persistedMatch = (persistedA == portA) && (store.load() == portB)
        pass = pass && advEqualsBoundA && stablePort && persistedMatch
        NSLog("COMPOTE_PORT_SELFTEST B/C portA=%d portB=%d stable=%@ advEqualsBound=%@ persisted=%@",
              Int(portA), Int(portB), stablePort ? "yes" : "no",
              advEqualsBoundA ? "yes" : "no", persistedMatch ? "yes" : "no")

        // D. Taken port → fallback + re-persist. `second` still holds portB; a third service sharing
        //    the same store must fail to bind portB, fall back to a fresh port, and re-persist it.
        let third = startAndAwaitPort(store, name: "third")
        guard let portC = await awaitValue(third.portBox, timeout: 12) else {
            NSLog("COMPOTE_PORT_SELFTEST=FAIL reason=third-never-advertised (fallback stuck?)")
            second.service.stop(); return
        }
        let fellBack = (portC != portB)
        let rePersisted = (store.load() == portC)
        pass = pass && fellBack && rePersisted
        NSLog("COMPOTE_PORT_SELFTEST D takenPort=%d fallbackPort=%d fellBack=%@ rePersisted=%@",
              Int(portB), Int(portC), fellBack ? "yes" : "no", rePersisted ? "yes" : "no")

        second.service.stop()
        third.service.stop()

        NSLog("COMPOTE_PORT_SELFTEST=%@", pass ? "PASS" : "FAIL")
    }

    private static func identity(_ deviceID: String) -> CompoteIdentity {
        var id = CompoteIdentity()
        id.deviceID = deviceID
        id.deviceType = .desktop
        id.protocolVersion = 1
        id.incomingCapabilities = ["ping"]
        id.outgoingCapabilities = ["ping"]
        return id
    }
}
#endif
