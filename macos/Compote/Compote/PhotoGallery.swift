import Foundation
import AppKit
import Observation
import CompoteProtocol

/// The outbound seam photos-plugin request frames are written over — implemented by `LiveSession`
/// (which serializes them with heartbeat pings etc. on the shared transport). Injected as a fake in
/// the self-test. Fire-and-forget (advisory): a write failure is surfaced as a session drop by the
/// heartbeat / read loop, never thrown back into the UI.
protocol PhotoRequesting: AnyObject {
    /// Serialized write of one photos request (`PhotoLibraryRequest` / `PhotoThumbnailRequest` /
    /// `PhotoDownloadRequest`). A no-op once the session has ended.
    func sendPhotoRequest(_ env: CompoteEnvelope)
}

/// One photo/video row in the gallery grid — a UI projection of a wire `PhotoItem` (PROTOCOL.md §8.8).
/// `id` is an opaque phone-local handle used to request the thumbnail and the original; it is NEVER a
/// filesystem path and is never logged. Held in MEMORY ONLY (the listing is sensitive and is never
/// persisted to disk).
struct PhotoGridItem: Identifiable, Equatable, Sendable {
    /// Opaque phone-local id (e.g. a MediaStore id) — the thumbnail + download key.
    let id: String
    /// Advisory display name (the download receiver still sanitizes to a basename).
    let name: String
    /// Capture time, epoch millis (the newest-first sort key).
    let takenAtMs: Int64
    /// Original size in bytes.
    let size: Int64
    /// MIME type (advisory), e.g. "image/jpeg" / "video/mp4".
    let mime: String
    let width: Int32
    let height: Int32
    /// True iff a video (drives the play badge + duration).
    let isVideo: Bool
    /// Video duration in millis (0 for stills).
    let durationMs: Int64

    init(_ p: CompotePhotoItem) {
        id = p.id
        name = p.name
        takenAtMs = p.takenAtMs
        size = p.size
        mime = p.mime
        width = p.width
        height = p.height
        isVideo = p.isVideo
        durationMs = p.durationMs
    }

    #if DEBUG
    /// Direct initializer for demo/self-test fixtures (no wire round-trip needed).
    init(id: String, name: String = "", takenAtMs: Int64 = 0, size: Int64 = 0, mime: String = "",
         width: Int32 = 0, height: Int32 = 0, isVideo: Bool = false, durationMs: Int64 = 0) {
        self.id = id; self.name = name; self.takenAtMs = takenAtMs; self.size = size; self.mime = mime
        self.width = width; self.height = height; self.isVideo = isVideo; self.durationMs = durationMs
    }
    #endif

    /// Capture date, or nil when the phone didn't report a timestamp.
    var takenDate: Date? { takenAtMs > 0 ? Date(timeIntervalSince1970: Double(takenAtMs) / 1000) : nil }

    /// Stable per-day grouping key for the date section headers — start-of-day epoch seconds, or a
    /// sentinel for undated items (they bucket together under "Date unknown"). Uses the current calendar.
    var dayKey: Int64 { PhotoDay.key(forMs: takenAtMs) }

