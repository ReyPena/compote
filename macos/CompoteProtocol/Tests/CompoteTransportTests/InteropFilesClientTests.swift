import XCTest
import Foundation
import Network
import Crypto
import CompoteProtocol
@testable import CompoteTransport

/// Cross-language interop rig, Phase D (`tools/interop/run-interop.sh`): the Swift side plays the
/// mutual-TLS **client** against the real JVM `:core:transport` file-transfer **server**
/// (`InteropFilesServerTest.kt`). Proves the file-transfer ENGINE (PROTOCOL.md §8.7) interoperates
/// byte-exact over the encrypted TLS session:
///
///   conn 1 — round-trip: receive `rt.bin` (JVM->Swift) + verify hash/bytes; then send `rev.bin`
///            (Swift->JVM) so the JVM verifies the reverse direction.
///   conn 2 — interrupt: the JVM offers `res.bin`, sends 2 chunks, then drops; the receiver here
///            must return `.interrupted` and RETAIN a 128 KiB temp part.
///   conn 3 — resume: the JVM re-offers `res.bin`; this receiver replies FileAccept{resume_offset=
///            131072}; the final file verifies + atomic-renames.
///
/// Gated on `COMPOTE_INTEROP_DIR` (via `XCTSkip`) so it is inert under a normal `swift test`.
final class InteropFilesClientTests: XCTestCase {

    private let serverID = "jvm-files-server"
    private let clientID = "swift-files-client"

