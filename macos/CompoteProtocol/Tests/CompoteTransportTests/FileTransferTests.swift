import XCTest
import Foundation
import Crypto
import CompoteProtocol
@testable import CompoteTransport

final class FileTransferTests: XCTestCase {

    // MARK: - Name sanitization (SECURITY, §8.7)

    func testSanitizeStripsUnixPathTraversal() {
        XCTAssertEqual(FileName.sanitize("../../../etc/passwd"), "passwd")
        XCTAssertEqual(FileName.sanitize("../../x"), "x")
        XCTAssertEqual(FileName.sanitize("/absolute/path/secret.txt"), "secret.txt")
    }

    func testSanitizeStripsWindowsPathTraversal() {
        XCTAssertEqual(FileName.sanitize("..\\..\\windows\\system32\\sam"), "sam")
        XCTAssertEqual(FileName.sanitize("C:\\Users\\x\\f.txt"), "f.txt")
    }

    func testSanitizeNeutralizesDotAndControlNames() {
        XCTAssertEqual(FileName.sanitize(".."), "file")
        XCTAssertEqual(FileName.sanitize("."), "file")
        XCTAssertEqual(FileName.sanitize(""), "file")
        XCTAssertEqual(FileName.sanitize("/"), "file")
        XCTAssertEqual(FileName.sanitize("evil\u{0000}sh"), "evilsh")
        XCTAssertEqual(FileName.sanitize("keeps name"), "keeps name")
    }

    func testSanitizeCapsLengthPreservingExtension() {
        // A very long stem + ".<sha16>.part" must not exceed NAME_MAX; sanitize caps the basename.
        let longStem = String(repeating: "a", count: 500)
        let capped = FileName.sanitize(longStem + ".txt")
        XCTAssertLessThanOrEqual(capped.utf8.count, 200, "sanitized name must be capped")
        XCTAssertTrue(capped.hasSuffix(".txt"), "extension must be preserved: \(capped)")
        // Even with the ".<sha16>.part" suffix the part filename stays under NAME_MAX (255).
        XCTAssertLessThan(capped.utf8.count + ".0123456789abcdef.part".utf8.count, 255)
        // Short names are untouched.
        XCTAssertEqual(FileName.sanitize("short.txt"), "short.txt")
    }

    func testSanitizeCapsPathologicalLongExtension() {
        // SF-4: `"a." + <300 chars>` makes pathExtension swallow the whole tail; the old cap left the
        // basename ~302 bytes so `<name>.<sha16>.part` blew past NAME_MAX and createFile threw AFTER
        // FileAccept. The WHOLE basename (stem + extension) must now be bounded.
        let hugeExt = String(repeating: "x", count: 300)
        let capped = FileName.sanitize("a." + hugeExt)
        XCTAssertLessThanOrEqual(capped.utf8.count, 200, "whole basename must be capped: \(capped.utf8.count)")
        // Even with the ".<sha16>.part" suffix the final part filename stays under NAME_MAX (255).
        XCTAssertLessThan(capped.utf8.count + ".0123456789abcdef.part".utf8.count, 255)
        // An all-extension pathological name (no stem, ".<300 chars>") is likewise bounded and non-empty.
        let allExt = FileName.sanitize("." + hugeExt)
        XCTAssertFalse(allExt.isEmpty)
        XCTAssertLessThanOrEqual(allExt.utf8.count, 200)
    }

    // MARK: - Size cap: peer streams past offer.size -> failed + FileCancel + no part

    func testStreamPastOfferedSizeIsRejectedAndDeletesPart() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let destDir = tmp.appendingPathComponent("dest")
        let tempDir = tmp.appendingPathComponent("scratch")

        // Offer N bytes, then stream a first chunk already summing to > N. sha is irrelevant
        // (we fail on the overflow before FileComplete). The pipe is non-blocking/buffered, so a
        // single oversized chunk triggers the bound on the very first write.
        let offeredSize: Int64 = 128 * 1024
        let overflow = randomData(seed: 3, count: 256 * 1024) // 2x the offer, in one chunk

