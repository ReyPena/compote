import XCTest
import CompoteTransport
@testable import Compote

/// Covers `LaunchRoute.decide` (pure routing), the `FileRememberedDeviceStore` file round-trip +
/// clear + soft-fail, the in-memory store, and `IdentityStore.loadOrCreate` stability across loads.
@MainActor
final class StoresTests: XCTestCase {

    // MARK: - LaunchRoute.decide

    func testLaunchRouteDecide() {
        let pinned: (String) -> Bool = { _ in true }
        let unpinned: (String) -> Bool = { _ in false }
        XCTAssertEqual(LaunchRoute.decide(remembered: nil, isPinned: pinned), .onboarding)

        let empty = RememberedDevice(deviceID: "", name: "x", manufacturer: "", model: "", capabilities: [])
        XCTAssertEqual(LaunchRoute.decide(remembered: empty, isPinned: pinned), .onboarding)

        let dev = RememberedDevice(deviceID: "phone-1", name: "Rey's Pixel 8", manufacturer: "Google",
                                   model: "Pixel 8", capabilities: [Capability.battery])
        XCTAssertEqual(LaunchRoute.decide(remembered: dev, isPinned: pinned), .resume(dev))
        XCTAssertEqual(LaunchRoute.decide(remembered: dev, isPinned: unpinned), .onboarding,
                       "roster present but no matching pin ⇒ never a dead resume")
    }

    // MARK: - Remembered stores

    func testInMemoryRememberedStoreRoundTrip() {
        let store = InMemoryRememberedDeviceStore()
        XCTAssertNil(store.load())
        let dev = RememberedDevice(deviceID: "d1", name: "P", manufacturer: "G", model: "8", capabilities: ["ping"])
        store.save(dev)
        XCTAssertEqual(store.load(), dev)
        store.clear()
        XCTAssertNil(store.load())
    }

    func testInMemoryRememberedStoreSeedInitial() {
        let dev = RememberedDevice(deviceID: "seed", name: "P", manufacturer: "", model: "", capabilities: [])
        XCTAssertEqual(InMemoryRememberedDeviceStore(dev).load(), dev)
    }

    func testFileRememberedStoreRoundTripAndClear() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("compote-remember-\(UUID().uuidString)")
            .appendingPathComponent("remembered.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let store = FileRememberedDeviceStore(url: url)
        XCTAssertNil(store.load(), "missing file soft-fails to nil")
        let dev = RememberedDevice(deviceID: "phone-xyz", name: "Rey's Pixel 8", manufacturer: "Google",
                                   model: "Pixel 8", capabilities: [Capability.battery, Capability.ping])
        store.save(dev)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        // A fresh instance over the same file reads it back (persistence across "launches").
        XCTAssertEqual(FileRememberedDeviceStore(url: url).load(), dev)

        store.clear()
        XCTAssertNil(store.load())
    }

    func testFileRememberedStoreDecodeGarbageIsNil() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("compote-remember-\(UUID().uuidString)")
            .appendingPathComponent("remembered.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try? "not json".data(using: .utf8)!.write(to: url)
        XCTAssertNil(FileRememberedDeviceStore(url: url).load())
    }

    // MARK: - IdentityStore

    func testIdentityStoreIsStableAcrossLoads() {
        let a = IdentityStore.loadOrCreate()
        let b = IdentityStore.loadOrCreate()
        XCTAssertEqual(a.deviceID, b.deviceID)
        XCTAssertEqual(a.certificateDER, b.certificateDER)
        XCTAssertFalse(a.deviceID.isEmpty)
        XCTAssertNotEqual(IdentityStore.lastBackend, "none")
    }
}
