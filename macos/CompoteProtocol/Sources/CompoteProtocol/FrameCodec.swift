import Foundation
import SwiftProtobuf

public enum FrameError: Error, Equatable {
    case truncated
    case frameTooLarge(Int)
    case malformedVarint
    case malformedMessage
}

/// Length-prefixed (uvarint) framing over a serialized `CompoteEnvelope`.
public enum FrameCodec {
    public static let maxFrameBytes = 16 * 1024 * 1024 // 16 MiB

    public static func encode(_ env: CompoteEnvelope) throws -> [UInt8] {
        let body = [UInt8](try env.serializedData())
        var out = [UInt8]()
        writeUvarint(UInt64(body.count), into: &out)
        out.append(contentsOf: body)
        return out
    }

    public static func writeUvarint(_ value: UInt64, into out: inout [UInt8]) {
        var v = value
        while true {
            let b = UInt8(v & 0x7F)
            v >>= 7
            if v == 0 { out.append(b); return }
            out.append(b | 0x80)
        }
    }

    public static func readUvarint(_ bytes: [UInt8], _ index: inout Int) throws -> UInt64 {
        var shift: UInt64 = 0
        var result: UInt64 = 0
        while shift < 64 {
            guard index < bytes.count else { throw FrameError.truncated }
            let b = bytes[index]; index += 1
            result |= UInt64(b & 0x7F) << shift
            if b & 0x80 == 0 { return result }
            shift += 7
        }
        throw FrameError.malformedVarint
    }

    /// Decodes exactly one frame starting at `index`, advancing it past the frame.
    public static func decode(_ bytes: [UInt8], _ index: inout Int) throws -> CompoteEnvelope {
        let len = try readUvarint(bytes, &index)
        if len > UInt64(maxFrameBytes) {
            throw FrameError.frameTooLarge(len > UInt64(Int.max) ? maxFrameBytes : Int(len))
        }
        let end = index + Int(len)
        guard end <= bytes.count else { throw FrameError.truncated }
        let body = Array(bytes[index..<end])
        index = end
        do {
            return try CompoteEnvelope(serializedBytes: body)
        } catch {
            throw FrameError.malformedMessage
        }
    }
}
