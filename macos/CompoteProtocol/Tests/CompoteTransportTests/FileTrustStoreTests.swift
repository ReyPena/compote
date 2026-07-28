import XCTest
@testable import CompoteTransport

final class FileTrustStoreTests: XCTestCase {
    private func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory
            .appendingPathComponent("compote-fts-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    func testPinsSurviveReload() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        try FileTrustStore(directory: dir).pin(deviceID: "peer/with:odd*chars", certificateDER: [1, 2, 3])
        let reloaded = try FileTrustStore(directory: dir)
        XCTAssertEqual(reloaded.evaluate(deviceID: "peer/with:odd*chars", presentedDER: [1, 2, 3]), .trusted)
    }

    func testUnpinRemovesFromDisk() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        try s.pin(deviceID: "p", certificateDER: [1])
        s.unpin(deviceID: "p")
        XCTAssertEqual(try FileTrustStore(directory: dir).evaluate(deviceID: "p", presentedDER: [1]), .unknown)
    }

    func testCorruptDerFileDoesNotCrashConstruction() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        try s.pin(deviceID: "good", certificateDER: [1, 2, 3])
        // drop a garbage .der + bogus index line
        try Data([0xFF, 0xFF]).write(to: dir.appendingPathComponent("deadbeef.der"))
        // construction must not throw, and the valid pin still loads
        let reloaded = try FileTrustStore(directory: dir)
        XCTAssertEqual(reloaded.evaluate(deviceID: "good", presentedDER: [1, 2, 3]), .trusted)
    }

    func testPinRejectsControlCharsInDeviceID() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        XCTAssertThrowsError(try s.pin(deviceID: "bad\nid", certificateDER: [1]))
    }
}
