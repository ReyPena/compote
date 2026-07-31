#if DEBUG
import Foundation
import AppKit
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--photos-selftest`) verification of the photos-gallery wiring added for the
/// Connected screen (PROTOCOL.md §8.8). No phone is scriptable here, so a fake `PhotoRequesting`
/// captures the request frames the model emits, and an in-memory `FrameTransport` drives the real
/// `LiveSession.route`. Covers:
///   • browse: `requestFirstPage` emits a `PhotoLibraryRequest{cursor:""}`; a `PhotoListing` populates
///     the grid; nearing the end emits the next `PhotoLibraryRequest{cursor: next_cursor}`; an empty
///     `next_cursor` stops paging;
///   • thumbnails: visible cells emit ONE batched `PhotoThumbnailRequest` (deduped, visible-only); a
///     `PhotoThumbnail` JPEG decodes into the cell cache; an already-cached id is never re-requested;
///   • download: tapping emits a `PhotoDownloadRequest`, and the answering `FileOffer` routes into the
///     EXISTING `FileTransferService` receiver (verified round-trip → file saved);
///   • gated OFF: with `photos` disabled the model is inert (no requests) and its state is cleared;
///   • routing: `LiveSession` routes inbound `PhotoListing`/`PhotoThumbnail` to its callbacks.
///
/// Compiled out of Release; never runs in a normal launch (mirrors `FileTransferSelfTest`).
enum PhotoGallerySelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--photos-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        await browseAndPaging()
        await thumbnails()
        await downloadRoutesIntoFilesReceiver()
        await photosOnlyCorrelation()
        gatedOff()
        await liveRouting()
        saveAffordanceRevealUnit()
        NSLog("COMPOTE_PHOTOS_SELFTEST=DONE")
    }

    // MARK: - F) Per-tile save button is hover-gated but stays reachable (keyboard / VoiceOver / stills)

    /// The save/download button is revealed on hover so the grid isn't busy with an always-on button on
    /// every tile — but it must stay present/reachable where hover isn't a usable interaction: keyboard
    /// focus, VoiceOver, and snapshot stills (which can't hover). Asserts `PhotoSaveAffordance.revealed`.
    @MainActor private static func saveAffordanceRevealUnit() {
        // Idle (no hover, no focus, no VoiceOver, live app): hidden — the decluttered default.
        check("save.hidden-when-idle",
              !PhotoSaveAffordance.revealed(hovering: false, focused: false, voiceOver: false, snapshot: false))
        // Revealed on hover.
        check("save.revealed-on-hover",
              PhotoSaveAffordance.revealed(hovering: true, focused: false, voiceOver: false, snapshot: false))
        // Revealed on keyboard focus (reachable without a pointer).
        check("save.revealed-on-focus",
              PhotoSaveAffordance.revealed(hovering: false, focused: true, voiceOver: false, snapshot: false))
        // Always shown while VoiceOver is running (hover isn't a usable interaction there).
        check("save.revealed-under-voiceover",
              PhotoSaveAffordance.revealed(hovering: false, focused: false, voiceOver: true, snapshot: false))
        // Always shown in stills — snapshots can't hover, so the affordance is still visible for review.
        check("save.revealed-in-snapshot",
              PhotoSaveAffordance.revealed(hovering: false, focused: false, voiceOver: false, snapshot: true))
    }

    // MARK: - A) Browse: first page → grid; paging requests next_cursor; empty cursor stops

    @MainActor private static func browseAndPaging() async {
        let fake = FakeRequester()
        let gallery = PhotoGalleryModel()
        gallery.attach(requester: fake)
        gallery.setEnabled(true)

        gallery.requestFirstPage()
        check("browse.first-page-request",
              fake.libraryRequests.count == 1 && fake.libraryRequests.first?.cursor == "")

        gallery.applyListing(listing(ids: (0..<20).map { "p\($0)" }, next: "cursor-1"))
        check("browse.grid-populated", gallery.items.count == 20)
        check("browse.newest-first-order", gallery.items.first?.id == "p0" && gallery.items.last?.id == "p19")

        // Nearing the end triggers the next page with the carried cursor.
        gallery.requestNextPageIfNeeded(reaching: gallery.items[15])
        check("browse.paging-request",
              fake.libraryRequests.count == 2 && fake.libraryRequests.last?.cursor == "cursor-1")

        gallery.applyListing(listing(ids: (20..<30).map { "p\($0)" }, next: ""))
        check("browse.page-appended", gallery.items.count == 30)

        // Empty next_cursor ⇒ no more pages: a further near-end appearance emits nothing new.
        let before = fake.libraryRequests.count
        gallery.requestNextPageIfNeeded(reaching: gallery.items.last!)
        check("browse.paging-stops", fake.libraryRequests.count == before)
    }

    // MARK: - B) Thumbnails: batched + visible-only; decode; no re-request

    @MainActor private static func thumbnails() async {
        let fake = FakeRequester()
        let gallery = PhotoGalleryModel()
        gallery.attach(requester: fake)
        gallery.setEnabled(true)
        gallery.applyListing(listing(ids: ["a", "b", "c"], next: ""))

        // Three visible cells → coalesced into ONE batched request carrying exactly those ids.
        gallery.noteVisible("a"); gallery.noteVisible("b"); gallery.noteVisible("c")
        gallery.flushPendingThumbnails()
        check("thumb.one-batched-request", fake.thumbnailRequests.count == 1)
        check("thumb.batch-ids", Set(fake.thumbnailRequests.first ?? []) == ["a", "b", "c"])

        // A real JPEG decodes (off-main, downscaled) into the cell cache.
        let jpeg = makeJPEG()
        check("thumb.jpeg-nonempty", !jpeg.isEmpty)
        gallery.applyThumbnail(thumbnail(id: "a", jpeg: jpeg))
        check("thumb.decoded", await waitFor { gallery.thumbnails["a"] != nil })

        // An already-cached / already-requested id is never re-requested.
        gallery.noteVisible("a"); gallery.noteVisible("b")
        gallery.flushPendingThumbnails()
        check("thumb.no-rerequest", fake.thumbnailRequests.count == 1)

        // Over-budget payload is dropped (frame-size safety), not cached.
        var big = CompotePhotoThumbnail(); big.id = "c"
        big.jpeg = Data(count: PhotoGalleryModel.maxThumbnailBytes + 1)
        gallery.applyThumbnail(big)
        check("thumb.over-budget-dropped", gallery.thumbnails["c"] == nil)

        // M-P1-2: a decompression-bomb thumbnail (small bytes, huge declared dimensions) is REJECTED —
        // its declared size is read first and no full bitmap is ever allocated.
        let bomb = makeWideJPEG(width: SafeImageDecode.maxSourcePixels + 1000, height: 8)
        check("thumb.bomb-jpeg-small", bomb.count < PhotoGalleryModel.maxThumbnailBytes)
        gallery.applyThumbnail(thumbnail(id: "d", jpeg: bomb))
        // Give any (non-)decode a chance to run; the id must never become cached.
        var bombStayedOut = true
        for _ in 0..<15 {
            try? await Task.sleep(for: .milliseconds(20))
            if gallery.thumbnails["d"] != nil { bombStayedOut = false; break }
        }
        check("thumb.bomb-rejected", bombStayedOut)

        // A normal, in-budget image decodes; a larger-than-budget source is downscaled (proved directly
        // via SafeImageDecode, which bypasses the 64 KB compressed-thumbnail cap).
        gallery.applyThumbnail(thumbnail(id: "e", jpeg: makeJPEG()))
        check("thumb.normal-decoded", await waitFor { gallery.thumbnails["e"] != nil })
        if let img = SafeImageDecode.downscaledImage(from: makeWideJPEG(width: 1024, height: 1024),
                                                     maxPixel: SafeImageDecode.thumbnailMaxPixel) {
            check("thumb.downscaled",
                  Int(img.size.width) <= SafeImageDecode.thumbnailMaxPixel
                  && Int(img.size.height) <= SafeImageDecode.thumbnailMaxPixel)
        } else {
            check("thumb.downscaled", false)
        }
    }

    // MARK: - C) Download: PhotoDownloadRequest emitted + FileOffer routes into the files receiver

    @MainActor private static func downloadRoutesIntoFilesReceiver() async {
        let fake = FakeRequester()
        let gallery = PhotoGalleryModel()
        gallery.attach(requester: fake)
        gallery.setEnabled(true)
        gallery.applyListing(listing(ids: ["photo-42"], next: ""))

        gallery.download(id: "photo-42")
        check("download.request-emitted", fake.downloadRequests == ["photo-42"])

        // The phone answers a download with a FileOffer over the EXISTING file engine. Prove the same
        // FileTransferService receiver handles it: cross-wire a sender → receiver and round-trip a file.
        guard let env = makeTransferEnv() else { return check("download.setup", false) }
        defer { env.cleanup() }
        let payload = Data((0..<(80 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        let src = env.scratch.appendingPathComponent("IMG_0042.jpg")
        try? payload.write(to: src)

        let wire = Wire()
        let sender = FileTransferService(destinationDir: env.dest, tempDir: env.scratch, maxBytes: .max)
        // The receiver stands in for OnboardingModel's `fileTransfers`, armed because `photos` is live.
        let receiver = FileTransferService(destinationDir: env.dest, tempDir: env.scratch, maxBytes: .max)
        let toReceiver = Relay(); toReceiver.peer = receiver
        let toSender = Relay(); toSender.peer = sender
        env.retain(toReceiver, toSender)
        sender.attach(sender: toReceiver)
        receiver.attach(sender: toSender)
        sender.setEnabled(true)
        receiver.setEnabled(true)   // ← photos-implied receive gate (files OR photos)
        receiver.setProgressHandler { p in if p.isTerminal { wire.receiverResult.set(p.phase) } }
        sender.setProgressHandler { p in if p.isTerminal { wire.senderResult.set(p.phase) } }

        sender.send(url: src)
        _ = await waitTerminal(wire.receiverResult)
        check("download.offer-routed-completed", wire.receiverResult.get() == .completed)
        let dest = env.dest.appendingPathComponent("IMG_0042.jpg")
        check("download.file-saved", FileManager.default.fileExists(atPath: dest.path))
        check("download.bytes-match", (try? Data(contentsOf: dest)) == payload)
    }

    // MARK: - C2) Photos-only correlation gate (SHOULD-FIX S2)

    /// Under a photos-only session (files OFF, photos live) the file receiver must accept the answering
    /// `FileOffer` of a photo download but decline any UNSOLICITED offer — closing the arbitrary-save
    /// hole the `files || photos` receive gate would otherwise open. Verifies:
    ///   • unsolicited offer (no pending download) ⇒ declined with a `FileCancel`, nothing saved;
    ///   • offer after a `PhotoDownloadRequest` (one pending) ⇒ accepted, file saved;
    ///   • `PhotoGalleryModel.download` fires the `onDownloadRequested` hook that arms the gate.
    @MainActor private static func photosOnlyCorrelation() async {
        guard let env = makeTransferEnv() else { return check("photos-only.setup", false) }
        defer { env.cleanup() }
        let payload = Data((0..<(72 * 1024)).map { UInt8(truncatingIfNeeded: $0 &* 23 &+ 5) })

        // A) Unsolicited offer under photos-only ⇒ declined (FileCancel), nothing saved.
        let unsolicited = env.scratch.appendingPathComponent("UNSOLICITED.jpg")
        try? payload.write(to: unsolicited)
        let wireA = Wire()
        let senderA = FileTransferService(destinationDir: env.dest, tempDir: env.scratch, maxBytes: .max)
        let receiverA = FileTransferService(destinationDir: env.dest, tempDir: env.scratch, maxBytes: .max)
        let toReceiverA = Relay(); toReceiverA.peer = receiverA
        let toSenderA = Relay(); toSenderA.peer = senderA
        let sawCancelA = Box<Bool>()
        toSenderA.onFrame = { e in if case .fileCancel = e.body { sawCancelA.set(true) } }
        env.retain(toReceiverA, toSenderA)
        senderA.attach(sender: toReceiverA)
        receiverA.attach(sender: toSenderA)
        senderA.setEnabled(true)                                            // sender: files on so it can push
        receiverA.setReceivePolicy(filesEnabled: false, photosOnly: true)   // receiver: photos-only, NO pending
        senderA.setProgressHandler { p in if p.isTerminal { wireA.senderResult.set(p.phase) } }
        receiverA.setProgressHandler { p in if p.isTerminal { wireA.receiverResult.set(p.phase) } }

        senderA.send(url: unsolicited)
        _ = await waitTerminal(wireA.senderResult)
        check("photos-only.unsolicited-declined", wireA.senderResult.get() == .cancelled)
        check("photos-only.unsolicited-filecancel", sawCancelA.get() == true)
        check("photos-only.unsolicited-nothing-saved",
              !FileManager.default.fileExists(atPath: env.dest.appendingPathComponent("UNSOLICITED.jpg").path))

        // B) Offer AFTER a pending PhotoDownloadRequest ⇒ accepted, saved.
        let solicited = env.scratch.appendingPathComponent("IMG_7777.jpg")
        try? payload.write(to: solicited)
        let wireB = Wire()
        let senderB = FileTransferService(destinationDir: env.dest, tempDir: env.scratch, maxBytes: .max)
        let receiverB = FileTransferService(destinationDir: env.dest, tempDir: env.scratch, maxBytes: .max)
        let toReceiverB = Relay(); toReceiverB.peer = receiverB
        let toSenderB = Relay(); toSenderB.peer = senderB
        env.retain(toReceiverB, toSenderB)
        senderB.attach(sender: toReceiverB)
        receiverB.attach(sender: toSenderB)
        senderB.setEnabled(true)
        receiverB.setReceivePolicy(filesEnabled: false, photosOnly: true)
        receiverB.notePhotoDownloadRequested()   // an outstanding PhotoDownloadRequest this session issued
        senderB.setProgressHandler { p in if p.isTerminal { wireB.senderResult.set(p.phase) } }
        receiverB.setProgressHandler { p in if p.isTerminal { wireB.receiverResult.set(p.phase) } }

        senderB.send(url: solicited)
        _ = await waitTerminal(wireB.receiverResult)
        check("photos-only.pending-accepted", wireB.receiverResult.get() == .completed)
        let dest = env.dest.appendingPathComponent("IMG_7777.jpg")
        check("photos-only.pending-file-saved", FileManager.default.fileExists(atPath: dest.path))
        check("photos-only.pending-bytes-match", (try? Data(contentsOf: dest)) == payload)

        // C) The gallery download hook arms the gate (the wiring OnboardingModel relies on).
        let notified = Box<Bool>()
        let fake = FakeRequester()   // strongly held: PhotoGalleryModel.requester is weak
        let gallery = PhotoGalleryModel()
        gallery.onDownloadRequested = { notified.set(true) }
        gallery.attach(requester: fake)
        gallery.setEnabled(true)
        gallery.applyListing(listing(ids: ["p0"], next: ""))
        gallery.download(id: "p0")
        check("photos-only.download-arms-gate", notified.get() == true)
    }

    // MARK: - D) Gated OFF: inert + state cleared

    @MainActor private static func gatedOff() {
        let fake = FakeRequester()
        let gallery = PhotoGalleryModel()
        gallery.attach(requester: fake)
        gallery.setEnabled(true)
        gallery.applyListing(listing(ids: ["x", "y"], next: "c"))
        check("gated.populated-when-on", gallery.items.count == 2)

        gallery.setEnabled(false)
        check("gated.cleared-on-disable", gallery.items.isEmpty && gallery.thumbnails.isEmpty)

        // Inert while off: no request of any kind escapes.
        gallery.requestFirstPage()
        gallery.noteVisible("x"); gallery.flushPendingThumbnails()
        gallery.download(id: "x")
        check("gated.no-requests",
              fake.libraryRequests.isEmpty && fake.thumbnailRequests.isEmpty && fake.downloadRequests.isEmpty)

        // SF-3: a late listing/thumbnail frame (queued before the toggle, applied after) must NOT
        // re-materialize the in-memory library/thumbnail cache while `photos` is off.
        gallery.applyListing(listing(ids: ["late-x", "late-y"], next: "z"))
        gallery.applyThumbnail(thumbnail(id: "late-x", jpeg: makeJPEG()))
        check("gated.late-frames-ignored", gallery.items.isEmpty && gallery.thumbnails.isEmpty)
    }

    // MARK: - E) LiveSession routes inbound PhotoListing / PhotoThumbnail to its callbacks

    @MainActor private static func liveRouting() async {
        var listingEnv = CompoteEnvelope(); listingEnv.photoListing = listing(ids: ["r0", "r1"], next: "")
        var thumbEnv = CompoteEnvelope(); thumbEnv.photoThumbnail = thumbnail(id: "r0", jpeg: makeJPEG())
        let transport = QueueFrameTransport(frames: [listingEnv, thumbEnv])

        let gotListing = Box<Int>()
        let gotThumb = Box<String>()
        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil),
            sendHeartbeat: false,
            onBattery: { _ in },
            onPhotoListing: { l in gotListing.set(l.items.count) },
            onPhotoThumbnail: { t in gotThumb.set(t.id) },
            onDrop: {})

        let routedListing = await waitFor { gotListing.get() == 2 }
        let routedThumb = await waitFor { gotThumb.get() == "r0" }
        check("route.photo-listing", routedListing)
        check("route.photo-thumbnail", routedThumb)
        session.end()
    }

    // MARK: - Fixtures

    private static func listing(ids: [String], next: String) -> CompotePhotoListing {
        var l = CompotePhotoListing()
        l.items = ids.enumerated().map { idx, id in
            var p = CompotePhotoItem()
            p.id = id; p.name = "IMG_\(idx).jpg"; p.takenAtMs = Int64(1_700_000_000_000 - idx)
            p.size = 2_000_000; p.mime = "image/jpeg"; p.width = 4032; p.height = 3024
            return p
        }
        l.nextCursor = next
        return l
    }

    private static func thumbnail(id: String, jpeg: Data) -> CompotePhotoThumbnail {
        var t = CompotePhotoThumbnail(); t.id = id; t.jpeg = jpeg; t.width = 200; t.height = 200
        return t
    }

    private static func makeJPEG() -> Data {
        let size = NSSize(width: 120, height: 120)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.systemTeal.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [:]) else { return Data() }
        return jpeg
    }

    /// A REAL, tiny JPEG at the given pixel dimensions — used to synthesize an over-dimension
    /// "decompression bomb" (huge declared width, trivial byte count) and a normal large image, so the
    /// dimension gate is exercised without allocating anything large.
    private static func makeWideJPEG(width: Int, height: Int) -> Data {
        // Solid fill ⇒ a tiny, deterministic JPEG regardless of the (possibly huge) declared dimensions.
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [:]) else { return Data() }
        return jpeg
    }

    // MARK: - Fakes / harness

    private final class FakeRequester: PhotoRequesting, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var libraryRequests: [CompotePhotoLibraryRequest] = []
        private(set) var thumbnailRequests: [[String]] = []
        private(set) var downloadRequests: [String] = []
        func sendPhotoRequest(_ env: CompoteEnvelope) {
            lock.lock(); defer { lock.unlock() }
            switch env.body {
            case .photoLibraryRequest(let r): libraryRequests.append(r)
            case .photoThumbnailRequest(let r): thumbnailRequests.append(r.ids)
            case .photoDownloadRequest(let r): downloadRequests.append(r.id)
            default: break
            }
        }
    }

    private final class Relay: FileFrameSending, @unchecked Sendable {
        weak var peer: FileTransferService?
        var onFrame: ((CompoteEnvelope) -> Void)?
        func sendFileFrame(_ env: CompoteEnvelope) throws { onFrame?(env); peer?.handleInboundFrame(env) }
    }

    private final class Wire: @unchecked Sendable {
        let senderResult = Box<FileTransferProgress.Phase>()
        let receiverResult = Box<FileTransferProgress.Phase>()
    }

    private final class TransferEnv {
        let root: URL
        var scratch: URL { root.appendingPathComponent("scratch") }
        var dest: URL { root.appendingPathComponent("dest") }
        private var relays: [AnyObject] = []
        init?() {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("compote-photos-selftest-\(UUID().uuidString)")
            do {
                try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            } catch { return nil }
        }
        func retain(_ objects: AnyObject...) { relays.append(contentsOf: objects) }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
    }

    @MainActor private static func makeTransferEnv() -> TransferEnv? { TransferEnv() }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock(); private var value: T?
        func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
        func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
    }

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_PHOTOS_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
    }

    @MainActor private static func waitTerminal(_ box: Box<FileTransferProgress.Phase>) async -> Bool {
        for _ in 0..<300 { if box.get() != nil { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return false
    }

    @MainActor private static func waitFor(_ predicate: @escaping () -> Bool) async -> Bool {
        for _ in 0..<200 { if predicate() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
        return false
    }
}

/// In-memory `FrameTransport` for the self-test: returns preloaded frames in order, then blocks until
/// `close()` (so the session stays live for the routing assertions rather than tearing down on EOF).
private final class QueueFrameTransport: FrameTransport, @unchecked Sendable {
    private let cond = NSCondition()
    private var frames: [CompoteEnvelope]
    private var closed = false
    init(frames: [CompoteEnvelope]) { self.frames = frames }
    func writeFrame(_ env: CompoteEnvelope) throws {}
    func readFrame() throws -> CompoteEnvelope? {
        cond.lock(); defer { cond.unlock() }
        while frames.isEmpty { if closed { return nil }; cond.wait() }
        return frames.removeFirst()
    }
    func close() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }
}
#endif
