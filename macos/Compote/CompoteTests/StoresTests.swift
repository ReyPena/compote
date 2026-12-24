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

    /// A locked or not yet available Keychain must not be answered by replacing the identity in it:
    /// every paired phone would then report a changed identity.
    func testKeychainReadErrorDoesNotReplaceTheIdentity() throws {
        let file = try XCTUnwrap(AppSupport.directory).appendingPathComponent("identity.json")
        try? FileManager.default.removeItem(at: file)
        var writes = 0
        let locked = IdentityStore.Keychain(read: { (errSecInteractionNotAllowed, nil) },
                                            write: { _ in writes += 1; return true })
        _ = IdentityStore.loadOrCreate(keychain: locked)
        XCTAssertEqual(writes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        let empty = IdentityStore.Keychain(read: { (errSecItemNotFound, nil) },
                                           write: { _ in writes += 1; return true })
        _ = IdentityStore.loadOrCreate(keychain: empty)
        XCTAssertEqual(writes, 1, "a first launch still saves its identity")
    }

    func testFallbackIdentityFileIsPrivateToTheUser() throws {
        let file = try XCTUnwrap(AppSupport.directory).appendingPathComponent("identity.json")
        try? FileManager.default.removeItem(at: file)
        _ = IdentityStore.loadOrCreate()
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    /// The tests run inside the real app, so its default stores must not be the developer's own.
    func testUnitTestsUseTemporaryStorage() throws {
        XCTAssertTrue(AppSupport.isTestHost)
        let directory = try XCTUnwrap(AppSupport.directory)
        XCTAssertTrue(directory.path.hasPrefix(FileManager.default.temporaryDirectory.path))
    }

    // MARK: - IdentityStore plaintext-fallback gating (M-P2-3)

    /// The plaintext container-file fallback is permitted ONLY for a non-team-signed (ad-hoc/dev) build;
    /// a team-signed build must never leak the raw P-256 key to disk, and any non-keychain backend under
    /// a team-signed build is a release blocker.
    func testIdentityFallbackGating() {
        XCTAssertTrue(IdentityStore.allowsPlaintextFallback(hasSigningTeam: false), "ad-hoc dev may use the file")
        XCTAssertFalse(IdentityStore.allowsPlaintextFallback(hasSigningTeam: true), "team-signed must not")

        XCTAssertFalse(IdentityStore.isReleaseBlocking(lastBackend: "keychain", hasSigningTeam: true))
        XCTAssertTrue(IdentityStore.isReleaseBlocking(lastBackend: "file", hasSigningTeam: true))
        XCTAssertTrue(IdentityStore.isReleaseBlocking(lastBackend: "none", hasSigningTeam: true))
        // Ad-hoc/dev is never a release blocker regardless of backend.
        XCTAssertFalse(IdentityStore.isReleaseBlocking(lastBackend: "file", hasSigningTeam: false))
    }
}