    func testFileRoundTripAndResume() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["COMPOTE_INTEROP_DIR"] else {
            throw XCTSkip("COMPOTE_INTEROP_DIR not set; interop test only runs under the harness")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        let fm = FileManager.default

        let work = fm.temporaryDirectory.appendingPathComponent("swift-files-work-\(UUID().uuidString)")
        let destDir = work.appendingPathComponent("recv")
        let tempDir = work.appendingPathComponent("scratch")
        let revSrc = work.appendingPathComponent("rev.bin")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        let rt = pattern(256 * 1024, 31, 7)   // JVM -> Swift
        let rev = pattern(192 * 1024, 17, 3)  // Swift -> JVM
        let res = pattern(256 * 1024, 13, 5)  // JVM -> Swift (interrupt + resume)
        try rev.write(to: revSrc)

        // Publish our cert; pin the JVM's; obtain its port (readiness signal).
        let identity = try DeviceIdentity.generate(deviceID: clientID)
        try InteropIO.writeAtomic(dir.appendingPathComponent("swift-files-cert.der"), Data(identity.certificateDER))
        let jvmDER = [UInt8](try InteropIO.waitForFile(dir.appendingPathComponent("jvm-files-cert.der"), timeout: 120))
        let portData = try InteropIO.waitForFile(dir.appendingPathComponent("jvm-files-port.txt"), timeout: 120)
        guard let portStr = String(data: portData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let port = UInt16(portStr) else { return XCTFail("bad jvm-files-port.txt") }
        let store = InMemoryTrustStore()
        try store.pin(deviceID: serverID, certificateDER: jvmDER)

        func connect() throws -> (NWConnection, BlockingNWFrameTransport) {
            let conn = TlsEndpoint.connect(identity: identity, trustStore: store,
                                           expectedDeviceID: serverID, host: "127.0.0.1", port: port)
            try interopStartAndAwaitReady(conn)
            return (conn, BlockingNWFrameTransport(connection: conn))
        }

        var rtRecvSha = ""
        var rtBytesOk = false

        // --- conn 1: round-trip both directions -----------------------------------------------
        do {
            let (conn, t) = try connect()
            defer { conn.cancel() }
            let r = try FileReceiver.receive(transport: t, destDir: destDir, tempDir: tempDir)
            guard case .completed(_, let url) = r else { return XCTFail("rt receive not completed: \(r)") }
            let received = try Data(contentsOf: try XCTUnwrap(url))
            rtRecvSha = shaHex(received)
            rtBytesOk = (received == rt)
            XCTAssertEqual(received, rt, "rt.bin bytes must equal the JVM source")
            XCTAssertEqual(rtRecvSha, shaHex(rt), "rt.bin hash must verify")
            // reverse direction: Swift -> JVM
            let s = try FileSender.send(transport: t, source: revSrc, transferID: "rev", name: "rev.bin")
            guard case .completed = s else { return XCTFail("rev send not completed: \(s)") }
        }

        // --- conn 2: interrupt -> receiver retains a 128 KiB part ------------------------------
        do {
            let (conn, t) = try connect()
            defer { conn.cancel() }
            let r = try FileReceiver.receive(transport: t, destDir: destDir, tempDir: tempDir)
            guard case .interrupted = r else { return XCTFail("conn2 must be .interrupted, got \(r)") }
        }
        let parts = try fm.contentsOfDirectory(atPath: tempDir.path).filter { $0.hasSuffix(".part") }
        XCTAssertEqual(parts.count, 1, "one partial temp part must remain after the interrupt")
        let partSize = Int64((try fm.attributesOfItem(atPath: tempDir.appendingPathComponent(parts[0]).path)[.size] as? UInt64) ?? 0)
        XCTAssertEqual(partSize, Int64(128 * 1024), "temp part must hold exactly the first 2 chunks")

        // --- conn 3: resume -> observe the FileAccept.resume_offset we reply, then verify ------
        let observedResume = LockedInt()
        do {
            let (conn, inner) = try connect()
            defer { conn.cancel() }
            let observing = ObservingWriteTransport(inner: inner) { env in
                if case .fileAccept(let a)? = env.body { observedResume.set(a.resumeOffset) }
            }
            let r = try FileReceiver.receive(transport: observing, destDir: destDir, tempDir: tempDir)
            guard case .completed(_, let url) = r else { return XCTFail("resume receive not completed: \(r)") }
            let received = try Data(contentsOf: try XCTUnwrap(url))
            XCTAssertEqual(received, res, "resumed res.bin bytes must equal the JVM source")
            XCTAssertEqual(shaHex(received), shaHex(res), "resumed res.bin hash must verify")

            XCTAssertEqual(observedResume.get(), Int64(128 * 1024), "receiver must reply resume_offset=131072")
            let resultText = """
            rt-recv=\(rtRecvSha)/\(rt.count)
            rt-bytes-ok=\(rtBytesOk)
            res-resume-offset=\(observedResume.get() ?? -1)
            res-recv=\(shaHex(received))/\(received.count)
            res-bytes-ok=\(received == res)

            """
            try InteropIO.writeAtomic(dir.appendingPathComponent("swift-files-result.txt"), Data(resultText.utf8))
        }

        try? fm.removeItem(at: work)
    }

    // MARK: - helpers

    private func pattern(_ size: Int, _ a: Int, _ b: Int) -> Data {
        var bytes = [UInt8](); bytes.reserveCapacity(size)
        for i in 0..<size { bytes.append(UInt8((i &* a &+ b) & 0xFF)) }
        return Data(bytes)
    }

    private func shaHex(_ d: Data) -> String {
        Data(SHA256.hash(data: d)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Forwards to an inner transport, invoking `onWrite` for each frame written (to observe FileAccept).
private final class ObservingWriteTransport: FrameTransport, @unchecked Sendable {
    private let inner: FrameTransport
    private let onWrite: (CompoteEnvelope) -> Void
    init(inner: FrameTransport, onWrite: @escaping (CompoteEnvelope) -> Void) { self.inner = inner; self.onWrite = onWrite }
    func writeFrame(_ env: CompoteEnvelope) throws { onWrite(env); try inner.writeFrame(env) }
    func readFrame() throws -> CompoteEnvelope? { try inner.readFrame() }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock(); private var v: Int64?
    func set(_ x: Int64) { lock.lock(); v = x; lock.unlock() }
    func get() -> Int64? { lock.lock(); defer { lock.unlock() }; return v }
}
