import XCTest
import Crypto
import X509
@testable import CompoteTransport

final class DeviceIdentityTests: XCTestCase {
    func testGeneratesSelfSignedP256CertBoundToDeviceID() throws {
        let id = try DeviceIdentity.generate(deviceID: "dev-123")
        XCTAssertEqual(id.deviceID, "dev-123")
        // subject CN carries the deviceID, and issuer == subject (self-signed)
        XCTAssertEqual(id.certificate.subject, id.certificate.issuer)
        XCTAssertTrue(String(describing: id.certificate.subject).contains("dev-123"))
        // P-256 public key
        XCTAssertNotNil(P256.Signing.PublicKey(id.certificate.publicKey))
        // DER is non-empty and stable across two reads
        XCTAssertFalse(id.certificateDER.isEmpty)
        XCTAssertEqual(id.certificateDER, id.certificateDER)
    }

    func testDistinctGenerationsHaveDistinctDeviceIDsAndCerts() throws {
        let a = try DeviceIdentity.generate()
        let b = try DeviceIdentity.generate()
        XCTAssertNotEqual(a.deviceID, b.deviceID)
        XCTAssertNotEqual(a.certificateDER, b.certificateDER)
    }

    /// Persistence round-trip: `restore` from the raw key + cert DER yields a byte-identical
    /// identity (same cert DER, same public key), so a paired peer sees a STABLE cert — this is the
    /// property that lets pins survive an app relaunch (no false IDENTITY_CHANGED on reconnect).
    func testRestoreProducesByteIdenticalIdentity() throws {
        let original = try DeviceIdentity.generate(deviceID: "persist-1")
        let restored = try DeviceIdentity.restore(
            deviceID: original.deviceID,
            privateKeyRaw: original.privateKeyRaw,
            certificateDER: Data(original.certificateDER))
        XCTAssertEqual(original.deviceID, restored.deviceID)
        XCTAssertEqual(original.certificateDER, restored.certificateDER)
        XCTAssertEqual(original.privateKeyRaw, restored.privateKeyRaw)
        // And the restored key still matches the cert's public key (usable for the TLS handshake).
        XCTAssertEqual(original.privateKey.publicKey.rawRepresentation,
                       restored.privateKey.publicKey.rawRepresentation)
    }
}
