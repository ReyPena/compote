import Foundation
import Network
import CompoteProtocol

public enum FrameTransportError: Error, CustomStringConvertible, Sendable {
    /// A frame read/write did not complete within `BlockingNWFrameTransport.frameTimeout`.
    case timeout(String)

    public var description: String {
        switch self {
        case .timeout(let w): return "frame transport timed out on \(w)"
        }
    }
}

/// Blocking `FrameTransport` over a live, already-`.ready` mutual-TLS `NWConnection`.
///
/// This is the ONE implementation used by both the shipping macOS app (`ListenerService` /
/// `LoopbackPairing` / `RealListenerSelfTest`) and the test/interop rig (`RealListenerHarness`,
/// the `Interop*`/`LoopbackPairing` tests). It wraps `FramedConnection`'s async `send`/`receiveOne`
/// and blocks the calling thread on a `DispatchSemaphore` until each frame is handed off / decoded,
/// turning Network.framework's async byte stream into the synchronous, one-frame-at-a-time contract
/// that `Pairing`/`Connection.establishOrPair` expect.
///
/// The connection's I/O callbacks run on the queue passed to `connection.start(queue:)`, while
/// pairing drives the transport from a *different* thread — so the semaphore wait never deadlocks
/// against the queue that signals it. Pairing uses the transport strictly sequentially (write then
/// read), so no locking beyond `FramedConnection`'s own buffer lock is required.
public final class BlockingNWFrameTransport: FrameTransport, @unchecked Sendable {
    private let framed: FramedConnection

    /// Comfortably above the peers' `PAIRING_TIMEOUT`/`soTimeout` (120s) so a normal slow-but-live
    /// handshake never trips it, but a true stall (peer holds the socket open and sends nothing)
    /// fails loud instead of hanging the pairing thread forever.
    public static let frameTimeout: TimeInterval = 130

    public init(connection: NWConnection) {
        self.framed = FramedConnection(connection: connection)
    }

    public func writeFrame(_ env: CompoteEnvelope) throws {
        let sem = DispatchSemaphore(value: 0)
        var sendError: Error?
        framed.send(env) { error in sendError = error; sem.signal() }
        if sem.wait(timeout: .now() + Self.frameTimeout) == .timedOut {
            throw FrameTransportError.timeout("writeFrame")
        }
        if let sendError { throw sendError }
    }

    public func readFrame() throws -> CompoteEnvelope? {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<CompoteEnvelope, Error>?
        framed.receiveOne { r in result = r; sem.signal() }
        if sem.wait(timeout: .now() + Self.frameTimeout) == .timedOut {
            throw FrameTransportError.timeout("readFrame")
        }
        switch result! {
        case .success(let env):
            return env
        case .failure(let error):
            // A clean EOF at a frame boundary is `nil` (JVM `FrameStream.read` parity); anything
            // else is a genuine transport error.
            if case FrameError.truncated = error { return nil }
            throw error
        }
    }
}