        let (s, r, _, _) = makePair()
        let cancelReason = LockedBox<String>()
        let (_, rr) = concurrently(
            {
                try s.writeFrame(self.offerEnv("t", "big.bin", offeredSize, Data(repeating: 0, count: 32)))
                _ = try s.readFrame() // FileAccept
                try s.writeFrame(self.chunkEnv("t", 0, overflow))     // overflows offer.size on chunk 1
                // Expect the receiver's FileCancel to arrive on our input pipe.
                if case .fileCancel(let c)? = (try? s.readFrame())?.body { cancelReason.set(c.reason) }
                return .interrupted
            },
            { try FileReceiver.receive(transport: r, destDir: destDir, tempDir: tempDir) }
        )

        guard case .failed(let reason)? = rr else { return XCTFail("expected .failed, got \(String(describing: rr))") }
        XCTAssertTrue(reason.contains("size exceeded"), "reason: \(reason)")
        XCTAssertEqual(cancelReason.get(), "size exceeded", "receiver must emit FileCancel 'size exceeded'")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).filter { $0.hasSuffix(".part") }.count, 0,
                       "overflow part must be deleted (not retained as resumable)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("big.bin").path))
    }

    // MARK: - Round-trip: multi-chunk file, SHA-256 verified, atomic rename

    func testRoundTripVerifiesAndAtomicRenames() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("src.bin")
        let payload = randomData(seed: 7, count: 256 * 1024 + 123) // multi-chunk, non-aligned tail
        try payload.write(to: src)
        let destDir = tmp.appendingPathComponent("dest")
        let tempDir = tmp.appendingPathComponent("scratch")

        let (s, r, _, _) = makePair()
        let (sr, rr) = concurrently(
            { try FileSender.send(transport: s, source: src, transferID: "t", name: "photo.bin") },
            { try FileReceiver.receive(transport: r, destDir: destDir, tempDir: tempDir) }
        )

        guard case .completed(let bytes, let url)? = rr else { return XCTFail("receiver not completed: \(String(describing: rr))") }
        XCTAssertEqual(bytes, Int64(payload.count))
        let dest = try XCTUnwrap(url)
        XCTAssertEqual(dest.lastPathComponent, "photo.bin")
        let received = try Data(contentsOf: dest)
        XCTAssertEqual(received, payload, "received bytes must equal source")
        XCTAssertEqual(sha(received), sha(payload), "hash must match")
        if case .completed? = sr {} else { XCTFail("sender not completed: \(String(describing: sr))") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).count, 0,
                       "temp part must be gone on success")
    }

    // MARK: - Hash mismatch: receiver fails, leaves NO partial at destination

    func testHashMismatchLeavesNoFileAtDestination() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("src.bin")
        let payload = randomData(seed: 1, count: 200 * 1024)
        try payload.write(to: src)
        let destDir = tmp.appendingPathComponent("dest")
        let tempDir = tmp.appendingPathComponent("scratch")

        let (s, r, _, _) = makePair()
        let forgedSha = Data(repeating: 0x11, count: 32)
        let (_, rr) = concurrently(
            { try self.forgedSend(transport: s, source: src, forgedSha: forgedSha, name: "x.bin"); return .completed(bytes: 0, url: nil) },
            { try FileReceiver.receive(transport: r, destDir: destDir, tempDir: tempDir) }
        )

        guard case .failed(let reason)? = rr else { return XCTFail("expected .failed, got \(String(describing: rr))") }
        XCTAssertTrue(reason.contains("mismatch"), "reason: \(reason)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("x.bin").path),
                       "no partial file may be left at destination")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).count, 0,
                       "temp part must be deleted on mismatch")
    }

    // MARK: - Decline: receiver policy returns false -> FileCancel, no files

    func testDeclineSendsCancelAndWritesNothing() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("src.bin")
        try randomData(seed: 2, count: 100 * 1024).write(to: src)
        let destDir = tmp.appendingPathComponent("dest")
        let tempDir = tmp.appendingPathComponent("scratch")

        let (s, r, _, _) = makePair()
        let (sr, rr) = concurrently(
            { try FileSender.send(transport: s, source: src, transferID: "t", name: "x.bin") },
            { try FileReceiver.receive(transport: r, destDir: destDir, tempDir: tempDir, accept: { _ in false }) }
        )
        if case .cancelled? = rr {} else { XCTFail("receiver should be cancelled: \(String(describing: rr))") }
        if case .cancelled? = sr {} else { XCTFail("sender should be cancelled: \(String(describing: sr))") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("x.bin").path))
    }

    // MARK: - Resume: interrupt after N chunks, then resume from the partial length

    func testResumeSkipsAlreadyReceivedPrefixAndVerifies() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("src.bin")
        let payload = randomData(seed: 9, count: 256 * 1024) // exactly 4 chunks of 64 KiB
        try payload.write(to: src)
        let destDir = tmp.appendingPathComponent("dest")
        let tempDir = tmp.appendingPathComponent("scratch")
        let digest = sha(payload)

        // --- Attempt 1: custom sender delivers only 2 chunks, then closes (interrupt). ---
        do {
            let (s, r, sendOut, _) = makePair()
            let (_, rr) = concurrently(
                {
                    try s.writeFrame(self.offerEnv("t1", "big.bin", Int64(payload.count), digest))
                    let accept = try s.readFrame()
                    XCTAssertEqual(accept?.fileAccept.resumeOffset, 0)
                    var off = 0
                    for _ in 0..<2 {
                        try s.writeFrame(self.chunkEnv("t1", Int64(off), payload.subdata(in: off..<(off + 64 * 1024))))
                        off += 64 * 1024
                    }
                    sendOut.close() // simulate a mid-transfer connection drop
                    return .interrupted
                },
                { try FileReceiver.receive(transport: r, destDir: destDir, tempDir: tempDir) }
            )
            if case .interrupted? = rr {} else { XCTFail("attempt 1 receiver should be interrupted: \(String(describing: rr))") }
        }

        // A temp part of exactly 2 chunks must remain for resume.
        let parts = try FileManager.default.contentsOfDirectory(atPath: tempDir.path).filter { $0.hasSuffix(".part") }
        XCTAssertEqual(parts.count, 1, "one partial temp part must remain")
        let partSize = Int64((try FileManager.default.attributesOfItem(atPath: tempDir.appendingPathComponent(parts[0]).path)[.size] as? UInt64) ?? 0)
        XCTAssertEqual(partSize, Int64(128 * 1024), "partial temp part must hold the first 2 chunks")

        // --- Attempt 2: fresh transfer; receiver replies resume_offset=partial_len; sender resumes. ---
        let observedResumeOffset = LockedBox<Int64>()
        do {
            let (s, r, _, _) = makePair()
            // Wrap the sender's transport to observe the FileAccept.resume_offset it honors.
            let observing = ObservingTransport(inner: s) { env in
                if case .fileAccept(let a)? = env.body { observedResumeOffset.set(a.resumeOffset) }
            }
            let (sr, rr) = concurrently(
                { try FileSender.send(transport: observing, source: src, transferID: "t2", name: "big.bin") },
                { try FileReceiver.receive(transport: r, destDir: destDir, tempDir: tempDir) }
            )
            if case .completed? = rr {} else { XCTFail("attempt 2 receiver should complete: \(String(describing: rr))") }
            if case .completed? = sr {} else { XCTFail("attempt 2 sender should complete: \(String(describing: sr))") }
        }

        XCTAssertEqual(observedResumeOffset.get(), Int64(128 * 1024),
                       "sender must resume at the already-received prefix length")
        let dest = destDir.appendingPathComponent("big.bin")
        let received = try Data(contentsOf: dest)
        XCTAssertEqual(received, payload, "resumed file must equal source")
        XCTAssertEqual(sha(received), digest, "resumed file hash must verify")
    }

    // MARK: - Local failures are reported to the peer, which would otherwise wait forever

    func testReceiverCancelsWhenStagingFolderIsUnusable() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let notAFolder = tmp.appendingPathComponent("scratch")
        try Data([1]).write(to: notAFolder)

        let (s, r, _, recvOut) = makePair()
        try s.writeFrame(offerEnv("t", "a.bin", 4, Data(repeating: 0, count: 32)))
        let result = try? FileReceiver.receive(transport: r, destDir: tmp.appendingPathComponent("dest"), tempDir: notAFolder)
        recvOut.close()

        XCTAssertEqual(result, .failed(reason: "storage error"))
        guard case .fileCancel(let cancel)? = try s.readFrame()?.body else { return XCTFail("the sender was never told") }
        XCTAssertEqual(cancel.transferID, "t")
    }

    func testReceiverCancelsAndCleansUpWhenDestinationIsReadOnly() throws {
        let tmp = try makeTempDir()
        let destDir = tmp.appendingPathComponent("dest"), tempDir = tmp.appendingPathComponent("scratch")
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: destDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destDir.path)
            try? FileManager.default.removeItem(at: tmp)
        }
        let payload = Data([1, 2, 3, 4])
        let (s, r, _, recvOut) = makePair()
        try s.writeFrame(offerEnv("t", "a.bin", 4, sha(payload)))
        try s.writeFrame(chunkEnv("t", 0, payload))
        try s.writeFrame(completeEnv("t"))
        let result = try? FileReceiver.receive(transport: r, destDir: destDir, tempDir: tempDir)
        recvOut.close()

        XCTAssertEqual(result, .failed(reason: "storage error"))
        guard case .fileAccept? = try s.readFrame()?.body else { return XCTFail("expected FileAccept") }
        guard case .fileCancel? = try s.readFrame()?.body else { return XCTFail("the sender was never told") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path), [])
    }

    /// `fileExists` follows symlinks, so a dangling link looked like a free name and the move failed.
    func testDanglingSymlinkAtDestinationIsTreatedAsTaken() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let destDir = tmp.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: destDir.appendingPathComponent("a.bin"),
                                                   withDestinationURL: tmp.appendingPathComponent("missing"))
        let payload = Data([1, 2, 3, 4])
        let (s, r, _, _) = makePair()
        try s.writeFrame(offerEnv("t", "a.bin", 4, sha(payload)))
        try s.writeFrame(chunkEnv("t", 0, payload))
        try s.writeFrame(completeEnv("t"))
        let result = try? FileReceiver.receive(transport: r, destDir: destDir, tempDir: tmp.appendingPathComponent("scratch"))

        guard case .completed(_, let url)? = result else { return XCTFail("got \(String(describing: result))") }
        XCTAssertEqual(url?.lastPathComponent, "a (1).bin")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("missing").path))
    }

    func testSenderFailsWhenSourceShrinksAfterTheOffer() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("src.bin")
        try randomData(seed: 4, count: 200 * 1024).write(to: src)
        let (s, r, sendOut, _) = makePair()
        let shrinking = ObservingTransport(inner: s) { _ in
            let handle = try? FileHandle(forWritingTo: src)
            try? handle?.truncate(atOffset: 1024)
        }
        try r.writeFrame(acceptEnv("t"))
        let result = try FileSender.send(transport: shrinking, source: src, transferID: "t")

        XCTAssertEqual(result, .failed(reason: "source changed"))
        sendOut.close()
        var last: CompoteEnvelope?
        while let frame = try r.readFrame() { last = frame }
        guard case .fileCancel? = last?.body else { return XCTFail("expected FileCancel, not a false FileComplete") }
    }

    func testSenderCancelledBeforeTheOfferSendsNothing() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("src.bin")
        try Data([1, 2, 3]).write(to: src)
        let (s, r, sendOut, _) = makePair()
        try r.writeFrame(acceptEnv("t"))
        let result = try FileSender.send(transport: s, source: src, transferID: "t", isCancelled: { true })
        sendOut.close()

        XCTAssertEqual(result, .cancelled)
        XCTAssertNil(try r.readFrame(), "an offer sent after the cancel leaves the peer waiting for chunks")
    }

    // MARK: - helpers

    private func sha(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }

    private func randomData(seed: UInt64, count: Int) -> Data {
        var state = seed &+ 0x9E3779B97F4A7C15
        var bytes = [UInt8](); bytes.reserveCapacity(count)
        for _ in 0..<count {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            bytes.append(UInt8(truncatingIfNeeded: state))
        }
        return Data(bytes)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("compote-filetest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func offerEnv(_ id: String, _ name: String, _ size: Int64, _ sha: Data) -> CompoteEnvelope {
        var env = CompoteEnvelope(); env.protocolVersion = 1
        var offer = CompoteFileOffer()
        offer.transferID = id; offer.name = name; offer.size = size; offer.sha256 = sha
        env.fileOffer = offer
        return env
    }

    private func chunkEnv(_ id: String, _ offset: Int64, _ data: Data) -> CompoteEnvelope {
        var env = CompoteEnvelope(); env.protocolVersion = 1
        var chunk = CompoteFileChunk()
        chunk.transferID = id; chunk.offset = offset; chunk.data = data
        env.fileChunk = chunk
        return env
    }

    private func acceptEnv(_ id: String) -> CompoteEnvelope {
        var env = CompoteEnvelope(); env.protocolVersion = 1
        env.fileAccept.transferID = id
        return env
    }

    private func completeEnv(_ id: String) -> CompoteEnvelope {
        var env = CompoteEnvelope(); env.protocolVersion = 1
        env.fileComplete.transferID = id
        return env
    }

    private func forgedSend(transport: FrameTransport, source: URL, forgedSha: Data, name: String) throws {
        let bytes = try Data(contentsOf: source)
        try transport.writeFrame(offerEnv("t", name, Int64(bytes.count), forgedSha))
        _ = try transport.readFrame() // FileAccept
        var off = 0
        while off < bytes.count {
            let n = min(64 * 1024, bytes.count - off)
            try transport.writeFrame(chunkEnv("t", Int64(off), bytes.subdata(in: off..<(off + n))))
            off += n
        }
        var env = CompoteEnvelope(); env.protocolVersion = 1
        var done = CompoteFileComplete(); done.transferID = "t"
        env.fileComplete = done
        try transport.writeFrame(env)
    }

    /// A cross-connected transport pair plus direct handles to each side's OUTPUT pipe (to close).
    private func makePair() -> (send: PipeFrameTransport, recv: PipeFrameTransport, sendOut: BytePipe, recvOut: BytePipe) {
        let a = BytePipe() // send -> recv
        let b = BytePipe() // recv -> send
        let sender = PipeFrameTransport(input: b, output: a)
        let receiver = PipeFrameTransport(input: a, output: b)
        return (sender, receiver, a, b)
    }

    private func concurrently(_ send: @escaping () throws -> TransferResult,
                              _ recv: @escaping () throws -> TransferResult) -> (TransferResult?, TransferResult?) {
        let box = LockedBox2()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { box.setSend((try? send())); group.leave() }
        group.enter(); DispatchQueue.global().async { box.setRecv((try? recv())); group.leave() }
        _ = group.wait(timeout: .now() + 30)
        return (box.send, box.recv)
    }
}

/// A FrameTransport that forwards to an inner transport, invoking `onRead` for each frame read.
private final class ObservingTransport: FrameTransport, @unchecked Sendable {
    private let inner: FrameTransport
    private let onRead: (CompoteEnvelope) -> Void
    init(inner: FrameTransport, onRead: @escaping (CompoteEnvelope) -> Void) { self.inner = inner; self.onRead = onRead }
    func writeFrame(_ env: CompoteEnvelope) throws { try inner.writeFrame(env) }
    func readFrame() throws -> CompoteEnvelope? {
        let e = try inner.readFrame()
        if let e { onRead(e) }
        return e
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock(); private var value: T?
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
}

private final class LockedBox2: @unchecked Sendable {
    private let lock = NSLock(); private var s: TransferResult?; private var r: TransferResult?
    func setSend(_ v: TransferResult?) { lock.lock(); s = v; lock.unlock() }
    func setRecv(_ v: TransferResult?) { lock.lock(); r = v; lock.unlock() }
    var send: TransferResult? { lock.lock(); defer { lock.unlock() }; return s }
    var recv: TransferResult? { lock.lock(); defer { lock.unlock() }; return r }
}
