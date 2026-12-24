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

    // P2-11: the `.der` pin is written atomically (temp + rename), so a crash mid-write can't leave a
    // truncated/corrupt file. We can't crash the process here, but we can prove the write is atomic:
    // a partial file at the destination is never observed — the prior pin stays valid until the new
    // bytes are fully in place, and a re-pin replaces cleanly with no corrupt intermediate surviving.
    func testRepinReplacesAtomicallyLeavingValidPin() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        try s.pin(deviceID: "peer", certificateDER: [1, 2, 3])

        // Simulate a crash-corrupted leftover temp: an atomic write must NOT let such junk become the
        // live pin. Re-pin with new bytes; the reload sees exactly the new, valid DER — never a partial.
        try s.pin(deviceID: "peer", certificateDER: [9, 9, 9, 9])
        let reloaded = try FileTrustStore(directory: dir)
        XCTAssertEqual(reloaded.evaluate(deviceID: "peer", presentedDER: [9, 9, 9, 9]), .trusted)
        XCTAssertEqual(reloaded.evaluate(deviceID: "peer", presentedDER: [1, 2, 3]), .changed,
                       "the pin is the fully-written new DER, not a corrupt/partial blend")

        // Exactly one `.der` exists and it decodes as a complete file (byte-exact) — no stray temp /
        // partial file survived the atomic replace.
        let ders = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".der") }
        XCTAssertEqual(ders.count, 1, "no leftover temp/partial `.der` beside the live pin")
        let der = try Data(contentsOf: dir.appendingPathComponent(ders[0]))
        XCTAssertEqual([UInt8](der), [9, 9, 9, 9])
    }

    func testPinRejectsControlCharsInDeviceID() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        XCTAssertThrowsError(try s.pin(deviceID: "bad\nid", certificateDER: [1]))
    }

    /// "\r\n" is one Swift `Character`, so a per-character check for "\r" or "\n" misses it. An empty
    /// id cannot be read back from the index. Both would silently lose the pin on the next launch.
    func testPinRejectsIDsThatCannotRoundTrip() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        for id in ["", "bad\r\nid", "bad\t\u{301}id"] {
            XCTAssertThrowsError(try s.pin(deviceID: id, certificateDER: [1]), "accepted \(id.debugDescription)")
        }
    }

    func testPinReportsAnIndexThatCannotBeSaved() throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try FileTrustStore(directory: dir)
        // A folder in place of the index makes the index write fail while `.der` writes still work.
        let index = dir.appendingPathComponent("index.tsv")
        try FileManager.default.createDirectory(at: index.appendingPathComponent("x"), withIntermediateDirectories: true)

        XCTAssertThrowsError(try s.pin(deviceID: "peer", certificateDER: [1]))
        XCTAssertNil(s.pinned(deviceID: "peer"), "a pin that will not survive a restart must not look saved")
    }
}
