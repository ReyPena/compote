import XCTest
import Security
@testable import CompoteTransport

final class SecIdentityTests: XCTestCase {
    func testBuildsSecIdentityFromDeviceIdentity() throws {
        let id = try DeviceIdentity.generate(deviceID: "sec-1")
        let secID = try SecIdentityFactory.makeSecIdentity(from: id)
        // The identity yields back a certificate whose DER equals the DeviceIdentity's DER.
        var certRef: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(secID, &certRef), errSecSuccess)
        let der = SecCertificateCopyData(try XCTUnwrap(certRef)) as Data
        XCTAssertEqual([UInt8](der), id.certificateDER,
                       "SecIdentity's cert DER must equal the DeviceIdentity cert DER (on-wire == pinned)")
    }

    /// CARRIED-FORWARD FIX (SecIdentity reuse): repeated `makeSecIdentity` calls for the *same*
    /// `DeviceIdentity` must reuse the previously-built `SecIdentity` rather than writing a fresh
    /// temp keychain (and a fresh on-disk copy of the P-256 private key) every time. This asserts
    /// it precisely by counting the `compote-*.keychain*` files in $TMPDIR: it must grow by
    /// exactly one for the first build, then stay flat across many repeated calls.
    func testSecIdentityIsCachedAndReusedAcrossRepeatedCalls() throws {
        let id = try DeviceIdentity.generate(deviceID: "reuse-\(UUID().uuidString)")

        let before = tempKeychainFileCount()
        let first = try SecIdentityFactory.makeSecIdentity(from: id)
        let afterFirstBuild = tempKeychainFileCount()
        XCTAssertEqual(afterFirstBuild, before + 1,
                       "the first build for a new identity must create exactly one temp keychain")

        for _ in 0..<10 {
            _ = try SecIdentityFactory.makeSecIdentity(from: id)
        }
        let afterManyReuses = tempKeychainFileCount()
        XCTAssertEqual(afterManyReuses, afterFirstBuild,
                       "reusing the same DeviceIdentity must NOT create additional temp keychains")

        // Reused instance still yields the correct (matching) certificate, not merely *a* cert.
        let second = try SecIdentityFactory.makeSecIdentity(from: id)
        XCTAssertEqual(try certDER(of: first), try certDER(of: second))
        XCTAssertEqual(try certDER(of: second), id.certificateDER)
    }

    /// A DIFFERENT DeviceIdentity that happens to reuse a deviceID string is treated as a fresh
    /// identity (cache keyed on deviceID + cert DER, not deviceID alone) rather than silently
    /// handed back a stale SecIdentity for the wrong cert/key pair.
    func testDifferentCertUnderSameDeviceIDIsNotServedFromStaleCache() throws {
        let deviceID = "reuse-collision-\(UUID().uuidString)"
        let first = try DeviceIdentity.generate(deviceID: deviceID)
        let second = try DeviceIdentity.generate(deviceID: deviceID) // same id, different keypair/cert

        let secFirst = try SecIdentityFactory.makeSecIdentity(from: first)
        let secSecond = try SecIdentityFactory.makeSecIdentity(from: second)

        XCTAssertEqual(try certDER(of: secFirst), first.certificateDER)
        XCTAssertEqual(try certDER(of: secSecond), second.certificateDER)
        XCTAssertNotEqual(try certDER(of: secFirst), try certDER(of: secSecond))
    }

    /// The startup sweep is best-effort cleanup of leftovers from a *previous* process that never
    /// reached its `atexit` handler. Called directly (rather than relying on the lazy
    /// once-per-process trigger) so the assertion is deterministic regardless of test order.
    func testSweepRemovesStaleTempKeychainFiles() throws {
        let tmp = NSTemporaryDirectory()
        let stalePath = (tmp as NSString).appendingPathComponent("compote-stale-\(UUID().uuidString).keychain")
        FileManager.default.createFile(atPath: stalePath, contents: Data("stale".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stalePath))

        SecIdentityFactory.sweepStaleTempKeychains()

        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePath),
                       "sweep must remove leftover compote-*.keychain files from a prior process")
    }

    private func tempKeychainFileCount() -> Int {
        let tmp = NSTemporaryDirectory()
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: tmp)) ?? []
        return entries.filter { $0.hasPrefix("compote-") && $0.contains(".keychain") }.count
    }

    private func certDER(of secIdentity: SecIdentity) throws -> [UInt8] {
        var certRef: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(secIdentity, &certRef), errSecSuccess)
        return [UInt8](SecCertificateCopyData(try XCTUnwrap(certRef)) as Data)
    }
}
