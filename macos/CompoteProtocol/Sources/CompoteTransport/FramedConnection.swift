import Foundation
import Network
import CompoteProtocol

/// Sends and receives length-prefixed `CompoteEnvelope` frames over an established
/// `NWConnection` (e.g. a Task-1 `TlsEndpoint` mutual-TLS connection).
///
/// Framing itself (uvarint length prefix + protobuf body) is delegated entirely to
/// `CompoteProtocol.FrameCodec` — this type only owns the streaming/buffering concern of
/// turning a byte stream from `NWConnection.receive` into discrete decoded frames.
public final class FramedConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue

    private let lock = NSLock()
    private var buffer: [UInt8] = []

    public init(connection: NWConnection, queue: DispatchQueue = .global()) {
        self.connection = connection
        // `queue` is currently unused/reserved; callback execution is governed by the queue passed to `connection.start(queue:)`.
        self.queue = queue
    }

    /// Encodes `env` via `FrameCodec.encode` and writes it to the connection.
    public func send(_ env: CompoteEnvelope, completion: @escaping (Error?) -> Void) {
        do {
            let frame = try FrameCodec.encode(env)
            connection.send(content: Data(frame), completion: .contentProcessed { error in
                completion(error)
            })
        } catch {
            completion(error)
        }
    }

    /// Delivers exactly one decoded `CompoteEnvelope` (or a failure) to `handler`.
    ///
    /// Bytes already buffered from a previous call are tried first; if no complete frame is
    /// available yet, more bytes are read from the connection until one is, the connection
    /// hits EOF, or a genuinely malformed/oversize frame is detected.
    public func receiveOne(_ handler: @escaping (Result<CompoteEnvelope, Error>) -> Void) {
        var delivered = false
        let deliver: (Result<CompoteEnvelope, Error>) -> Void = { result in
            // Guard against double-delivery across the recursive receive path.
            guard !delivered else { return }
            delivered = true
            handler(result)
        }

        // 1. A complete frame may already be sitting in the buffer (e.g. two frames arrived
        //    in one prior `receive` chunk). Try that before touching the socket.
        switch tryDecodeFromBuffer() {
        case .decoded(let env):
            deliver(.success(env))
            return
        case .malformed(let error):
            deliver(.failure(error))
            return
        case .needMoreBytes:
            break
        }

        readMoreAndDecode(deliver: deliver)
    }

    private enum DecodeAttempt {
        case decoded(CompoteEnvelope)
        case malformed(Error)
        case needMoreBytes
    }

    /// Attempts to decode one frame from `buffer` under the lock. Never calls out while
    /// holding the lock — the result is extracted first, the lock released, and only then
    /// (by the caller) acted upon.
    private func tryDecodeFromBuffer() -> DecodeAttempt {
        lock.lock()
        let snapshot = buffer
        var idx = 0
        let attempt: DecodeAttempt
        do {
            let env = try FrameCodec.decode(snapshot, &idx)
            buffer.removeFirst(idx)
            attempt = .decoded(env)
        } catch FrameError.truncated {
            attempt = .needMoreBytes
        } catch {
            attempt = .malformed(error)
        }
        lock.unlock()
        return attempt
    }

    private func readMoreAndDecode(deliver: @escaping (Result<CompoteEnvelope, Error>) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in

            if let error = error {
                deliver(.failure(error))
                return
            }

            if let data = data, !data.isEmpty {
                self.lock.lock()
                self.buffer.append(contentsOf: data)
                self.lock.unlock()
            }

            switch self.tryDecodeFromBuffer() {
            case .decoded(let env):
                deliver(.success(env))
                return
            case .malformed(let decodeError):
                deliver(.failure(decodeError))
                return
            case .needMoreBytes:
                break
            }

            if isComplete {
                // EOF with no full frame buffered: the peer closed mid-frame (or sent nothing).
                deliver(.failure(FrameError.truncated))
                return
            }

            // Not enough bytes yet and the connection is still open: keep receiving.
            self.readMoreAndDecode(deliver: deliver)
        }
    }
}
