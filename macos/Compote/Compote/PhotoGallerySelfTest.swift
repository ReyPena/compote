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
        gatedOff()
        await liveRouting()
        NSLog("COMPOTE_PHOTOS_SELFTEST=DONE")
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

        // A real JPEG decodes into the cell cache.
        let jpeg = makeJPEG()
        check("thumb.jpeg-nonempty", !jpeg.isEmpty)
        gallery.applyThumbnail(thumbnail(id: "a", jpeg: jpeg))
        check("thumb.decoded", gallery.thumbnails["a"] != nil)

        // An already-cached / already-requested id is never re-requested.
        gallery.noteVisible("a"); gallery.noteVisible("b")
        gallery.flushPendingThumbnails()
        check("thumb.no-rerequest", fake.thumbnailRequests.count == 1)

        // Over-budget payload is dropped (frame-size safety), not cached.
        var big = CompotePhotoThumbnail(); big.id = "c"
        big.jpeg = Data(count: PhotoGalleryModel.maxThumbnailBytes + 1)
        gallery.applyThumbnail(big)
        check("thumb.over-budget-dropped", gallery.thumbnails["c"] == nil)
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
        func sendFileFrame(_ env: CompoteEnvelope) throws { peer?.handleInboundFrame(env) }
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
