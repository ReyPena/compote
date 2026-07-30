#if DEBUG
import Foundation
import AppKit
import Crypto
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--files-selftest`) verification of the file-transfer wiring added for the
/// Connected screen. No phone is scriptable here, so two REAL `FileTransferService` instances are
/// cross-wired (each one's outbound `FileFrameSending` forwards straight into the other's
/// `handleInboundFrame`) — exactly the `LiveSession` bridge, minus the socket — and driven over
/// temp dirs:
///   • round-trip: `send(url:)` → the peer's inbound `FileOffer` starts a receiver that verifies +
///     atomic-renames the file, with progress observed on BOTH ends (offer carries name/size/sha256);
///   • decline (too big): a tiny receive cap → the offer is declined with a `FileCancel`, nothing
///     written, the sender ends `.cancelled`;
///   • gated OFF: with `files` disabled the receiver starts NO transfer and declines with a
///     `FileCancel` (never a silent hang).
///
/// Compiled out of Release; never runs in a normal launch (mirrors `ConnectedSelfTest`).
enum FileTransferSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--files-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        await roundTrip()
        await declineTooBig()
        await gatedOff()
        partialHygiene()
        NSLog("COMPOTE_FILES_SELFTEST=DONE")
    }

    // MARK: - SF-1) `.part` hygiene: stale swept on init; Forget purges all partials

    @MainActor private static func partialHygiene() {
        guard let env = makeEnv() else { return check("partial.setup", false) }
        defer { env.cleanup() }
        let fm = FileManager.default

        // A stale `.part` (mtime 48 h ago) in the scratch dir is swept on service init.
        let stale = env.scratch.appendingPathComponent("leftover.abcdef0123456789.part")
        fm.createFile(atPath: stale.path, contents: Data([0xDE, 0xAD]))
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(-48 * 3600)],
                              ofItemAtPath: stale.path)
        // A fresh `.part` is kept by the TTL sweep (an in-flight transfer may still resume this run).
        let fresh = env.scratch.appendingPathComponent("inflight.fedcba9876543210.part")
        fm.createFile(atPath: fresh.path, contents: Data([0x01]))

        let svc = FileTransferService(destinationDir: env.dest, tempDir: env.scratch)   // init sweeps
        check("partial.stale-swept-on-init", !fm.fileExists(atPath: stale.path))
        check("partial.fresh-kept-on-init", fm.fileExists(atPath: fresh.path))

        // A non-`.part` file is NEVER touched (only our staging files).
        let keep = env.scratch.appendingPathComponent("notes.txt")
        fm.createFile(atPath: keep.path, contents: Data([0x02]))

        // Forget purges ALL partials immediately (peer gone → no resume across a re-pair).
        svc.purgePartials()
        check("partial.fresh-purged-on-forget", !fm.fileExists(atPath: fresh.path))
        check("partial.nonpart-untouched-on-forget", fm.fileExists(atPath: keep.path))
    }

    // MARK: - A) Round-trip: send → receive, verified + atomic-renamed, progress on both ends

    @MainActor private static func roundTrip() async {
        guard let env = makeEnv() else { return check("roundtrip.setup", false) }
        defer { env.cleanup() }
        let payload = deterministic(seed: 7, count: 256 * 1024 + 321)   // multi-chunk, non-aligned tail
        let src = env.scratch.appendingPathComponent("photo.bin")
        try? payload.write(to: src)

        let (sender, receiver, wire) = env.makePair(receiverDest: env.dest, maxBytes: .max)
        sender.setEnabled(true); receiver.setEnabled(true)

        sender.send(url: src)
        let sentOK = await waitTerminal(wire.senderResult)
        let recvOK = await waitTerminal(wire.receiverResult)

        check("roundtrip.sender-completed", isCompleted(wire.senderResult.get()))
        check("roundtrip.receiver-completed", isCompleted(wire.receiverResult.get()))
        check("roundtrip.progress-observed", wire.receiverSawProgress.value && wire.senderSawProgress.value)

        // The offer the sender put on the wire carries the sanitized name, exact size, and real sha256.
        if let offer = wire.capturedOffer.get() {
            check("roundtrip.offer-name", offer.name == "photo.bin")
            check("roundtrip.offer-size", offer.size == Int64(payload.count))
            check("roundtrip.offer-sha", offer.sha256 == Data(SHA256.hash(data: payload)))
        } else { check("roundtrip.offer-captured", false) }

        // The received file exists in the destination and is byte-for-byte identical.
        let dest = env.dest.appendingPathComponent("photo.bin")
        let received = (try? Data(contentsOf: dest)) ?? Data()
        check("roundtrip.file-saved", FileManager.default.fileExists(atPath: dest.path))
        check("roundtrip.bytes-match", received == payload)
        // No temp part left behind on success.
        let parts = (try? FileManager.default.contentsOfDirectory(atPath: env.scratch.path))?
            .filter { $0.hasSuffix(".part") } ?? []
        check("roundtrip.no-part-left", parts.isEmpty)
        _ = (sentOK, recvOK)
    }

    // MARK: - B) Decline (too big): FileCancel back, nothing written

    @MainActor private static func declineTooBig() async {
        guard let env = makeEnv() else { return check("decline.setup", false) }
        defer { env.cleanup() }
        let payload = deterministic(seed: 3, count: 200 * 1024)
        let src = env.scratch.appendingPathComponent("big.bin")
        try? payload.write(to: src)

        let (sender, receiver, wire) = env.makePair(receiverDest: env.dest, maxBytes: 1024)  // cap far below size
        sender.setEnabled(true); receiver.setEnabled(true)

        sender.send(url: src)
        _ = await waitTerminal(wire.senderResult)

        check("decline.sender-cancelled", isCancelled(wire.senderResult.get()))
        check("decline.receiver-sent-cancel", wire.receiverSentCancel.value)
        check("decline.nothing-written",
              !FileManager.default.fileExists(atPath: env.dest.appendingPathComponent("big.bin").path))
    }

    // MARK: - C) Gated OFF: no receiver started, offer declined

    @MainActor private static func gatedOff() async {
        guard let env = makeEnv() else { return check("gated.setup", false) }
        defer { env.cleanup() }
        let payload = deterministic(seed: 5, count: 128 * 1024)
        let src = env.scratch.appendingPathComponent("secret.bin")
        try? payload.write(to: src)

        let (sender, receiver, wire) = env.makePair(receiverDest: env.dest, maxBytes: .max)
        sender.setEnabled(true)
        receiver.setEnabled(false)   // files capability OFF on the receiving side

        sender.send(url: src)
        _ = await waitTerminal(wire.senderResult)

        check("gated.sender-cancelled", isCancelled(wire.senderResult.get()))
        check("gated.receiver-declined", wire.receiverSentCancel.value)
        check("gated.no-progress", !wire.receiverSawProgress.value)   // no receiver ever started
        check("gated.nothing-written",
              !FileManager.default.fileExists(atPath: env.dest.appendingPathComponent("secret.bin").path))
    }

    // MARK: - Cross-wired pair (the LiveSession bridge, minus the socket)

    /// A relay: forwards each written file frame straight into the peer service's inbound handler, and
    /// records what crossed it (offer capture / FileCancel flag) for the assertions.
    private final class Relay: FileFrameSending, @unchecked Sendable {
        weak var peer: FileTransferService?
        let onFrame: (CompoteEnvelope) -> Void
        init(onFrame: @escaping (CompoteEnvelope) -> Void) { self.onFrame = onFrame }
        func sendFileFrame(_ env: CompoteEnvelope) throws {
            onFrame(env)
            peer?.handleInboundFrame(env)
        }
    }

    /// Observed state of one cross-wired pair (thread-safe boxes; engines run off-main).
    private final class Wire: @unchecked Sendable {
        let senderResult = Box<FileTransferProgress.Phase>()
        let receiverResult = Box<FileTransferProgress.Phase>()
        let capturedOffer = Box<CompoteFileOffer>()
        let senderSawProgress = Flag()
        let receiverSawProgress = Flag()
        let receiverSentCancel = Flag()
    }

    private final class TestEnv {
        let root: URL
        var scratch: URL { root.appendingPathComponent("scratch") }
        var dest: URL { root.appendingPathComponent("dest") }
        // Relays are retained here (the services hold their sender weakly).
        private var relays: [Relay] = []

        init?() {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("compote-files-selftest-\(UUID().uuidString)")
            do {
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            } catch { return nil }
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        /// Builds a sender+receiver whose outbound seams are cross-wired to each other.
        func makePair(receiverDest: URL, maxBytes: Int64) -> (FileTransferService, FileTransferService, Wire) {
            let wire = Wire()
            let sender = FileTransferService(destinationDir: dest, tempDir: scratch, maxBytes: maxBytes)
            let receiver = FileTransferService(destinationDir: receiverDest, tempDir: scratch, maxBytes: maxBytes)

            let toReceiver = Relay { env in
                if case .fileOffer(let o) = env.body { wire.capturedOffer.set(o) }
            }
            let toSender = Relay { env in
                if case .fileCancel = env.body { wire.receiverSentCancel.set() }
            }
            toReceiver.peer = receiver
            toSender.peer = sender
            relays.append(contentsOf: [toReceiver, toSender])

            sender.attach(sender: toReceiver)     // sender writes → receiver's inbound handler
            receiver.attach(sender: toSender)     // receiver writes → sender's inbound handler

            sender.setProgressHandler { p in
                if p.phase == .transferring { wire.senderSawProgress.set() }
                if p.isTerminal { wire.senderResult.set(p.phase) }
            }
            receiver.setProgressHandler { p in
                if p.phase == .transferring { wire.receiverSawProgress.set() }
                if p.isTerminal { wire.receiverResult.set(p.phase) }
            }
            return (sender, receiver, wire)
        }
    }

    @MainActor private static func makeEnv() -> TestEnv? { TestEnv() }

    // MARK: - helpers

    private static func isCompleted(_ p: FileTransferProgress.Phase?) -> Bool { p == .completed }
    private static func isCancelled(_ p: FileTransferProgress.Phase?) -> Bool { p == .cancelled }

    private static func deterministic(seed: UInt64, count: Int) -> Data {
        var state = seed &+ 0x9E3779B97F4A7C15
        var bytes = [UInt8](); bytes.reserveCapacity(count)
        for _ in 0..<count {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            bytes.append(UInt8(truncatingIfNeeded: state))
        }
        return Data(bytes)
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock(); private var value: T?
        func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
        func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock(); private var flag = false
        func set() { lock.lock(); flag = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    }

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_FILES_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }

    @MainActor private static func waitTerminal(_ box: Box<FileTransferProgress.Phase>) async -> Bool {
        for _ in 0..<300 {
            if box.get() != nil { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }
}
#endif
