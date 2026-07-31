import XCTest
import AppKit
import CompoteProtocol
@testable import Compote

/// Ports `ContactsSelfTest`: sectioned list + paging, debounced search (cursor reset + filtered
/// replace), detail request/render + stale-answer drop, and the gated-off clear + late-frame drop.
@MainActor
final class ContactsModelTests: XCTestCase {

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

    private func list(names: [String], next: String, startID: Int) -> CompoteContactsList {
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

    private func detail(id: String, name: String, phones: [(String, String)],
                        emails: [(String, String)], org: String) -> CompoteContactDetail {
        var c = CompoteContact()
        c.id = id; c.displayName = name; c.org = org
        c.phones = phones.map { var f = CompoteContactField(); f.label = $0.0; f.value = $0.1; return f }
        c.emails = emails.map { var f = CompoteContactField(); f.label = $0.0; f.value = $0.1; return f }
        var d = CompoteContactDetail(); d.contact = c
        return d
    }

    private func makeModel(_ fake: FakeRequester) -> ContactsModel {
        let model = ContactsModel(); model.attach(requester: fake); model.setEnabled(true); return model
    }

    func testListSectionsAndPaging() {
        let fake = FakeRequester(); let model = makeModel(fake)

        model.requestContacts()
        XCTAssertEqual(fake.listRequests.count, 1)
        XCTAssertEqual(fake.listRequests.first?.cursor, "")
        XCTAssertEqual(fake.listRequests.first?.query, "")

        model.applyContactsList(list(names: ["Alex", "Amy", "Ben", "Zoe"], next: "cursor-1", startID: 0))
        model.applyContactsList(list(names: ["263-99"], next: "cursor-2", startID: 100))
        XCTAssertEqual(model.contacts.count, 5)

        XCTAssertEqual(model.sections.map(\.key), ["A", "B", "Z", "#"])
        XCTAssertEqual(model.sections.first?.contacts.count, 2)
        XCTAssertEqual(model.sections.last?.key, "#")

        model.requestNextIfNeeded(reaching: model.contacts.last!)
        XCTAssertEqual(fake.listRequests.count, 2)
        XCTAssertEqual(fake.listRequests.last?.cursor, "cursor-2")
        XCTAssertEqual(fake.listRequests.last?.query, "")

        model.applyContactsList(list(names: ["Yara"], next: "", startID: 200))
        let before = fake.listRequests.count
        model.requestNextIfNeeded(reaching: model.contacts.last!)
        XCTAssertEqual(fake.listRequests.count, before, "empty next_cursor stops paging")
    }

    func testSearchDebouncedResetsCursorAndReplacesRows() async {
        let fake = FakeRequester(); let model = makeModel(fake)
        model.applyContactsList(list(names: ["Alex", "Amy", "Ben"], next: "c", startID: 0))
        XCTAssertEqual(model.contacts.count, 3)

        model.search("A"); model.search("Al"); model.search("Ali")
        XCTAssertTrue(fake.listRequests.isEmpty, "debounced, not yet fired")
        let fired = await waitUntil { fake.listRequests.count == 1 }
        XCTAssertTrue(fired)
        XCTAssertEqual(fake.listRequests.first?.query, "Ali")
        XCTAssertEqual(fake.listRequests.first?.cursor, "")
        XCTAssertTrue(model.contacts.isEmpty, "list cleared on new query request")

        model.applyContactsList(list(names: ["Alice"], next: "", startID: 50))
        XCTAssertEqual(model.contacts.count, 1)
        XCTAssertEqual(model.contacts.first?.title, "Alice")
    }

    func testDetailRenderAndStaleDrop() {
        let fake = FakeRequester(); let model = makeModel(fake)
        model.applyContactsList(list(names: ["Alex", "Ben"], next: "", startID: 0))

        let alex = model.contacts.first { $0.title == "Alex" }!
        model.openDetail(alex)
        XCTAssertEqual(fake.detailRequests.count, 1)
        XCTAssertEqual(fake.detailRequests.first?.id, alex.id)
        XCTAssertEqual(model.detail?.id, alex.id)

        model.applyContactDetail(detail(id: alex.id, name: "Alex Rivera",
                                        phones: [("mobile", "+1 555 0100"), ("work", "+1 555 0200")],
                                        emails: [("home", "alex@example.com")], org: "Northwind"))
        XCTAssertEqual(model.detail?.displayName, "Alex Rivera")
        XCTAssertEqual(model.detail?.phones.count, 2)
        XCTAssertEqual(model.detail?.emails.count, 1)
        XCTAssertEqual(model.detail?.org, "Northwind")

        model.applyContactDetail(detail(id: "nope", name: "Ghost", phones: [], emails: [], org: ""))
        XCTAssertEqual(model.detail?.id, alex.id, "stale detail for a different id is ignored")

        model.closeDetail()
        XCTAssertNil(model.detail)
        XCTAssertNil(model.openContactID)
    }

    func testGatedOffClearsAndDropsLateFrames() {
        let fake = FakeRequester(); let model = makeModel(fake)
        model.applyContactsList(list(names: ["Alex", "Ben"], next: "c", startID: 0))
        model.openDetail(model.contacts[0])
        XCTAssertEqual(model.contacts.count, 2)
        XCTAssertNotNil(model.detail)

        model.setEnabled(false)
        XCTAssertTrue(model.contacts.isEmpty)
        XCTAssertNil(model.detail)
        XCTAssertNil(model.openContactID)

        let before = (fake.listRequests.count, fake.detailRequests.count)
        model.requestContacts()
        model.search("x")
        model.openDetail(ContactRow(id: "z", displayName: "Z"))
        XCTAssertEqual(fake.listRequests.count, before.0)
        XCTAssertEqual(fake.detailRequests.count, before.1)

        model.applyContactsList(list(names: ["Late"], next: "c", startID: 300))
        model.applyContactDetail(detail(id: "z", name: "Late", phones: [("mobile", "9")], emails: [], org: ""))
        XCTAssertTrue(model.contacts.isEmpty && model.detail == nil && model.openContactID == nil,
                      "late frames dropped while disabled")
    }

    func testSetDemoEnables() {
        let model = ContactsModel()
        XCTAssertFalse(model.enabled)
        model.setDemo()
        XCTAssertTrue(model.enabled)
    }

    // MARK: - M-P1-2) Avatar decompression-bomb guard

    /// A REAL, tiny solid-fill JPEG at the given pixel dimensions — a huge declared size with trivial
    /// bytes synthesizes a decompression bomb; a modest size stands in for a normal avatar.
    private func solidJPEG(width: Int, height: Int) -> Data {
        let image = NSImage(size: NSSize(width: width, height: height))
        image.lockFocus()
        NSColor.systemIndigo.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [:]) else { return Data() }
        return jpeg
    }

