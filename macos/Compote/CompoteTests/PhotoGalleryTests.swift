import XCTest
import AppKit
import CompoteProtocol
@testable import Compote

/// Ports `PhotoGallerySelfTest` (model layer): browse + paging, batched visible-only thumbnails with
/// decode + no-re-request + over-budget drop, download request + hook, gated-off clear + late-frame
/// drop, and the date-sectioning. (The FileOffer round-trip is covered in FileTransferServiceTests.)
@MainActor
final class PhotoGalleryTests: XCTestCase {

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

    private func listing(ids: [String], next: String) -> CompotePhotoListing {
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

    private func thumbnail(id: String, jpeg: Data) -> CompotePhotoThumbnail {
        var t = CompotePhotoThumbnail(); t.id = id; t.jpeg = jpeg; t.width = 200; t.height = 200
        return t
    }

    private func makeJPEG() -> Data {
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

    /// A REAL, tiny solid-fill JPEG at the given pixel dimensions — used to synthesize both an
    /// over-dimension "decompression bomb" (huge declared size, trivial bytes) and a normal large image.
    private func solidJPEG(width: Int, height: Int) -> Data {
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [:]) else { return Data() }
        return jpeg
    }

    private func makeModel(_ fake: FakeRequester) -> PhotoGalleryModel {
        let g = PhotoGalleryModel(); g.attach(requester: fake); g.setEnabled(true); return g
    }

    func testBrowseAndPaging() {
        let fake = FakeRequester(); let gallery = makeModel(fake)

        gallery.requestFirstPage()
        XCTAssertEqual(fake.libraryRequests.count, 1)
        XCTAssertEqual(fake.libraryRequests.first?.cursor, "")

        gallery.applyListing(listing(ids: (0..<20).map { "p\($0)" }, next: "cursor-1"))
        XCTAssertEqual(gallery.items.count, 20)
        XCTAssertEqual(gallery.items.first?.id, "p0")
        XCTAssertEqual(gallery.items.last?.id, "p19")

        gallery.requestNextPageIfNeeded(reaching: gallery.items[15])
        XCTAssertEqual(fake.libraryRequests.count, 2)
        XCTAssertEqual(fake.libraryRequests.last?.cursor, "cursor-1")

        gallery.applyListing(listing(ids: (20..<30).map { "p\($0)" }, next: ""))
        XCTAssertEqual(gallery.items.count, 30)

        let before = fake.libraryRequests.count
        gallery.requestNextPageIfNeeded(reaching: gallery.items.last!)
        XCTAssertEqual(fake.libraryRequests.count, before, "empty next_cursor stops paging")
    }

    func testThumbnailsBatchedDecodedNoRerequestAndOverBudgetDrop() async {
        let fake = FakeRequester(); let gallery = makeModel(fake)
        gallery.applyListing(listing(ids: ["a", "b", "c"], next: ""))

        gallery.noteVisible("a"); gallery.noteVisible("b"); gallery.noteVisible("c")
        gallery.flushPendingThumbnails()
        XCTAssertEqual(fake.thumbnailRequests.count, 1)
        XCTAssertEqual(Set(fake.thumbnailRequests.first ?? []), ["a", "b", "c"])

        let jpeg = makeJPEG()
        XCTAssertFalse(jpeg.isEmpty)
        gallery.applyThumbnail(thumbnail(id: "a", jpeg: jpeg))
        let decodedA = await waitUntil { gallery.thumbnails["a"] != nil }
        XCTAssertTrue(decodedA, "off-main decode caches the cell")

        gallery.noteVisible("a"); gallery.noteVisible("b")
        gallery.flushPendingThumbnails()
        XCTAssertEqual(fake.thumbnailRequests.count, 1, "cached/requested ids not re-requested")

        var big = CompotePhotoThumbnail(); big.id = "c"
        big.jpeg = Data(count: PhotoGalleryModel.maxThumbnailBytes + 1)
        gallery.applyThumbnail(big)
        XCTAssertNil(gallery.thumbnails["c"], "over-budget payload dropped")
    }

    /// M-P1-2 regression: a decompression-bomb thumbnail (tiny bytes, huge DECLARED dimensions) is
    /// rejected without a full decode, while a normal large image decodes DOWNSCALED to the budget.
    func testThumbnailDecompressionBombRejectedAndNormalDownscaled() async {
        let fake = FakeRequester(); let gallery = makeModel(fake)
        gallery.applyListing(listing(ids: ["bomb", "ok"], next: ""))

        // A decompression bomb: tiny COMPRESSED bytes (fits the 64 KB thumbnail cap) but a huge DECLARED
        // width — the compressed cap alone cannot catch it; the dimension gate must.
        let bomb = solidJPEG(width: SafeImageDecode.maxSourcePixels + 1000, height: 8)
        XCTAssertFalse(bomb.isEmpty)
        XCTAssertLessThan(bomb.count, PhotoGalleryModel.maxThumbnailBytes,
                          "bomb is small COMPRESSED — the compressed cap alone would not catch it")
        gallery.applyThumbnail(thumbnail(id: "bomb", jpeg: bomb))

        let normal = makeJPEG()   // a small, in-budget image that decodes fine
        gallery.applyThumbnail(thumbnail(id: "ok", jpeg: normal))

        let decodedOK = await waitUntil { gallery.thumbnails["ok"] != nil }
        XCTAssertTrue(decodedOK, "normal image decodes")
        XCTAssertNil(gallery.thumbnails["bomb"], "over-dimension bomb rejected (never decoded/cached)")
        if let img = gallery.thumbnails["ok"] {
            XCTAssertLessThanOrEqual(Int(img.size.width), SafeImageDecode.thumbnailMaxPixel)
            XCTAssertLessThanOrEqual(Int(img.size.height), SafeImageDecode.thumbnailMaxPixel)
        }
    }

    /// The pure dimension gate: over-dimension source rejected, normal source decoded + downscaled.
    func testSafeImageDecodeDimensionGate() {
        let bomb = solidJPEG(width: SafeImageDecode.maxSourcePixels + 1, height: 4)
        XCTAssertNil(SafeImageDecode.downscaledImage(from: bomb, maxPixel: SafeImageDecode.thumbnailMaxPixel))
        XCTAssertNil(SafeImageDecode.downscaledImage(from: Data(), maxPixel: 512))
        XCTAssertNil(SafeImageDecode.downscaledImage(from: Data([0x00, 0x01, 0x02]), maxPixel: 512))

        let ok = solidJPEG(width: 800, height: 800)
        let img = SafeImageDecode.downscaledImage(from: ok, maxPixel: 96)
        XCTAssertNotNil(img)
        XCTAssertLessThanOrEqual(Int(img?.size.width ?? 9999), 96)

        // A source larger than the thumbnail budget is decoded DOWNSCALED (not rejected).
        let big = solidJPEG(width: 1024, height: 1024)
        let scaled = SafeImageDecode.downscaledImage(from: big, maxPixel: 512)
        XCTAssertNotNil(scaled)
        XCTAssertLessThanOrEqual(Int(scaled?.size.width ?? 9999), 512)
    }

    func testDownloadEmitsRequestAndArmsHook() {
        let fake = FakeRequester(); let gallery = makeModel(fake)
        var armed = false
        gallery.onDownloadRequested = { armed = true }
        gallery.applyListing(listing(ids: ["photo-42"], next: ""))

        gallery.download(id: "photo-42")
        XCTAssertEqual(fake.downloadRequests, ["photo-42"])
        XCTAssertTrue(armed, "download arms the correlation gate hook")
    }

    func testGatedOffClearsAndIgnoresLateFrames() {
        let fake = FakeRequester(); let gallery = makeModel(fake)
        gallery.applyListing(listing(ids: ["x", "y"], next: "c"))
        XCTAssertEqual(gallery.items.count, 2)

        gallery.setEnabled(false)
        XCTAssertTrue(gallery.items.isEmpty && gallery.thumbnails.isEmpty)

        gallery.requestFirstPage()
        gallery.noteVisible("x"); gallery.flushPendingThumbnails()
        gallery.download(id: "x")
        XCTAssertTrue(fake.libraryRequests.isEmpty && fake.thumbnailRequests.isEmpty && fake.downloadRequests.isEmpty)

        gallery.applyListing(listing(ids: ["late-x"], next: "z"))
        gallery.applyThumbnail(thumbnail(id: "late-x", jpeg: makeJPEG()))
        XCTAssertTrue(gallery.items.isEmpty && gallery.thumbnails.isEmpty, "late frames ignored")
    }

    func testDateSectioningGroupsByDay() {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let yesterday = cal.date(byAdding: .day, value: -1, to: today)!
        func ms(_ d: Date) -> Int64 { Int64(d.timeIntervalSince1970 * 1000) }

        XCTAssertEqual(PhotoDay.key(forMs: ms(today.addingTimeInterval(3600))),
                       PhotoDay.key(forMs: ms(today.addingTimeInterval(7200))))
        XCTAssertNotEqual(PhotoDay.key(forMs: ms(today)), PhotoDay.key(forMs: ms(yesterday)))
        XCTAssertEqual(PhotoDay.key(forMs: 0), PhotoDay.undatedKey)
        XCTAssertEqual(PhotoDay.label(forKey: PhotoDay.key(forMs: ms(today))), "Today")
        XCTAssertEqual(PhotoDay.label(forKey: PhotoDay.key(forMs: ms(yesterday))), "Yesterday")
        XCTAssertEqual(PhotoDay.label(forKey: PhotoDay.undatedKey), "Date unknown")

        let gallery = PhotoGalleryModel(); gallery.setEnabled(true)
        var l = CompotePhotoListing()
        func item(_ id: String, _ d: Date) -> CompotePhotoItem {
            var p = CompotePhotoItem(); p.id = id; p.name = "\(id).jpg"; p.takenAtMs = ms(d)
            p.size = 1_000_000; p.mime = "image/jpeg"; p.width = 4032; p.height = 3024; return p
        }
        l.items = [item("t1", today.addingTimeInterval(3600)),
                   item("t2", today.addingTimeInterval(1800)),
                   item("y1", yesterday.addingTimeInterval(3600))]
        l.nextCursor = ""
        gallery.applyListing(l)
        XCTAssertEqual(gallery.sections.count, 2)
        XCTAssertEqual(gallery.sections.first?.label, "Today")
        XCTAssertEqual(gallery.sections.first?.items.count, 2)
        XCTAssertEqual(gallery.sections.last?.items.count, 1)
        XCTAssertTrue(gallery.items.allSatisfy { !$0.id.isEmpty })
    }

    func testSetDemoPopulatesContent() {
        let gallery = PhotoGalleryModel()
        XCTAssertFalse(gallery.enabled)
        gallery.setDemo()
        XCTAssertTrue(gallery.enabled)
        XCTAssertFalse(gallery.items.isEmpty)
    }
}
