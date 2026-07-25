import XCTest
import CompoteProtocol

final class GeneratedTypesTests: XCTestCase {
    func testBuildsIdentity() {
        var id = CompoteIdentity()
        id.displayName = "Phone"
        id.deviceType = .phone
        XCTAssertEqual(id.displayName, "Phone")
        XCTAssertEqual(id.deviceType, .phone)
    }
}
