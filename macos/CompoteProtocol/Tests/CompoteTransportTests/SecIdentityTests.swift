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
}