    /// `m:ss` (or `h:mm:ss`) duration label for a video cell, or nil for a still.
    var durationLabel: String? {
        guard isVideo, durationMs > 0 else { return isVideo ? "" : nil }
        let total = Int(durationMs / 1000)
        let s = total % 60, m = (total / 60) % 60, h = total / 3600
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

/// A rendered date section for the gallery grid (a day header + its photos, newest-first). Purely a
/// projection of the loaded `items` — never persisted.
struct PhotoDaySection: Identifiable, Equatable, Sendable {
    var id: Int64 { key }
    /// Start-of-day epoch seconds, or `PhotoDay.undatedKey` for the undated bucket.
    let key: Int64
    /// The human header ("Today" / "Yesterday" / "July 12" / "July 12, 2025" / "Date unknown").
    let label: String
    let items: [PhotoGridItem]
}

/// Calendar helpers for the Photos date section headers (P2 item 10) — pure + `nonisolated` so the
/// self-test can assert the day-key grouping and the header labels without SwiftUI.
enum PhotoDay {
    /// Sentinel key for items the phone gave no timestamp for (they group last, under "Date unknown").
    static let undatedKey: Int64 = .min

    /// The start-of-day grouping key for a capture time in millis (or the sentinel when unset).
    static func key(forMs ms: Int64) -> Int64 {
        guard ms > 0 else { return undatedKey }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let start = Calendar.current.startOfDay(for: date)
        return Int64(start.timeIntervalSince1970)
    }

    /// The header label for a grouping key: "Today" / "Yesterday" / "MMMM d" (this year) / "MMMM d, yyyy".
    static func label(forKey key: Int64, now: Date = Date()) -> String {
        guard key != undatedKey else { return "Date unknown" }
        let date = Date(timeIntervalSince1970: Double(key))
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate(cal.isDate(date, equalTo: now, toGranularity: .year)
                                             ? "MMMMd" : "MMMMd yyyy")
        return f.string(from: date)
    }
}

/// The Mac gallery browser's in-memory grid model (PROTOCOL.md §8.8), gated by the live `photos`
/// capability. Owned by `OnboardingModel` (like `FileTransferService` / `ClipboardSync`):
/// `attach`/`detach` bind it to the live session's outbound seam, `setEnabled` follows the phone's
/// `photos` capability, inbound `PhotoListing`/`PhotoThumbnail` frames are fed via `applyListing` /
/// `applyThumbnail`, and the view drives browsing (`requestFirstPage`, `noteVisible`,
/// `requestNextPageIfNeeded`, `download`).
///
/// PRIVACY: the listing and thumbnails live ONLY here, in memory — never written to disk, never
/// logged. Everything is cleared the instant the capability turns off / the session detaches, and on
/// a fresh browse. `@MainActor @Observable`: the grid is UI-facing state; inbound frames are hopped to
/// the main actor at the `LiveSession` call site before they reach `applyListing`/`applyThumbnail`.
@MainActor
@Observable
final class PhotoGalleryModel {
    /// Page size asked for per `PhotoLibraryRequest` (the phone clamps as it sees fit).
    static let pageLimit: Int32 = 60
    /// Prefetch the next page once a cell within this many of the end scrolls into view.
    static let prefetchThreshold = 12
    /// Reject an over-budget thumbnail payload (protocol budget ~32 KB; a little slack to be safe).
    static let maxThumbnailBytes = 64 * 1024
    /// Coalesce a burst of cell `onAppear`s into one batched `PhotoThumbnailRequest`.
    static let thumbnailDebounce: Duration = .milliseconds(80)

    /// The library page(s) loaded so far, newest-first. In memory only.
    private(set) var items: [PhotoGridItem] = []
    /// Decoded thumbnails keyed by item id — the in-memory-only cell cache (NEVER persisted).
    private(set) var thumbnails: [String: NSImage] = [:]
    /// True while a page request is in flight (drives the grid's loading footer).
    private(set) var isLoadingPage = false
    /// Whether the phone currently shares photos — the gallery is inert (no requests, no state) off.
    private(set) var enabled = false

    /// The loaded `items` grouped into date sections (newest-first, order-preserving), for the grid's
    /// day headers (P2 item 10). Computed so the self-test can assert the grouping directly.
    var sections: [PhotoDaySection] {
        var order: [Int64] = []
        var buckets: [Int64: [PhotoGridItem]] = [:]
        for item in items {
            let key = item.dayKey
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(item)
        }
        return order.map { PhotoDaySection(key: $0, label: PhotoDay.label(forKey: $0), items: buckets[$0] ?? []) }
    }

    /// Opaque continuation for the next page; empty ⇒ no more pages.
    private var nextCursor = ""
    /// Whether more pages remain (drives infinite scroll).
    private var hasMore = false
    /// Fast membership set for de-duping appended pages.
    private var itemIDs: Set<String> = []
    /// Ids we've already asked for a thumbnail of (never re-request).
    private var requestedThumbnailIDs: Set<String> = []
    /// Ids queued for the next batched thumbnail request (coalesced from `onAppear`).
    private var pendingThumbnailIDs: Set<String> = []
    private var flushTask: Task<Void, Never>?

    /// The live outbound seam while attached; weak — `LiveSession` owns its own lifetime.
    private weak var requester: PhotoRequesting?

    /// Notified each time a `PhotoDownloadRequest` is actually emitted, so the owner can arm the file
    /// receiver's correlation gate (a photos-only session accepts the answering `FileOffer` only if a
    /// download is outstanding). Set once by `OnboardingModel`. `@ObservationIgnored` — not UI state.
    @ObservationIgnored var onDownloadRequested: (() -> Void)?

    init() {}

    // MARK: - Session binding (mirrors FileTransferService.attach/detach)

    /// Binds to a live session's outbound seam. Idempotent.
    func attach(requester: PhotoRequesting) { self.requester = requester }

    /// Unbinds from the (dying) session and drops all in-memory state (privacy).
    func detach() { requester = nil; clearAll() }

    /// Follows the phone's live `photos` capability. Turning it off clears the listing + thumbnails at
    /// once (privacy — nothing sensitive lingers for a disabled capability).
    func setEnabled(_ on: Bool) {
        enabled = on
        if !on { clearAll() }
    }

    // MARK: - Browse (Mac → phone)

    /// Opens / refreshes the gallery: discard any prior state and request the first page, newest-first.
    /// A no-op unless the `photos` capability is live and a session is attached.
    func requestFirstPage() {
        guard enabled, let requester else { return }
        clearAll()
        isLoadingPage = true
        var req = CompotePhotoLibraryRequest()
        req.limit = Self.pageLimit
        req.cursor = ""
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        env.photoLibraryRequest = req
        requester.sendPhotoRequest(env)
    }

    /// Infinite scroll: when a near-the-end cell appears and more pages remain, request the next one
    /// with the current `next_cursor`. Idempotent while a page is already in flight.
    func requestNextPageIfNeeded(reaching item: PhotoGridItem) {
        guard enabled, let requester, hasMore, !isLoadingPage else { return }
        guard let idx = items.firstIndex(of: item), idx >= items.count - Self.prefetchThreshold else { return }
        isLoadingPage = true
        var req = CompotePhotoLibraryRequest()
        req.limit = Self.pageLimit
        req.cursor = nextCursor
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        env.photoLibraryRequest = req
        requester.sendPhotoRequest(env)
    }

    /// A grid cell scrolled into view: queue a thumbnail request for it (visible-only), coalescing a
    /// burst of appearances into one batched `PhotoThumbnailRequest`. Skips ids already cached or
    /// already requested. A no-op when disabled / detached.
    func noteVisible(_ id: String) {
        guard enabled, requester != nil else { return }
        guard thumbnails[id] == nil,
              !requestedThumbnailIDs.contains(id),
              !pendingThumbnailIDs.contains(id) else { return }
        pendingThumbnailIDs.insert(id)
        scheduleThumbnailFlush()
    }

    /// Taps an item → request the full-resolution original. The phone answers with a `FileOffer` that
    /// rides the EXISTING file-transfer receiver (§8.7) → saved to ~/Downloads with the shared
    /// progress/cancel UI. No photos-specific receive body exists. A no-op when disabled / detached.
    func download(id: String) {
        guard enabled, let requester else { return }
        var req = CompotePhotoDownloadRequest()
        req.id = id
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        env.photoDownloadRequest = req
        requester.sendPhotoRequest(env)
        // Arm the file receiver so the answering FileOffer is accepted even under a photos-only session.
        onDownloadRequested?()
    }

    // MARK: - Inbound (phone → Mac; hopped to the main actor by LiveSession)

    /// One page of library metadata: append (de-duped) newest-first and advance the cursor. Photo
    /// names/ids are never logged.
    func applyListing(_ listing: CompotePhotoListing) {
        // Re-gate late frames: a listing in flight when `photos` dropped (after `clearAll`) must NOT
        // re-materialize the in-memory library — drop it so nothing sensitive lingers while disabled.
        guard enabled else { return }
        isLoadingPage = false
        for wire in listing.items where !itemIDs.contains(wire.id) {
            items.append(PhotoGridItem(wire))
            itemIDs.insert(wire.id)
        }
        nextCursor = listing.nextCursor
        hasMore = !listing.nextCursor.isEmpty
    }

    /// One downscaled JPEG for a requested cell: decode into the in-memory-only cache (NEVER persisted
    /// to disk). Enforces the thumbnail size budget and drops undecodable / over-budget payloads.
    ///
    /// SECURITY (M-P1-2): the JPEG is peer-controlled. It is decoded OFF the main actor via
    /// `SafeImageDecode`, which reads the DECLARED dimensions first and rejects a decompression bomb
    /// (> `SafeImageDecode.maxSourcePixels`/side) before any bitmap is allocated, then decodes
    /// DOWNSCALED to the thumbnail budget. The compressed-byte cap below is kept as a cheap first gate.
    func applyThumbnail(_ thumb: CompotePhotoThumbnail) {
        // Re-gate late frames: a thumbnail arriving after the capability dropped must not re-cache pixels.
        guard enabled else { return }
        pendingThumbnailIDs.remove(thumb.id)
        requestedThumbnailIDs.insert(thumb.id)
        guard thumbnails[thumb.id] == nil else { return }
        guard !thumb.jpeg.isEmpty, thumb.jpeg.count <= Self.maxThumbnailBytes else { return }
        let id = thumb.id
        let jpeg = thumb.jpeg
        let maxPixel = SafeImageDecode.thumbnailMaxPixel
        // Decode off the main actor; the bounded thumbnail hops back to store the result.
        Task.detached(priority: .utility) { [weak self] in
            guard let image = SafeImageDecode.downscaledImage(from: jpeg, maxPixel: maxPixel) else { return }
            await self?.storeThumbnail(id: id, image: image)
        }
    }

    /// Stores a decoded (already-downscaled, off-main) thumbnail. Re-gates on `enabled` so a decode that
    /// finished after the capability dropped never re-caches pixels; keyed by id so out-of-order
    /// completions are harmless.
    private func storeThumbnail(id: String, image: NSImage) {
        guard enabled, thumbnails[id] == nil else { return }
        thumbnails[id] = image
    }

    // MARK: - internals

    private func scheduleThumbnailFlush() {
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.thumbnailDebounce)
            guard let self, !Task.isCancelled else { return }
            self.flushPendingThumbnails()
        }
    }

