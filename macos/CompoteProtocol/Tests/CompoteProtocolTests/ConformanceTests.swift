import XCTest
@testable import CompoteProtocol

final class ConformanceTests: XCTestCase {
    private func fixturesRoot() -> URL {
        if let p = ProcessInfo.processInfo.environment["COMPOTE_FIXTURES"] {
            return URL(fileURLWithPath: p)
        }
        var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("proto/fixtures")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            dir = dir.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: "proto/fixtures")
    }

    private func binFiles(_ sub: String) throws -> [URL] {
        let dir = fixturesRoot().appendingPathComponent(sub)
        return try FileManager.default
            .contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "bin" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func testValidFixturesRoundTrip() throws {
        let files = try binFiles("valid")
        XCTAssertFalse(files.isEmpty, "no valid fixtures at \(fixturesRoot().path)/valid")
        for file in files {
            let bytes = [UInt8](try Data(contentsOf: file))
            var idx = 0
            let env = try FrameCodec.decode(bytes, &idx)
            XCTAssertEqual(idx, bytes.count, "trailing bytes in \(file.lastPathComponent)")
            let re = try FrameCodec.encode(env)
            XCTAssertEqual(re, bytes, "round-trip mismatch for \(file.lastPathComponent)")
        }
    }

    func testInvalidFixturesRejected() throws {
        let files = try binFiles("invalid")
        XCTAssertFalse(files.isEmpty, "no invalid fixtures at \(fixturesRoot().path)/invalid")
        for file in files {
            let bytes = [UInt8](try Data(contentsOf: file))
            var idx = 0
            XCTAssertThrowsError(try FrameCodec.decode(bytes, &idx),
                                 "\(file.lastPathComponent) should be rejected")
        }
    }
}
