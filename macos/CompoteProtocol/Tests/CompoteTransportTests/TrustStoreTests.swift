import XCTest
@testable import CompoteTransport

final class TrustStoreTests: XCTestCase {
    func testUnknownUntilPinned() {
        let s = InMemoryTrustStore()
        XCTAssertEqual(s.evaluate(deviceID: "A", presentedDER: [1, 2, 3]), .unknown)
        XCTAssertNil(s.pinned(deviceID: "A"))
    }
    func testTrustedWhenSameBytes() throws {
        let s = InMemoryTrustStore()
        try s.pin(deviceID: "A", certificateDER: [1, 2, 3])
        XCTAssertEqual(s.evaluate(deviceID: "A", presentedDER: [1, 2, 3]), .trusted)
    }
    func testChangedWhenDifferentBytesForSameID() throws {
        let s = InMemoryTrustStore()
        try s.pin(deviceID: "A", certificateDER: [1, 2, 3])
        XCTAssertEqual(s.evaluate(deviceID: "A", presentedDER: [9, 9, 9]), .changed)
    }
    func testUnpinResetsToUnknown() throws {
        let s = InMemoryTrustStore()
        try s.pin(deviceID: "A", certificateDER: [1, 2, 3])
        s.unpin(deviceID: "A")
        XCTAssertEqual(s.evaluate(deviceID: "A", presentedDER: [1, 2, 3]), .unknown)
    }
    func testConcurrentPinsAllPresent() {
        let s = InMemoryTrustStore()
        let group = DispatchGroup()
        for i in 0..<200 {
            DispatchQueue.global().async(group: group) {
                try? s.pin(deviceID: "dev-\(i)", certificateDER: [UInt8(i % 256)])
            }
        }
        group.wait()
        for i in 0..<200 {
            XCTAssertEqual(s.evaluate(deviceID: "dev-\(i)", presentedDER: [UInt8(i % 256)]), .trusted)
        }
    }
}
