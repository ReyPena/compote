import Foundation
import Network
import Security
import CompoteProtocol
@testable import CompoteTransport

/// Shared plumbing for the cross-language interop rig (Phase B/C of `tools/interop/run-interop.sh`).
///
/// The headline engineering problem this file solves: the Swift stack's TLS + framed I/O runs
/// asynchronously through `NWConnection`/`FramedConnection`, but the pairing/session layer
/// (`Connection.establishOrPair` → `Pairing` → `FrameTransport`) is written against a *blocking*
/// `FrameTransport` (the JVM side is blocking sockets already). `BlockingNWFrameTransport` bridges
/// the two: it drives the async `FramedConnection.send`/`receiveOne` and blocks the caller on a
/// `DispatchSemaphore` until each frame is handed off / decoded. The connection's I/O callbacks run
/// on its own dedicated serial queue, while pairing drives the transport from the test thread — so
/// the semaphore wait never deadlocks against the queue that signals it.

enum InteropError: Error, CustomStringConvertible {
    case timeout(String)
    case handshake(String)

    var description: String {
        switch self {
        case .timeout(let w): return "interop timed out waiting for \(w)"
        case .handshake(let m): return "interop TLS handshake failed: \(m)"
        }
    }
}

/// File-based coordination helpers, matching the JVM `writeAtomic`/`waitForFile` semantics
/// (temp file + atomic rename on write; poll-with-timeout on read).
enum InteropIO {
    static func writeAtomic(_ url: URL, _ data: Data) throws {
        let tmp = url.appendingPathExtension("tmp")
        try data.write(to: tmp)
        _ = try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tmp, to: url)
    }

    static func writeAtomic(_ url: URL, _ string: String) throws {
        try writeAtomic(url, Data(string.utf8))
    }

    static func waitForFile(_ url: URL, timeout: TimeInterval) throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let data = try? Data(contentsOf: url), !data.isEmpty { return data }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw InteropError.timeout(url.lastPathComponent)
    }
}

func interopIdentity(deviceID: String, incoming: [String], outgoing: [String]) -> CompoteIdentity {
    var id = CompoteIdentity()
    id.deviceID = deviceID
    id.deviceType = .desktop
    id.protocolVersion = 1
    id.incomingCapabilities = incoming
    id.outgoingCapabilities = outgoing
    return id
}

/// Starts an `NWConnection` on its own dedicated serial queue and blocks until it reaches `.ready`,
/// surfacing `.waiting`/`.failed`/`.cancelled` as errors (per the carried-forward Ventura+ fix:
/// `.waiting` during the handshake phase is a hard failure, not an indefinite wait).
func interopStartAndAwaitReady(_ connection: NWConnection, timeout: TimeInterval = 60) throws {
    let sem = DispatchSemaphore(value: 0)
    let lock = NSLock()
    var outcome: Result<Void, Error>?
    let settle: (Result<Void, Error>) -> Void = { r in
        lock.lock(); if outcome == nil { outcome = r }; lock.unlock(); sem.signal()
    }
    let queue = DispatchQueue(label: "compote.interop.conn.\(UUID().uuidString)")
    connection.stateUpdateHandler = { state in
        switch state {
        case .ready:
            connection.stateUpdateHandler = { _ in }
            settle(.success(()))
        case .waiting(let error):
            settle(.failure(InteropError.handshake("waiting: \(error)")))
        case .failed(let error):
            settle(.failure(InteropError.handshake("failed: \(error)")))
        case .cancelled:
            settle(.failure(InteropError.handshake("cancelled before ready")))
        default:
            break
        }
    }
    connection.start(queue: queue)
    if sem.wait(timeout: .now() + timeout) == .timedOut { throw InteropError.timeout("connection .ready") }
    switch outcome! {
    case .success: return
    case .failure(let e): throw e
    }
}

/// Independently extracts the DER of the leaf cert the peer presented on this live connection,
/// using only public Network/Security APIs (the same read the raw-TLS `InteropClientTests` uses).
func interopPresentedLeafDER(_ connection: NWConnection) -> [UInt8]? {
    guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
        return nil
    }
    var der: [UInt8]?
    let ok = sec_protocol_metadata_access_peer_certificate_chain(tls.securityProtocolMetadata) { certificate in
        if der == nil {
            let secCert = sec_certificate_copy_ref(certificate).takeRetainedValue()
            der = [UInt8](SecCertificateCopyData(secCert) as Data)
        }
    }
    return ok ? der : nil
}

/// Blocking `FrameTransport` over a live, already-`.ready` mutual-TLS `NWConnection`.
///
/// Wraps `FramedConnection` (async send/receiveOne) and blocks the calling thread on a
/// `DispatchSemaphore` until each operation completes — turning the async Network.framework
/// stream into the synchronous, one-frame-at-a-time contract `Pairing`/`Connection.establishOrPair`
/// expect. Pairing uses the transport strictly sequentially (write then read), so no locking beyond
/// `FramedConnection`'s own buffer lock is required.
final class BlockingNWFrameTransport: FrameTransport, @unchecked Sendable {
    private let framed: FramedConnection

    /// Comfortably above the JVM peer's `soTimeout=120_000` so a normal slow-but-live handshake
    /// never trips it, but a true stall (peer holds the socket open and sends nothing) fails fast
    /// instead of hanging the test thread — `run-interop.sh` wraps `swift test` with no outer
    /// timeout, so a hang here would hang CI rather than fail it.
    private static let frameTimeout: TimeInterval = 130

    init(connection: NWConnection) {
        self.framed = FramedConnection(connection: connection)
    }

    func writeFrame(_ env: CompoteEnvelope) throws {
        let sem = DispatchSemaphore(value: 0)
        var sendError: Error?
        framed.send(env) { error in sendError = error; sem.signal() }
        if sem.wait(timeout: .now() + Self.frameTimeout) == .timedOut {
            throw InteropError.timeout("BlockingNWFrameTransport.writeFrame")
        }
        if let sendError { throw sendError }
    }

    func readFrame() throws -> CompoteEnvelope? {
        let sem = DispatchSemaphore(value: 0)
        var result: Result<CompoteEnvelope, Error>?
        framed.receiveOne { r in result = r; sem.signal() }
        if sem.wait(timeout: .now() + Self.frameTimeout) == .timedOut {
            throw InteropError.timeout("BlockingNWFrameTransport.readFrame")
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