    func testAvatarDecompressionBombRejected() {
        let bomb = solidJPEG(width: SafeImageDecode.maxSourcePixels + 1000, height: 8)
        XCTAssertFalse(bomb.isEmpty)
        XCTAssertLessThanOrEqual(bomb.count, ContactRow.maxAvatarBytes,
                                 "bomb is small COMPRESSED — the byte cap alone would not catch it")
        XCTAssertTrue(ContactRow.sanitizedAvatar(bomb).isEmpty, "over-dimension avatar rejected")

        // The wire initializer applies the same sanitization.
        var c = CompoteContact(); c.id = "cb"; c.displayName = "Bomb"; c.avatarThumb = bomb
        XCTAssertTrue(ContactRow(c).avatarThumb.isEmpty)
    }

    func testNormalAvatarKeptAndDownscaled() {
        let normal = solidJPEG(width: 512, height: 512)
        let safe = ContactRow.sanitizedAvatar(normal)
        XCTAssertFalse(safe.isEmpty, "a normal avatar survives")
        let img = NSImage(data: safe)
        XCTAssertNotNil(img)
        XCTAssertLessThanOrEqual(Int(img?.size.width ?? 9999), SafeImageDecode.avatarMaxPixel)
        XCTAssertLessThanOrEqual(Int(img?.size.height ?? 9999), SafeImageDecode.avatarMaxPixel)
    }

    func testEmptyAndOversizeCompressedAvatarsDropped() {
        XCTAssertTrue(ContactRow.sanitizedAvatar(Data()).isEmpty)
        XCTAssertTrue(ContactRow.sanitizedAvatar(Data(count: ContactRow.maxAvatarBytes + 1)).isEmpty)
    }
}
