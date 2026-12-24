import XCTest
import CryptoKit
import CompoteProtocol
import CompoteTransport
@testable import Compote

/// Ports `FileTransferSelfTest` + the photos-only correlation gate from `PhotoGallerySelfTest`: a
/// cross-wired sender/receiver pair (the LiveSession bridge minus the socket) exercises the round-trip
/// (offer name/size), size-cap decline, gated-off decline, `.part` hygiene (stale-sweep + purge), and
/// the photos-only accept-only-if-correlated gate.
@MainActor
final class FileTransferServiceTests: XCTestCase {

    /// Forwards each written file frame straight into the peer service's inbound handler; records what
    /// crossed for the assertions.
    private final class Relay: FileFrameSending, @unchecked Sendable {
        weak var peer: FileTransferService?
        let onFrame: (CompoteEnvelope) -> Void
        init(onFrame: @escaping (CompoteEnvelope) -> Void = { _ in }) { self.onFrame = onFrame }
        func sendFileFrame(_ env: CompoteEnvelope) throws { onFrame(env); peer?.handleInboundFrame(env) }
    }

    private final class Wire: @unchecked Sendable {
        let senderResult = TestBox<FileTransferProgress.Phase>()
        let receiverResult = TestBox<FileTransferProgress.Phase>()
        let capturedOffer = TestBox<CompoteFileOffer>()
        let receiverSawProgress = TestFlag()
        let receiverSentCancel = TestFlag()
    }

    private final class Env {
        let root: URL
        var scratch: URL { root.appendingPathComponent("scratch") }
        var dest: URL { root.appendingPathComponent("dest") }
        private var relays: [AnyObject] = []
        init() {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("compote-filetests-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
        func retain(_ o: AnyObject...) { relays.append(contentsOf: o) }
    }

    private func deterministic(seed: UInt64, count: Int) -> Data {
        var state = seed &+ 0x9E3779B97F4A7C15
        var bytes = [UInt8](); bytes.reserveCapacity(count)
        for _ in 0..<count { state ^= state << 13; state ^= state >> 7; state ^= state << 17
            bytes.append(UInt8(truncatingIfNeeded: state)) }
        return Data(bytes)
    }

    private func makePair(_ env: Env, maxBytes: Int64) -> (FileTransferService, FileTransferService, Wire) {
        let wire = Wire()
        let sender = FileTransferService(destinationDir: env.dest, tempDir: env.scratch, maxBytes: maxBytes)
        let receiver = FileTransferService(destinationDir: env.dest, tempDir: env.scratch, maxBytes: maxBytes)
        let toReceiver = Relay { if case .fileOffer(let o) = $0.body { wire.capturedOffer.set(o) } }
        let toSender = Relay { if case .fileCancel = $0.body { wire.receiverSentCancel.set() } }
        toReceiver.peer = receiver; toSender.peer = sender
        env.retain(toReceiver, toSender)
        sender.attach(sender: toReceiver); receiver.attach(sender: toSender)
        sender.setProgressHandler { p in if p.isTerminal { wire.senderResult.set(p.phase) } }
        receiver.setProgressHandler { p in
            if p.phase == .transferring { wire.receiverSawProgress.set() }
            if p.isTerminal { wire.receiverResult.set(p.phase) }
        }
        return (sender, receiver, wire)
    }

    // MARK: - Round trip

    func testRoundTripSavesFileAndCarriesOffer() async {
        let env = Env(); defer { env.cleanup() }
        let payload = deterministic(seed: 7, count: 256 * 1024 + 321)
        let src = env.scratch.appendingPathComponent("photo.bin")
        try? payload.write(to: src)

        let (sender, receiver, wire) = makePair(env, maxBytes: .max)
        sender.setEnabled(true); receiver.setEnabled(true)
        sender.send(url: src)

        expectTrue(await waitTerminal(wire.receiverResult))
        XCTAssertEqual(wire.senderResult.get(), .completed)
        XCTAssertEqual(wire.receiverResult.get(), .completed)
        XCTAssertTrue(wire.receiverSawProgress.value)
        XCTAssertEqual(wire.capturedOffer.get()?.name, "photo.bin")
        XCTAssertEqual(wire.capturedOffer.get()?.size, Int64(payload.count))

        let dest = env.dest.appendingPathComponent("photo.bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertEqual(try? Data(contentsOf: dest), payload)
        let parts = (try? FileManager.default.contentsOfDirectory(atPath: env.scratch.path))?.filter { $0.hasSuffix(".part") } ?? []
        XCTAssertTrue(parts.isEmpty, "no temp part left on success")
    }

    // MARK: - Decline over the size cap

    func testDeclineTooBig() async {
        let env = Env(); defer { env.cleanup() }
        let payload = deterministic(seed: 3, count: 200 * 1024)
        let src = env.scratch.appendingPathComponent("big.bin")
        try? payload.write(to: src)

        let (sender, receiver, wire) = makePair(env, maxBytes: 1024)   // cap far below size
        sender.setEnabled(true); receiver.setEnabled(true)
        sender.send(url: src)
        expectTrue(await waitTerminal(wire.senderResult))

        XCTAssertEqual(wire.senderResult.get(), .cancelled)
        XCTAssertTrue(wire.receiverSentCancel.value)
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.dest.appendingPathComponent("big.bin").path))
    }

