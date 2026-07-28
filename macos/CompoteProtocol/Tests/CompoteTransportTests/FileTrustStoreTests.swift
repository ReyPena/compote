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

        // Step 1: Pin a valid entry
        let s = try FileTrustStore(directory: dir)
        try s.pin(deviceID: "good", certificateDER: [1, 2, 3])

        // Step 2: Inject a referenced-but-missing entry by appending to index.tsv
        let indexURL = dir.appendingPathComponent("index.tsv")
        let currentIndex = try String(contentsOf: indexURL, encoding: .utf8)
        let corruptedIndex = currentIndex + "\ndeadbeefhash\tbadpeer"
        try corruptedIndex.write(to: indexURL, atomically: true, encoding: .utf8)
        // Note: "deadbeefhash.der" is NOT created, so Data(contentsOf:) will fail

        // Step 3: Construct fresh FileTrustStore — must not throw despite missing entry
        let reloaded = try FileTrustStore(directory: dir)

        // Step 4: Valid pin still loads as trusted (proves bad entry was skipped per-entry, not abandoned wholesale)
        XCTAssertEqual(reloaded.evaluate(deviceID: "good", presentedDER: [1, 2, 3]), .trusted)

        // Step 5: Corrupt/missing entry was skipped, not partially loaded
        XCTAssertEqual(reloaded.evaluate(deviceID: "badpeer", presentedDER: [0]), .unknown)
    }

    func testPinRejectsControlCharsInDeviceID() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        XCTAssertThrowsError(try s.pin(deviceID: "bad\nid", certificateDER: [1]))
    }
}
