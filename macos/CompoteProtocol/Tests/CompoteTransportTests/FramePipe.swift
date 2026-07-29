import Foundation
import CompoteProtocol
@testable import CompoteTransport

/// A thread-safe, blocking byte FIFO — the test analogue of a `PipedInputStream`/`PipedOutputStream`.
final class BytePipe: @unchecked Sendable {
    private let cond = NSCondition()
    private var buffer = [UInt8]()
    private var closed = false

    func write(_ bytes: [UInt8]) {
        cond.lock(); defer { cond.unlock() }
        buffer.append(contentsOf: bytes)
        cond.signal()
    }

    func close() {
        cond.lock(); defer { cond.unlock() }
        closed = true
        cond.broadcast()
    }

    /// Blocks for one byte; returns -1 on EOF.
    func readByte() -> Int {
        cond.lock(); defer { cond.unlock() }
        while buffer.isEmpty && !closed { cond.wait() }
        if buffer.isEmpty { return -1 }
        return Int(buffer.removeFirst())
    }

    /// Blocks until `n` bytes are read; returns nil if EOF hit first.
    func readFully(_ n: Int) -> [UInt8]? {
        var out = [UInt8]()
        out.reserveCapacity(n)
        while out.count < n {
            let b = readByte()
            if b < 0 { return nil }
            out.append(UInt8(b))
        }
        return out
    }
}

/// A `FrameTransport` over a read pipe + write pipe, mirroring the JVM `FrameStream` semantics
/// (varint length prefix, `nil` on clean EOF at a frame boundary).
final class PipeFrameTransport: FrameTransport, @unchecked Sendable {
    private let input: BytePipe
    private let output: BytePipe

    init(input: BytePipe, output: BytePipe) {
        self.input = input
        self.output = output
    }

    /// Creates a cross-connected pair (initiatorSide, responderSide).
    static func pair() -> (PipeFrameTransport, PipeFrameTransport) {
        let a = BytePipe() // initiator -> responder
        let b = BytePipe() // responder -> initiator
        let initiator = PipeFrameTransport(input: b, output: a)
        let responder = PipeFrameTransport(input: a, output: b)
        return (initiator, responder)
    }

    func writeFrame(_ env: CompoteEnvelope) throws {
        output.write(try FrameCodec.encode(env))
    }

    func readFrame() throws -> CompoteEnvelope? {
        // Read the varint length one byte at a time; nil on clean EOF before any byte.
        var shift: UInt64 = 0
        var len: UInt64 = 0
        var started = false
        while true {
            let b = input.readByte()
            if b < 0 {
                if !started { return nil }
                throw FrameError.truncated
            }
            started = true
            len |= UInt64(b & 0x7F) << shift
            if b & 0x80 == 0 { break }
            shift += 7
            if shift >= 64 { throw FrameError.malformedVarint }
        }
        if len > UInt64(FrameCodec.maxFrameBytes) { throw FrameError.frameTooLarge(Int(len)) }
        guard let body = input.readFully(Int(len)) else { throw FrameError.truncated }
        do {
            return try CompoteEnvelope(serializedBytes: body)
        } catch {
            throw FrameError.malformedMessage
        }
    }
}