    // MARK: - Gated off

    func testGatedOffDeclinesWithNoReceiver() async {
        let env = Env(); defer { env.cleanup() }
        let payload = deterministic(seed: 5, count: 128 * 1024)
        let src = env.scratch.appendingPathComponent("secret.bin")
        try? payload.write(to: src)

        let (sender, receiver, wire) = makePair(env, maxBytes: .max)
        sender.setEnabled(true); receiver.setEnabled(false)   // files OFF on the receive side
        sender.send(url: src)
        expectTrue(await waitTerminal(wire.senderResult))

        XCTAssertEqual(wire.senderResult.get(), .cancelled)
        XCTAssertTrue(wire.receiverSentCancel.value)
        XCTAssertFalse(wire.receiverSawProgress.value, "no receiver ever started")
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.dest.appendingPathComponent("secret.bin").path))
    }

    // MARK: - `.part` hygiene (SF-1)

    func testPartialSweepOnInitAndPurge() {
        let env = Env(); defer { env.cleanup() }
        let fm = FileManager.default
        let stale = env.scratch.appendingPathComponent("leftover.abcdef0123456789.part")
        fm.createFile(atPath: stale.path, contents: Data([0xDE, 0xAD]))
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-48 * 3600)], ofItemAtPath: stale.path)
        let fresh = env.scratch.appendingPathComponent("inflight.fedcba9876543210.part")
        fm.createFile(atPath: fresh.path, contents: Data([0x01]))

        let svc = FileTransferService(destinationDir: env.dest, tempDir: env.scratch)   // init sweeps
        XCTAssertFalse(fm.fileExists(atPath: stale.path), "stale part swept on init")
        XCTAssertTrue(fm.fileExists(atPath: fresh.path), "fresh part kept on init")

        let keep = env.scratch.appendingPathComponent("notes.txt")
        fm.createFile(atPath: keep.path, contents: Data([0x02]))
        svc.purgePartials()
        XCTAssertFalse(fm.fileExists(atPath: fresh.path), "forget purges all partials")
        XCTAssertTrue(fm.fileExists(atPath: keep.path), "non-part file untouched")
    }

    // MARK: - Photos-only correlation gate (S2)

    func testPhotosOnlyDeclinesUnsolicitedButAcceptsCorrelated() async {
        let env = Env(); defer { env.cleanup() }
        let payload = deterministic(seed: 9, count: 72 * 1024)

        // Unsolicited under photos-only ⇒ declined, nothing saved.
        let unsolicited = env.scratch.appendingPathComponent("UNSOLICITED.jpg")
        try? payload.write(to: unsolicited)
        let (senderA, receiverA, wireA) = makePair(env, maxBytes: .max)
        senderA.setEnabled(true)
        receiverA.setReceivePolicy(filesEnabled: false, photosOnly: true)   // NO pending download
        senderA.send(url: unsolicited)
        expectTrue(await waitTerminal(wireA.senderResult))
        XCTAssertEqual(wireA.senderResult.get(), .cancelled)
        XCTAssertTrue(wireA.receiverSentCancel.value)
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.dest.appendingPathComponent("UNSOLICITED.jpg").path))

        // After a pending PhotoDownloadRequest ⇒ accepted, saved.
        let solicited = env.scratch.appendingPathComponent("IMG_7777.jpg")
        try? payload.write(to: solicited)
        let (senderB, receiverB, wireB) = makePair(env, maxBytes: .max)
        senderB.setEnabled(true)
        receiverB.setReceivePolicy(filesEnabled: false, photosOnly: true)
        receiverB.notePhotoDownloadRequested()
        senderB.send(url: solicited)
        expectTrue(await waitTerminal(wireB.receiverResult))
        XCTAssertEqual(wireB.receiverResult.get(), .completed)
        let dest = env.dest.appendingPathComponent("IMG_7777.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertEqual(try? Data(contentsOf: dest), payload)
    }

    func testCancelActiveWithNoTransferIsNoOp() {
        let env = Env(); defer { env.cleanup() }
        let svc = FileTransferService(destinationDir: env.dest, tempDir: env.scratch)
        svc.cancelActive()   // must not crash with nothing in flight
    }

    // MARK: - M-P2-4: progress ticks are ordered (bar never regresses; completed is terminal)

    func testProgressStreamMonotonicAndTerminalLast() async {
        let env = Env(); defer { env.cleanup() }
        let payload = deterministic(seed: 11, count: 256 * 1024 + 5)   // multi-chunk → many ticks
        let src = env.scratch.appendingPathComponent("ordered.bin")
        try? payload.write(to: src)

        let (sender, receiver, _) = makePair(env, maxBytes: .max)
        sender.setEnabled(true); receiver.setEnabled(true)

        // Drain the RECEIVER's ordered stream from a single loop — exactly how the owner consumes it.
        let collector = Task { () -> [FileTransferProgress] in
            var seen: [FileTransferProgress] = []
            for await p in receiver.progressStream {
                seen.append(p)
                if p.isTerminal { break }
            }
            return seen
        }
        sender.send(url: src)
        let events = await collector.value

        XCTAssertEqual(events.last?.phase, .completed, "the last event is the terminal completion")
        for p in events.dropLast() {
            XCTAssertFalse(p.isTerminal, "no terminal tick lands before the end (completed is terminal)")
        }
        var last: Int64 = -1
        for p in events {
            XCTAssertGreaterThanOrEqual(p.bytesTransferred, last, "bytes never regress ⇒ the bar can't jump back")
            last = p.bytesTransferred
        }
    }

    // MARK: - M-P1-3: the single channel is claimed atomically — a concurrent send() no-ops while busy

    func testSendNoOpsWhileChannelBusyWithReceive() async {
        let env = Env(); defer { env.cleanup() }
        let (svc, _, _) = makePair(env, maxBytes: .max)
        svc.setEnabled(true)

        let sawSending = TestFlag()
        let collector = Task {
            for await p in svc.progressStream where p.direction == .sending { sawSending.set(); break }
        }

        // Occupy the single channel with an inbound receive: an offer with no following chunks parks
        // the engine in readFrame, holding the channel — a deterministic "busy" state.
        var offerEnv = CompoteEnvelope()
        var offer = CompoteFileOffer()
        offer.transferID = "recv-1"; offer.name = "incoming.bin"; offer.size = 4096
        offer.sha256 = Data(repeating: 0, count: 32)
        offerEnv.fileOffer = offer
        svc.handleInboundFrame(offerEnv)
        try? await Task.sleep(for: .milliseconds(150))   // let the receiver claim + park

        // A concurrent send() must find the channel already claimed and no-op — the atomic check-and-set
        // (M-P1-3) forbids a second channel. Pre-fix the check→build→assign gap could orphan one.
        let out = env.scratch.appendingPathComponent("out.bin")
        try? deterministic(seed: 2, count: 8192).write(to: out)
        svc.send(url: out)
        try? await Task.sleep(for: .milliseconds(150))

        collector.cancel()
        XCTAssertFalse(sawSending.value, "send() must not open a second channel while a receive holds the one channel")

        svc.cancelActive()   // unblock the parked receiver so the engine thread unwinds cleanly
        svc.detach()
    }

    // MARK: - Frames belong to one transfer

    /// Records what the service writes, standing in for the live session.
    private final class Outbox: FileFrameSending, @unchecked Sendable {
        private let lock = NSLock()
        private var _frames: [CompoteEnvelope] = []
        var onFrame: ((CompoteEnvelope) -> Void)?
        func sendFileFrame(_ env: CompoteEnvelope) throws {
            lock.lock(); _frames.append(env); lock.unlock()
            onFrame?(env)
        }
        var frames: [CompoteEnvelope] { lock.lock(); defer { lock.unlock() }; return _frames }
        var cancelledIDs: [String] {
            frames.compactMap { if case .fileCancel(let c)? = $0.body { return c.transferID }; return nil }
        }
        var acceptedIDs: [String] {
            frames.compactMap { if case .fileAccept(let a)? = $0.body { return a.transferID }; return nil }
        }
        var completedIDs: [String] {
            frames.compactMap { if case .fileComplete(let c)? = $0.body { return c.transferID }; return nil }
        }
    }

    private func offer(_ id: String, _ name: String, _ payload: Data) -> CompoteEnvelope {
        var env = CompoteEnvelope()
        env.fileOffer.transferID = id
        env.fileOffer.name = name
        env.fileOffer.size = Int64(payload.count)
        env.fileOffer.sha256 = Data(SHA256.hash(data: payload))
        return env
    }

    private func chunk(_ id: String, _ data: Data) -> CompoteEnvelope {
        var env = CompoteEnvelope()
        env.fileChunk.transferID = id
        env.fileChunk.data = data
        return env
    }

    private func cancel(_ id: String) -> CompoteEnvelope {
        var env = CompoteEnvelope()
        env.fileCancel.transferID = id
        return env
    }

    private func complete(_ id: String) -> CompoteEnvelope {
        var env = CompoteEnvelope()
        env.fileComplete.transferID = id
        return env
    }

    func testFramesOfAnotherTransferDoNotBreakTheActiveOne() async {
        let env = Env(); defer { env.cleanup() }
        let svc = FileTransferService(destinationDir: env.dest, tempDir: env.scratch)
        let outbox = Outbox()
        let result = TestBox<FileTransferProgress.Phase>()
        svc.attach(sender: outbox); svc.setEnabled(true)
        svc.setProgressHandler { if $0.isTerminal { result.set($0.phase) } }

        let payload = Data([1, 2, 3, 4])
        svc.handleInboundFrame(offer("new", "new.bin", payload))
        svc.handleInboundFrame(chunk("old", Data([9, 9])))   // late frames of a transfer cancelled here
        svc.handleInboundFrame(cancel("old"))
        svc.handleInboundFrame(chunk("new", payload))
        svc.handleInboundFrame(complete("new"))

        expectTrue(await waitTerminal(result))
        XCTAssertEqual(result.get(), .completed)
    }

    /// Sharing several files at once on the phone: each offer waits its turn and every file is saved.
    func testOffersThatArriveDuringATransferAreReceivedAfterIt() async {
        let env = Env(); defer { env.cleanup() }
        let svc = FileTransferService(destinationDir: env.dest, tempDir: env.scratch)
        let outbox = Outbox()
        let payload = Data([1, 2, 3, 4])
        outbox.onFrame = { [weak svc] frame in
            // The peer streams a file as soon as that file is accepted.
            guard case .fileAccept(let accept)? = frame.body, accept.transferID != "first" else { return }
            svc?.handleInboundFrame(self.chunk(accept.transferID, payload))
            svc?.handleInboundFrame(self.complete(accept.transferID))
        }
        svc.attach(sender: outbox); svc.setEnabled(true)
        for id in ["first", "second", "withdrawn", "third"] {
            svc.handleInboundFrame(offer(id, "\(id).bin", payload))
        }
        svc.handleInboundFrame(cancel("withdrawn"))
        expectTrue(await waitUntil { outbox.acceptedIDs == ["first"] })

        svc.handleInboundFrame(chunk("first", payload))
        svc.handleInboundFrame(complete("first"))

        let saved = ["first.bin", "second.bin", "third.bin"]
        expectTrue(await waitUntil {
            saved.allSatisfy { (try? Data(contentsOf: env.dest.appendingPathComponent($0))) == payload }
        })
        XCTAssertEqual(outbox.acceptedIDs, ["first", "second", "third"], "in order, without the withdrawn one")
        XCTAssertEqual(outbox.cancelledIDs, [])
    }

    func testWaitingOffersAreDeclinedWhenFilesAreTurnedOff() async {
        let env = Env(); defer { env.cleanup() }
        let svc = FileTransferService(destinationDir: env.dest, tempDir: env.scratch)
        let outbox = Outbox()
        svc.attach(sender: outbox); svc.setEnabled(true)
        svc.handleInboundFrame(offer("active", "a.bin", Data([1])))
        svc.handleInboundFrame(offer("waiting", "b.bin", Data([1])))
        expectTrue(await waitUntil { outbox.acceptedIDs == ["active"] })

        svc.setEnabled(false)

        expectTrue(await waitUntil { Set(outbox.cancelledIDs) == ["active", "waiting"] })
        XCTAssertEqual(outbox.acceptedIDs, ["active"])
    }

    func testPeerCancelStopsAnOutgoingTransfer() async {
        let env = Env(); defer { env.cleanup() }
        let src = env.scratch.appendingPathComponent("out.bin")
        try? deterministic(seed: 4, count: 512 * 1024).write(to: src)
        let svc = FileTransferService(destinationDir: env.dest, tempDir: env.scratch)
        let outbox = Outbox()
        let result = TestBox<FileTransferProgress.Phase>()
        outbox.onFrame = { [weak svc] frame in
            switch frame.body {
            case .fileOffer(let o)?:
                var accept = CompoteEnvelope(); accept.fileAccept.transferID = o.transferID
                svc?.handleInboundFrame(accept)
            case .fileChunk(let c)? where c.offset == 0:
                var stop = CompoteEnvelope(); stop.fileCancel.transferID = c.transferID
                svc?.handleInboundFrame(stop)
            default: break
            }
        }
        svc.attach(sender: outbox); svc.setEnabled(true)
        svc.setProgressHandler { if $0.isTerminal { result.set($0.phase) } }
        svc.send(url: src)

        expectTrue(await waitTerminal(result))
        XCTAssertEqual(result.get(), .cancelled)
        XCTAssertEqual(outbox.completedIDs, [], "a file the phone refused must not be reported as sent")
    }

    /// The user's Cancel runs on the main thread; a stalled link must not freeze the app.
    func testCancelDoesNotWaitForAStalledLink() async {
        let env = Env(); defer { env.cleanup() }
        let svc = FileTransferService(destinationDir: env.dest, tempDir: env.scratch)
        let outbox = Outbox()
        svc.attach(sender: outbox); svc.setEnabled(true)
        svc.handleInboundFrame(offer("t", "a.bin", Data([1, 2])))
        expectTrue(await waitUntil { outbox.acceptedIDs == ["t"] })
        outbox.onFrame = { _ in Thread.sleep(forTimeInterval: 1) }

        let start = Date()
        svc.cancelActive()
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        expectTrue(await waitUntil { outbox.cancelledIDs == ["t"] })
    }

    /// A phone that sends faster than the disk writes must be slowed down, not buffered in memory.
    func testInboundQueueIsBounded() {
        let channel = FileFrameChannel(writer: { _ in })
        let delivered = TestCounter()
        let data = Data(count: 1024 * 1024)
        let frame = chunk("t", data)
        let done = expectation(description: "producer finished")
        Thread.detachNewThread {
            for _ in 0..<32 { channel.deliver(frame); delivered.increment() }
            done.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertLessThan(delivered.value, 16)
        channel.close()   // a closed channel must release the session's read thread
        wait(for: [done], timeout: 5)
    }
}
