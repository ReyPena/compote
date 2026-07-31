#if DEBUG
import Foundation
import AppKit
import CompoteProtocol
import CompoteTransport

/// Argument-gated (`--contacts-selftest`) verification of the Contacts wiring added for the Connected
/// screen (PROTOCOL.md §8.10). No phone is scriptable here, so a fake `ContactRequesting` captures the
/// request frames the model emits, and an in-memory `FrameTransport` drives the real
/// `LiveSession.route`. Covers:
///   • list: `requestContacts` emits `ContactsRequest{cursor:"",query:""}`; a list populates the rows
///     and groups them into alphabetical sections ("#" last); nearing the end emits the next request
///     with `next_cursor`; an empty `next_cursor` stops paging;
///   • search: typing emits a debounced `ContactsRequest{query}` with a reset cursor; a filtered list
///     replaces the rows;
///   • detail: tapping emits `ContactRequest{id}`; a `ContactDetail` renders the full fields; a stale
///     detail for a since-closed contact is dropped;
///   • gated OFF: with `contacts` disabled the model is inert (no requests), its state is cleared, and
///     a late inbound list/detail (in flight when the capability dropped) is dropped rather than applied;
///   • routing: `LiveSession` routes inbound `ContactsList`/`ContactDetail` to its callbacks.
///
/// Compiled out of Release; never runs in a normal launch (mirrors `MessagesSelfTest`). NEVER logs
/// contact names, numbers, or emails.
enum ContactsSelfTest {
    nonisolated static func runIfRequested() {
        guard CommandLine.arguments.contains("--contacts-selftest") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            await perform()
            NSApp.terminate(nil)
        }
    }

    @MainActor private static func perform() async {
        listSectionsAndPaging()
        await searchDebounced()
        detailFields()
        gatedOff()
        avatarSanitization()
        await liveRouting()
        NSLog("COMPOTE_CONTACTS_SELFTEST=DONE")
    }

    // MARK: - M-P1-2) Avatar decompression-bomb guard

    /// A peer-controlled avatar is sanitized at ingestion: a decompression bomb (tiny bytes, huge
    /// declared dimensions) is rejected to empty (monogram fallback), while a normal avatar survives —
    /// downscaled and re-encoded so the view's later `NSImage(data:)` is safe.
    @MainActor private static func avatarSanitization() {
        let bomb = solidJPEG(width: SafeImageDecode.maxSourcePixels + 1000, height: 8)
        check("avatar.bomb-jpeg-small", !bomb.isEmpty && bomb.count <= ContactRow.maxAvatarBytes)
        check("avatar.bomb-rejected", ContactRow.sanitizedAvatar(bomb).isEmpty)

        let normal = solidJPEG(width: 512, height: 512)
        let safe = ContactRow.sanitizedAvatar(normal)
        check("avatar.normal-kept", !safe.isEmpty)
        // The sanitized bytes decode to a small, bounded image (largest side ≤ the avatar budget).
        if let img = NSImage(data: safe) {
            check("avatar.downscaled",
                  Int(img.size.width) <= SafeImageDecode.avatarMaxPixel
                  && Int(img.size.height) <= SafeImageDecode.avatarMaxPixel)
        } else {
            check("avatar.downscaled", false)
        }

        // The wire initializer applies the same sanitization: a bomb avatar lands as empty on the row.
        var c = CompoteContact(); c.id = "cb"; c.displayName = "Bomb"; c.avatarThumb = bomb
        check("avatar.wire-init-sanitized", ContactRow(c).avatarThumb.isEmpty)
    }

    private static func solidJPEG(width: Int, height: Int) -> Data {
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor.systemIndigo.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [:]) else { return Data() }
        return jpeg
    }

    // MARK: - A) List → sectioned model + paging

    @MainActor private static func listSectionsAndPaging() {
        let fake = FakeRequester()
        let model = ContactsModel()
        model.attach(requester: fake)
        model.setEnabled(true)

        model.requestContacts()
        check("list.first-page-request",
              fake.listRequests.count == 1
              && fake.listRequests.first?.cursor == ""
              && fake.listRequests.first?.query == "")

        // Names spanning sections + a number-only contact (→ "#").
        model.applyContactsList(list(names: ["Alex", "Amy", "Ben", "Zoe"], next: "cursor-1", startID: 0))
        model.applyContactsList(list(names: ["263-99"], next: "cursor-2", startID: 100))
        check("list.rows-populated", model.contacts.count == 5)

        let secKeys = model.sections.map(\.key)
        check("list.sections-alpha-with-hash-last", secKeys == ["A", "B", "Z", "#"])
        check("list.section-A-count", model.sections.first?.contacts.count == 2)
        check("list.hash-section-last", model.sections.last?.key == "#")

        // Nearing the end triggers the next page with the carried cursor + preserved (empty) query.
        model.requestNextIfNeeded(reaching: model.contacts.last!)
        check("list.paging-request",
              fake.listRequests.count == 2
              && fake.listRequests.last?.cursor == "cursor-2"
              && fake.listRequests.last?.query == "")

        // Empty next_cursor ⇒ no more pages.
        model.applyContactsList(list(names: ["Yara"], next: "", startID: 200))
        let before = fake.listRequests.count
        model.requestNextIfNeeded(reaching: model.contacts.last!)
        check("list.paging-stops", fake.listRequests.count == before)
    }

    // MARK: - B) Search → debounced request (cursor reset) + filtered results

    @MainActor private static func searchDebounced() async {
        let fake = FakeRequester()
        let model = ContactsModel()
        model.attach(requester: fake)
        model.setEnabled(true)
        model.applyContactsList(list(names: ["Alex", "Amy", "Ben"], next: "c", startID: 0))
        check("search.seeded", model.contacts.count == 3)

        // A burst of keystrokes coalesces into ONE debounced request.
        model.search("A")
        model.search("Al")
        model.search("Ali")
        check("search.debounced-not-yet", fake.listRequests.isEmpty)
        let fired = await waitFor { fake.listRequests.count == 1 }
        check("search.debounced-fires-once", fired && fake.listRequests.count == 1)
        check("search.query-reflected",
              fake.listRequests.first?.query == "Ali" && fake.listRequests.first?.cursor == "")
        check("search.list-cleared-on-request", model.contacts.isEmpty)

        // The filtered page replaces the rows.
        model.applyContactsList(list(names: ["Alice"], next: "", startID: 50))
        check("search.filtered-results", model.contacts.count == 1 && model.contacts.first?.title == "Alice")
    }

    // MARK: - C) Detail → ContactRequest + rendered fields; stale answer dropped

    @MainActor private static func detailFields() {
        let fake = FakeRequester()
        let model = ContactsModel()
        model.attach(requester: fake)
        model.setEnabled(true)
        model.applyContactsList(list(names: ["Alex", "Ben"], next: "", startID: 0))

        let alex = model.contacts.first { $0.title == "Alex" }!
        model.openDetail(alex)
        check("detail.request-emitted",
              fake.detailRequests.count == 1 && fake.detailRequests.first?.id == alex.id)
        check("detail.optimistic-summary", model.detail?.id == alex.id)

        model.applyContactDetail(detail(id: alex.id, name: "Alex Rivera",
                                        phones: [("mobile", "+1 555 0100"), ("work", "+1 555 0200")],
                                        emails: [("home", "alex@example.com")], org: "Northwind"))
        check("detail.fields-rendered",
              model.detail?.displayName == "Alex Rivera"
              && model.detail?.phones.count == 2
              && model.detail?.emails.count == 1
              && model.detail?.org == "Northwind")

        // A detail for a DIFFERENT (not-open) id is ignored.
        model.applyContactDetail(detail(id: "nope", name: "Ghost", phones: [], emails: [], org: ""))
        check("detail.stale-ignored", model.detail?.id == alex.id)

        // Closing forgets the detail.
        model.closeDetail()
        check("detail.closed", model.detail == nil && model.openContactID == nil)
    }

    // MARK: - D) Gated OFF: inert + state cleared

    @MainActor private static func gatedOff() {
        let fake = FakeRequester()
        let model = ContactsModel()
        model.attach(requester: fake)
        model.setEnabled(true)
        model.applyContactsList(list(names: ["Alex", "Ben"], next: "c", startID: 0))
        model.openDetail(model.contacts[0])
        check("gated.populated-when-on", model.contacts.count == 2 && model.detail != nil)

        model.setEnabled(false)
        check("gated.cleared-on-disable",
              model.contacts.isEmpty && model.detail == nil && model.openContactID == nil)

        // Inert while off: no request of any kind escapes.
        let before = (fake.listRequests.count, fake.detailRequests.count)
        model.requestContacts()
        model.search("x")
        model.openDetail(ContactRow(id: "z", displayName: "Z"))
        check("gated.no-requests",
              (fake.listRequests.count, fake.detailRequests.count) == before)

        // A late inbound list/detail (already in flight when the capability dropped) is DROPPED —
        // it must not repopulate state while disabled.
        model.applyContactsList(list(names: ["Late", "Frame"], next: "c", startID: 300))
        model.applyContactDetail(detail(id: "z", name: "Late", phones: [("mobile", "9")], emails: [], org: ""))
        check("gated.late-frames-dropped",
              model.contacts.isEmpty && model.detail == nil && model.openContactID == nil)
    }

    // MARK: - E) LiveSession routes inbound contacts frames to its callbacks

    @MainActor private static func liveRouting() async {
        var listEnv = CompoteEnvelope(); listEnv.contactsList = list(names: ["A", "B"], next: "", startID: 0)
        var detailEnv = CompoteEnvelope()
        detailEnv.contactDetail = detail(id: "c9", name: "Nine", phones: [("mobile", "9")], emails: [], org: "")
        let transport = QueueFrameTransport(frames: [listEnv, detailEnv])

        let gotList = Box<Int>()
        let gotDetail = Box<String>()
        let session = LiveSession(
            channel: LiveChannel(transport: transport, connection: nil),
            sendHeartbeat: false,
            onBattery: { _ in },
            onContactsList: { l in gotList.set(l.contacts.count) },
            onContactDetail: { d in gotDetail.set(d.contact.id) },
            onDrop: {})

        check("route.contacts-list", await waitFor { gotList.get() == 2 })
        check("route.contact-detail", await waitFor { gotDetail.get() == "c9" })
        session.end()
    }

    // MARK: - Fixtures

    private static func list(names: [String], next: String, startID: Int) -> CompoteContactsList {
        var l = CompoteContactsList()
        l.contacts = names.enumerated().map { idx, name in
            var c = CompoteContact()
            c.id = "c\(startID + idx)"; c.displayName = name
            var p = CompoteContactField(); p.label = "mobile"; p.value = "+1555\(startID + idx)"
            c.phones = [p]
            return c
        }
        l.nextCursor = next
        return l
    }

    private static func detail(id: String, name: String, phones: [(String, String)],
                               emails: [(String, String)], org: String) -> CompoteContactDetail {
        var c = CompoteContact()
        c.id = id; c.displayName = name; c.org = org
        c.phones = phones.map { var f = CompoteContactField(); f.label = $0.0; f.value = $0.1; return f }
        c.emails = emails.map { var f = CompoteContactField(); f.label = $0.0; f.value = $0.1; return f }
        var d = CompoteContactDetail(); d.contact = c
        return d
    }

    // MARK: - Fakes / harness

    private final class FakeRequester: ContactRequesting, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var listRequests: [CompoteContactsRequest] = []
        private(set) var detailRequests: [CompoteContactRequest] = []
        func sendContactRequest(_ env: CompoteEnvelope) {
            lock.lock(); defer { lock.unlock() }
            switch env.body {
            case .contactsRequest(let r): listRequests.append(r)
            case .contactRequest(let r): detailRequests.append(r)
            default: break
            }
        }
    }

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock(); private var value: T?
        func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
        func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
    }

    @MainActor private static func check(_ name: String, _ ok: Bool) {
        NSLog("COMPOTE_CONTACTS_SELFTEST %@=%@", name, ok ? "PASS" : "FAIL")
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
