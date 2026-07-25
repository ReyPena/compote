import XCTest
import SwiftProtobuf
@testable import CompoteProtocol

final class FrameCodecTests: XCTestCase {
    private func pingEnvelope() -> CompoteEnvelope {
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        var ping = CompotePing()
        ping.message = "hello"
        env.ping = ping
        return env
    }

    func testRoundTrips() throws {
        let env = pingEnvelope()
        let bytes = try FrameCodec.encode(env)
        var idx = 0
        let back = try FrameCodec.decode(bytes, &idx)
        XCTAssertEqual(idx, bytes.count)
        XCTAssertEqual(back, env)
        XCTAssertEqual(back.ping.message, "hello")
    }

    func testEncodeIsLengthPrefixed() throws {
        let env = pingEnvelope()
        let body = [UInt8](try env.serializedData())
        let bytes = try FrameCodec.encode(env)
        XCTAssertEqual(Int(bytes[0]), body.count) // single-byte length for small body
        XCTAssertEqual(Array(bytes[1...]), body)
    }

    func testRejectsTruncatedFrame() {
        let bytes: [UInt8] = [0x05, 0x00, 0x00] // declares 5, supplies 2
        var idx = 0
        XCTAssertThrowsError(try FrameCodec.decode(bytes, &idx))
    }

    func testRejectsOversizeFrame() {
        let bytes: [UInt8] = [0x81, 0x80, 0x80, 0x08] // 16 MiB + 1
        var idx = 0
        XCTAssertThrowsError(try FrameCodec.decode(bytes, &idx)) { error in
            XCTAssertEqual(error as? FrameError, .frameTooLarge(16_777_217))
        }
    }
}
