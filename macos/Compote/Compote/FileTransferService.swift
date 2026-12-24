import Foundation
import UniformTypeIdentifiers
import CompoteProtocol
import CompoteTransport

/// The outbound seam file frames are written over — implemented by `LiveSession` (which serializes
/// them with heartbeat pings etc. on the shared transport). Injected as a fake in the self-test.
protocol FileFrameSending: AnyObject, Sendable {
    /// Serialized write of one file-transfer frame; throws on transport failure / a dead session.
    func sendFileFrame(_ env: CompoteEnvelope) throws
}

/// Errors surfaced by the file-transfer bridge (never carry file contents/paths).
enum FileTransferError: Error { case noSession }

/// An in-memory `FrameTransport` that bridges the (blocking) `FileTransfer` engine to the live
/// session, since `LiveSession` — not the engine — owns the single read loop:
///   • `readFrame` blocks on a queue that `LiveSession.route` feeds with inbound file frames, in order;
///   • `writeFrame` goes out through `LiveSession`'s serialized frame writer (so file chunks can never
///     interleave with a heartbeat ping mid-frame).
/// One channel exists per active transfer; `close()` unblocks a waiting `readFrame` with a clean EOF
/// (which the engine treats as an interruption that RETAINS the temp part for a later resume).
final class FileFrameChannel: FrameTransport, @unchecked Sendable {
    /// Received file bytes allowed to wait for the disk. Beyond this `deliver` blocks the session's
    /// read thread, so TCP slows the phone down instead of the file piling up in memory.
    static let maxQueuedBytes = 8 * 1024 * 1024

    private let cond = NSCondition()
    private var queue: [CompoteEnvelope] = []
    private var queuedBytes = 0
    private var closed = false
    private let writer: @Sendable (CompoteEnvelope) throws -> Void

    init(writer: @escaping @Sendable (CompoteEnvelope) throws -> Void) { self.writer = writer }

    func writeFrame(_ env: CompoteEnvelope) throws { try writer(env) }

    func readFrame() throws -> CompoteEnvelope? {
        cond.lock(); defer { cond.unlock() }
        while queue.isEmpty && !closed { cond.wait() }
        if queue.isEmpty { return nil }   // clean EOF at a frame boundary
        let env = queue.removeFirst()
        queuedBytes -= env.fileChunk.data.count
        cond.broadcast()
        return env
    }

    /// Hands one inbound file frame to the waiting engine, preserving arrival order. Blocks while too
    /// much is queued; never call it on the main thread.
    func deliver(_ env: CompoteEnvelope) {
        cond.lock(); defer { cond.unlock() }
        while queuedBytes >= Self.maxQueuedBytes && !closed { cond.wait() }
        guard !closed else { return }
        queue.append(env)
        queuedBytes += env.fileChunk.data.count
        cond.broadcast()
    }

    /// Puts a local cancel ahead of everything still queued. Never blocks.
    func deliverCancel(_ env: CompoteEnvelope) {
        cond.lock(); queue.insert(env, at: 0); cond.broadcast(); cond.unlock()
    }

    func close() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }
}

/// Drives the single in-flight file transfer (MVP: one at a time) over the live session, gated by the
/// `files` capability. Owned by `OnboardingModel` (like `ClipboardSync`): `attach`/`detach` bind it to
/// the live session, `setEnabled` follows the phone's `files` capability, and inbound `FileOffer`s that
/// arrive while enabled start a receiver into `destinationDir` (default ~/Downloads) via a temp part in
/// the app-scoped scratch dir + SHA-256 verify + atomic rename (all in `CompoteTransport.FileReceiver`).
///
/// `@unchecked Sendable`: inbound frames arrive on `LiveSession`'s read thread and the blocking engine
/// runs on its own thread; a single `NSLock` guards the mutable transfer state. Progress hops to the
/// main actor at the `onProgress` call site. File CONTENTS and full paths are NEVER logged.
final class FileTransferService: @unchecked Sendable {
    /// Hard ceiling on an accepted incoming file (declines larger offers with a `FileCancel`).
    static let maxIncomingBytes: Int64 = 4 * 1024 * 1024 * 1024   // 4 GiB — shared cross-device cap (matches Android)

    /// Launch-sweep TTL for orphaned `.part` staging files. An interrupted transfer's part is kept for
    /// resume within the SAME app run, but a part can NEVER resume across a relaunch — so on init we
    /// delete parts older than this so sensitive plaintext does not linger at rest indefinitely (SF-1).
    static let partialTTL: TimeInterval = 24 * 60 * 60