    /// Emits one batched `PhotoThumbnailRequest` for the queued visible ids and marks them requested.
    /// Exposed (internal) so the self-test can drive it deterministically.
    func flushPendingThumbnails() {
        guard enabled, let requester, !pendingThumbnailIDs.isEmpty else { return }
        let ids = Array(pendingThumbnailIDs)
        requestedThumbnailIDs.formUnion(pendingThumbnailIDs)
        pendingThumbnailIDs.removeAll()
        var req = CompotePhotoThumbnailRequest()
        req.ids = ids
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        env.photoThumbnailRequest = req
        requester.sendPhotoRequest(env)
    }

    private func clearAll() {
        flushTask?.cancel(); flushTask = nil
        items = []
        thumbnails = [:]
        itemIDs = []
        requestedThumbnailIDs = []
        pendingThumbnailIDs = []
        nextCursor = ""
        hasMore = false
        isLoadingPage = false
    }

    #if DEBUG
    /// Populates a representative gallery (stills + a video, with decoded thumbnails) for snapshots /
    /// self-tests — no live phone required. Thumbnails are synthesized in-memory (the real decode path
    /// runs via `applyThumbnail`). `enabled` is left true so the grid renders.
    func setDemo() {
        enabled = true
        clearAll()
        enabled = true
        let palette: [NSColor] = [
            .systemTeal, .systemIndigo, .systemPink, .systemOrange, .systemGreen, .systemPurple,
            .systemBlue, .systemRed, .systemYellow, .systemBrown, .systemMint, .systemCyan,
            .systemGray, .systemTeal, .systemIndigo, .systemPink,
        ]
        // Space captures ~5h apart back from now, so the grid spans a few days and the date section
        // headers read "Today" / "Yesterday" / an older date in snapshots + the live app.
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        for i in 0..<palette.count {
            let isVideo = (i == 2 || i == 9)
            let item = PhotoGridItem(
                id: "demo-\(i)",
                name: isVideo ? "clip-\(i).mp4" : "IMG_\(1000 + i).jpg",
                takenAtMs: nowMs - Int64(i) * 5 * 3_600_000,
                size: Int64(2_000_000 + i * 130_000),
                mime: isVideo ? "video/mp4" : "image/jpeg",
                width: 4032, height: 3024,
                isVideo: isVideo, durationMs: isVideo ? Int64(42_000 + i * 5_000) : 0)
            items.append(item); itemIDs.insert(item.id)
            var thumb = CompotePhotoThumbnail()
            thumb.id = item.id
            thumb.jpeg = Self.demoJPEG(palette[i], seed: i)
            applyThumbnail(thumb)
        }
        hasMore = true   // show the loading footer, evidencing infinite scroll
    }

    /// A small solid/gradient JPEG so the demo exercises the real `NSImage(data:)` decode path and the
    /// payload stays well within the thumbnail budget.
    private static func demoJPEG(_ color: NSColor, seed: Int) -> Data {
        let size = NSSize(width: 200, height: 200)
        let image = NSImage(size: size)
        image.lockFocus()
        let gradient = NSGradient(starting: color.withAlphaComponent(0.95),
                                  ending: color.blended(withFraction: 0.5, of: .black) ?? color)
        gradient?.draw(in: NSRect(origin: .zero, size: size), angle: 45 + Double(seed) * 10)
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.6]) else {
            return Data()
        }
        return jpeg
    }
    #endif
}
