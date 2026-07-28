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
}