    /// Where verified received files are atomically renamed (default ~/Downloads — see entitlements).
    let destinationDir: URL
    /// App-scoped scratch for the in-progress `.part` (never the destination volume's user area).
    let tempDir: URL
    let maxBytes: Int64

    private let lock = NSLock()
    /// The live outbound seam while attached; weak — `LiveSession` owns its own lifetime.
    private weak var sender: FileFrameSending?
    /// The active transfer's channel, or nil when idle. Non-nil ⇒ busy (single-transfer MVP).
    private var channel: FileFrameChannel?
    private var activeID: String?
    private var cancelled = false
    /// Accepted offers waiting for the active transfer to end, oldest first. The peer sends nothing
    /// for them until it gets a `FileAccept`.
    private var waitingOffers: [CompoteEnvelope] = []
    private static let maxWaitingOffers = 64
    /// Follows the phone's live `files` capability. When true, ANY inbound offer is accepted (a peer
    /// may legitimately push a file on explicit user action) — today's behavior.
    private var filesEnabled = false
    /// True when `files` is OFF but `photos` is live: the receiver is armed ONLY to catch the
    /// `FileOffer` that answers a `PhotoDownloadRequest` (§8.8). In this mode an offer is accepted ONLY
    /// if it correlates to a pending photo download this session issued (see `pendingPhotoDownloads`) —
    /// an unsolicited offer is declined so a photos-only session can never be coaxed into saving an
    /// arbitrary file. When BOTH files and photos are on, `filesEnabled` wins (accept-any).
    private var photosArmed = false
    /// Outstanding `PhotoDownloadRequest`s this session issued and not yet answered. The photo download
    /// (§8.8) is answered by a `FileOffer` whose `transfer_id` is opaque (it does NOT carry the photo
    /// id), so correlation is an expectation gate: bumped when a download is requested
    /// (`notePhotoDownloadRequested`), consumed when a photos-only offer is accepted. Guarded by `lock`.
    private var pendingPhotoDownloads = 0
    private var progressHandler: (@Sendable (FileTransferProgress) -> Void)?

    /// M-P2-4: a SINGLE ordered delivery channel for progress/terminal updates. Every `publish` yields
    /// here in call order; the owner drains it from ONE serial `for await` loop on the main actor, so
    /// ticks can never reorder (the bar can't jump backward, and a `.transferring` tick can't land after
    /// `.completed`). Replaces the old per-tick `Task { @MainActor }` hop, whose ordering to the actor
    /// was not guaranteed. Buffering is unbounded so no update is ever dropped.
    let progressStream: AsyncStream<FileTransferProgress>
    private let progressContinuation: AsyncStream<FileTransferProgress>.Continuation

