import Foundation
import CompoteProtocol

/// A synchronous, blocking bidirectional stream of length-prefixed `CompoteEnvelope` frames —
/// the Swift analogue of the JVM `FrameStream` over `InputStream`/`OutputStream`. The pairing
/// state machine (`Pairing`) drives one of these; production code adapts a `FramedConnection`
/// (or a raw socket) onto it, tests use an in-memory pipe.
public protocol FrameTransport: Sendable {
    /// Serializes and writes exactly one frame, blocking until it is handed off.
    func writeFrame(_ env: CompoteEnvelope) throws
    /// Reads exactly one frame, blocking until available; returns `nil` on a clean EOF at a
    /// frame boundary.
    func readFrame() throws -> CompoteEnvelope?
}