    init(destinationDir: URL? = nil, tempDir: URL? = nil, maxBytes: Int64 = FileTransferService.maxIncomingBytes) {
        (self.progressStream, self.progressContinuation) =
            AsyncStream<FileTransferProgress>.makeStream(bufferingPolicy: .unbounded)
        let fm = FileManager.default
        self.destinationDir = destinationDir
            ?? (try? fm.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: false))
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        self.tempDir = tempDir
            ?? fm.temporaryDirectory.appendingPathComponent("compote-filetransfer", isDirectory: true)
        self.maxBytes = maxBytes
        // SF-1: on service init (app launch), sweep orphaned partials that can never resume this run.
        sweepStalePartials(olderThan: Self.partialTTL)
    }

    // MARK: - Partial (`.part`) staging hygiene (SF-1)

    /// Deletes stale `.part` staging files (last modified more than `ttl` ago) from OUR scratch dir
    /// only. Called on init: an interrupted transfer's part can never resume across a relaunch, so
    /// orphaned plaintext must not linger at rest. Best-effort; only ever touches `*.part` in `tempDir`.
    func sweepStalePartials(olderThan ttl: TimeInterval) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: tempDir, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return }
        let cutoff = Date().addingTimeInterval(-ttl)
        for url in entries where url.pathExtension == "part" {
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
            if let mtime, mtime > cutoff { continue }   // recent — may still resume within this run
            try? fm.removeItem(at: url)
        }
    }

    /// Purges ALL `.part` staging files from OUR scratch dir immediately — called on Forget/unpair:
    /// the peer relationship is gone and resume across a re-pair is impossible, so retained partial
    /// plaintext is dead weight that must not survive the unpair. Best-effort; only touches `*.part`.
    func purgePartials() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: tempDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
        for url in entries where url.pathExtension == "part" {
            try? fm.removeItem(at: url)
        }
    }

    /// Sets the progress/lifecycle sink. Set once by the owner before the first session; read on the
    /// engine thread.
    func setProgressHandler(_ handler: @escaping @Sendable (FileTransferProgress) -> Void) {
        lock.lock(); progressHandler = handler; lock.unlock()
    }

    // MARK: - Session binding (mirrors ClipboardSync.start/stop)

    /// Binds to a live session's outbound seam. Idempotent.
    func attach(sender: FileFrameSending) { lock.lock(); self.sender = sender; lock.unlock() }

    /// Unbinds from the (dying) session: drop the seam, close any active channel so the engine thread
    /// unwinds as `.interrupted` (which RETAINS the temp part for a later resume), and forget any
    /// outstanding photo-download expectations (they belonged to the dead session).
    func detach() {
        lock.lock(); let ch = channel; sender = nil; pendingPhotoDownloads = 0; waitingOffers = []; lock.unlock()
        ch?.close()
    }

    /// Convenience for the `files` capability alone: `on` ⇒ accept ANY inbound offer (today's
    /// behavior); off ⇒ receiver disabled. Photos-only sessions use `setReceivePolicy` instead.
    func setEnabled(_ on: Bool) { setReceivePolicy(filesEnabled: on, photosOnly: false) }

    /// Sets the inbound receive policy from the phone's live capabilities:
    /// - `filesEnabled` (files capability live): accept ANY inbound offer — unchanged behavior.
    /// - `photosOnly` (files OFF, photos live): accept an offer ONLY if it correlates to a pending
    ///   `PhotoDownloadRequest` this session issued; decline unsolicited offers with a `FileCancel`.
    /// When both are false the receiver is off and any active transfer is cancelled. `filesEnabled`
    /// takes precedence when both would be true.
    func setReceivePolicy(filesEnabled: Bool, photosOnly: Bool) {
        lock.lock()
        self.filesEnabled = filesEnabled
        self.photosArmed = photosOnly
        if !filesEnabled && !photosOnly { pendingPhotoDownloads = 0 }
        let declined = filesEnabled ? [] : waitingOffers   // they were accepted under the old policy
        if !filesEnabled { waitingOffers = [] }
        let snd = sender
        lock.unlock()
        if !declined.isEmpty {
            // Called on the main actor, and the write blocks while the link is stalled.
            DispatchQueue.global(qos: .userInitiated).async {
                for env in declined { try? snd?.sendFileFrame(Self.cancelFrame(env.fileOffer.transferID, "files disabled")) }
            }
        }
        if !filesEnabled && !photosOnly { cancelActive() }
    }

    /// Records that the gallery just issued a `PhotoDownloadRequest`: the phone will answer with a
    /// `FileOffer`, so arm the correlation gate to accept exactly one otherwise-unsolicited offer under
    /// a photos-only session. Called on the main actor from `OnboardingModel`; thread-safe via `lock`.
    func notePhotoDownloadRequested() {
        lock.lock(); pendingPhotoDownloads += 1; lock.unlock()
    }

    // MARK: - Inbound routing (called on LiveSession's read thread, in order)

    /// Routes one inbound file frame. A frame for the active transfer is delivered to its channel
    /// (preserving order); late frames of an earlier transfer are ignored, and an offer that arrives
    /// while busy waits its turn. A fresh `FileOffer` starts a receiver when the receive policy allows it;
    /// otherwise it is politely declined with a `FileCancel` so the peer stops (never a silent hang).
    /// Any other stray body with no active transfer is ignored (§2 forward-compat).
    ///
    /// Correlation gate: with `files` live any offer is accepted (unchanged). With `files` OFF and only
    /// `photos` arming the receiver, an offer is accepted ONLY if it answers a pending photo download
    /// this session issued — one expectation is consumed per accepted offer — so an unsolicited offer
    /// under a photos-only session is declined and nothing is saved.
    func handleInboundFrame(_ env: CompoteEnvelope) {
        lock.lock()
        if let ch = channel, Self.transferID(of: env) == activeID {
            // A sender only reads the reply to its offer, so it learns of a later cancel from this flag.
            if case .fileCancel = env.body { cancelled = true }
            lock.unlock()
            ch.deliver(env)
            return
        }
        if case .fileCancel(let cancel) = env.body {   // the peer withdrew an offer that was still waiting
            waitingOffers.removeAll { $0.fileOffer.transferID == cancel.transferID }
        }
        guard case .fileOffer(let offer) = env.body else { lock.unlock(); return }
        let snd = sender
        let attached = sender != nil
        let accept: Bool
        let declineReason: String
        if !attached || (!filesEnabled && !photosArmed) {
            accept = false; declineReason = "files disabled"
        } else if waitingOffers.count >= Self.maxWaitingOffers {
            accept = false; declineReason = "busy"
        } else if filesEnabled {
            accept = true; declineReason = ""
        } else if pendingPhotoDownloads > 0 {        // photos-only + a matching outstanding download
            pendingPhotoDownloads -= 1
            accept = true; declineReason = ""
        } else {                                     // photos-only + no outstanding download ⇒ unsolicited
            accept = false; declineReason = "unsolicited offer"
        }
        guard accept else {
            lock.unlock()
            try? snd?.sendFileFrame(Self.cancelFrame(offer.transferID, declineReason))
            return
        }
        if channel != nil {                          // one transfer at a time: `finish` starts this one
            waitingOffers.append(env)
            lock.unlock()
            return
        }
        // M-P1-3: claim the single channel slot ATOMICALLY, still under the SAME lock that saw
        // `channel == nil`. A concurrent `send()` therefore can't win the old check→build→assign gap
        // and orphan a second channel (whose engine thread would block forever in `readFrame`).
        let channel = makeChannel()
        self.channel = channel; activeID = offer.transferID; cancelled = false
        lock.unlock()
        startReceive(channel: channel, offerEnv: env, offer: offer)
    }

    // MARK: - Send (drop / picker → offer + stream)

    /// Begins sending `url` to the phone: builds the `FileOffer` (name/size/mime/sha256) and streams
    /// 64 KiB chunks via `FileSender`. A no-op if disabled, unattached, or already busy (single-transfer
    /// MVP). Access to a sandbox-granted (dropped / panel-picked) URL is held for the transfer.
    func send(url: URL) {
        let id = UUID().uuidString
        let display = url.lastPathComponent
        let total = Int64((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0)

        // M-P1-3: build the channel first, then check-AND-set under ONE lock acquisition. Checking
        // `channel == nil` and assigning in the same critical section closes the TOCTOU window a
        // concurrent inbound `FileOffer` (`handleInboundFrame`) could otherwise win → two channels.
        let channel = makeChannel()
        lock.lock()
        // Sending is a `files`-only affordance — a photos-only session never pushes files out.
        guard filesEnabled, sender != nil, self.channel == nil else { lock.unlock(); return }
        self.channel = channel; activeID = id; cancelled = false
        lock.unlock()

        publish(FileTransferProgress(id: id, direction: .sending, name: display,
                                     bytesTransferred: 0, totalBytes: total, phase: .waiting))

        let thread = Thread { [weak self] in
            guard let self else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let result: TransferResult
            do {
                result = try FileSender.send(
                    transport: channel, source: url, transferID: id,
                    name: FileName.sanitize(display), mime: Self.mimeType(url),
                    isCancelled: { [weak self] in self?.isCancelled(id) ?? true },
                    progress: { [weak self] sent, tot in
                        self?.publish(FileTransferProgress(id: id, direction: .sending, name: display,
                                                           bytesTransferred: sent, totalBytes: tot,
                                                           phase: .transferring))
                    })
            } catch { result = .failed(reason: "send error") }
            self.finish(id: id, direction: .sending, name: display, total: total, result: result)
        }
        thread.name = "app.compote.filetransfer.send"
        thread.stackSize = 512 * 1024
        startThread(thread)
    }

    // MARK: - Receive

    /// `channel` is already claimed (and `activeID`/`cancelled` set) by the caller under the lock that
    /// saw `channel == nil` (M-P1-3), so there is no re-check/re-assign gap here.
    private func startReceive(channel: FileFrameChannel, offerEnv: CompoteEnvelope, offer: CompoteFileOffer) {
        let id = offer.transferID
        let display = FileName.sanitize(offer.name)
        let total = offer.size

        channel.deliver(offerEnv)   // the engine reads the offer first
        publish(FileTransferProgress(id: id, direction: .receiving, name: display,
                                     bytesTransferred: 0, totalBytes: total, phase: .waiting))

        let thread = Thread { [weak self] in
            guard let self else { return }
            let result: TransferResult
            do {
                result = try FileReceiver.receive(
                    transport: channel, destDir: self.destinationDir, tempDir: self.tempDir,
                    accept: { [weak self] o in self?.acceptOffer(o) ?? false },
                    progress: { [weak self] done, tot in
                        self?.publish(FileTransferProgress(id: id, direction: .receiving, name: display,
                                                           bytesTransferred: done, totalBytes: tot,
                                                           phase: .transferring))
                    })
            } catch { result = .failed(reason: "receive error") }
            self.finish(id: id, direction: .receiving, name: display, total: total, result: result)
        }
        thread.name = "app.compote.filetransfer.recv"
        thread.stackSize = 512 * 1024
        startThread(thread)
    }

    /// Policy gate for an inbound offer: sane, non-negative, within the size cap, and it FITS on the
    /// destination volume (with headroom) — otherwise decline (→ `FileCancel`, nothing written).
    private func acceptOffer(_ offer: CompoteFileOffer) -> Bool {
        guard offer.size >= 0, offer.size <= maxBytes else { return false }
        if let free = freeSpace(), offer.size > free { return false }
        return true
    }

    private func freeSpace() -> Int64? {
        (try? destinationDir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    // MARK: - Cancel / completion

    /// Cancels the active transfer (user Cancel, or `files` turned off): tell the peer to stop and
    /// unblock/clean our own engine. Delivering a `FileCancel` into the channel makes the receiver
    /// delete its temp part (→ `.cancelled`) and unblocks a sender still awaiting `FileAccept`; a
    /// mid-stream sender also observes `isCancelled` and stops.
    func cancelActive() {
        lock.lock()
        guard let ch = channel, let id = activeID else { lock.unlock(); return }
        cancelled = true
        let snd = sender
        lock.unlock()
        let cancel = Self.cancelFrame(id, "cancelled by user")
        ch.deliverCancel(cancel)
        // Called on the main actor, and the write blocks while the link is stalled.
        DispatchQueue.global(qos: .userInitiated).async { try? snd?.sendFileFrame(cancel) }
    }

    private func finish(id: String, direction: FileTransferProgress.Direction,
                        name: String, total: Int64, result: TransferResult) {
        lock.lock()
        if activeID == id { channel?.close(); channel = nil; activeID = nil; cancelled = false }
        var next: (channel: FileFrameChannel, offer: CompoteEnvelope)?
        if channel == nil, !waitingOffers.isEmpty {
            let offer = waitingOffers.removeFirst()
            let claimed = makeChannel()
            channel = claimed; activeID = offer.fileOffer.transferID
            next = (claimed, offer)
        }
        lock.unlock()

        let phase: FileTransferProgress.Phase
        var bytes = total
        switch result {
        case .completed(let b, _): phase = .completed; bytes = direction == .receiving ? total : b
        case .cancelled:           phase = .cancelled
        case .interrupted:         phase = .interrupted
        case .failed:              phase = .failed
        }
        publish(FileTransferProgress(id: id, direction: direction, name: name,
                                     bytesTransferred: bytes, totalBytes: total, phase: phase))
        if let next { startReceive(channel: next.channel, offerEnv: next.offer, offer: next.offer.fileOffer) }
    }

    // MARK: - helpers

    private func makeChannel() -> FileFrameChannel {
        FileFrameChannel(writer: { [weak self] env in
            guard let snd = self?.currentSender() else { throw FileTransferError.noSession }
            try snd.sendFileFrame(env)
        })
    }

    private func currentSender() -> FileFrameSending? { lock.lock(); defer { lock.unlock() }; return sender }

    private func isCancelled(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }; return cancelled && activeID == id
    }

    private func startThread(_ t: Thread) { lock.lock(); let _ = t; lock.unlock(); t.start() }

    private func publish(_ p: FileTransferProgress) {
        lock.lock(); let handler = progressHandler; lock.unlock()
        // Ordered fan-out: the stream preserves yield order for its single consumer (M-P2-4); the
        // optional synchronous handler remains for headless self-tests / unit harnesses.
        progressContinuation.yield(p)
        handler?(p)
    }

    private static func transferID(of env: CompoteEnvelope) -> String? {
        switch env.body {
        case .fileOffer(let f): return f.transferID
        case .fileAccept(let f): return f.transferID
        case .fileChunk(let f): return f.transferID
        case .fileComplete(let f): return f.transferID
        case .fileCancel(let f): return f.transferID
        default: return nil
        }
    }

    private static func cancelFrame(_ id: String, _ reason: String) -> CompoteEnvelope {
        var env = CompoteEnvelope(); env.protocolVersion = 1
        var cancel = CompoteFileCancel(); cancel.transferID = id; cancel.reason = reason
        env.fileCancel = cancel
        return env
    }

    /// Best-effort MIME from the extension (advisory only; the receiver never trusts it).
    private static func mimeType(_ url: URL) -> String {
        (UTType(filenameExtension: url.pathExtension)?.preferredMIMEType) ?? "application/octet-stream"
    }
}
