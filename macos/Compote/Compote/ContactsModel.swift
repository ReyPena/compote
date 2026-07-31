import Foundation
import AppKit
import Observation
import CompoteProtocol

/// The outbound seam contacts-plugin request frames are written over — implemented by `LiveSession`
/// (which serializes them with heartbeat pings etc. on the shared transport). Injected as a fake in
/// the self-test. Fire-and-forget (advisory): a write failure is surfaced as a session drop by the
/// heartbeat / read loop, never thrown back into the UI.
protocol ContactRequesting: AnyObject {
    /// Serialized write of one contacts request (`ContactsRequest` list/search / `ContactRequest`
    /// detail). A no-op once the session has ended.
    func sendContactRequest(_ env: CompoteEnvelope)
}

/// One labeled contact field (a phone number or an email) — a UI projection of a wire `ContactField`
/// (PROTOCOL.md §8.10). Held in MEMORY ONLY; the `value` is sensitive PII and is NEVER logged.
struct ContactFieldRow: Identifiable, Equatable, Sendable {
    let id: Int
    /// Human label, e.g. "mobile" / "home" / "work" (may be empty).
    let label: String
    /// The number / email address. Sensitive PII — NEVER logged.
    let value: String

    init(id: Int, _ f: CompoteContactField) {
        self.id = id
        label = f.label
        value = f.value
    }

    #if DEBUG
    init(id: Int, label: String, value: String) {
        self.id = id; self.label = label; self.value = value
    }
    #endif
}

/// One contact row — a UI projection of a wire `Contact` (PROTOCOL.md §8.10). `id` is the opaque
/// phone-local contact id (never a filesystem path, never logged) used to request the full detail.
/// Held in MEMORY ONLY — the contact book is sensitive PII and is NEVER persisted to disk; names,
/// numbers, and emails are NEVER logged.
struct ContactRow: Identifiable, Equatable, Sendable {
    /// Reject an over-budget avatar payload (protocol budget ~16 KB; slack to be safe). Nonisolated so
    /// the (nonisolated) wire initializer can enforce it.
    static let maxAvatarBytes = 64 * 1024

    /// Opaque phone-local id — the detail-request key.
    let id: String
    /// The contact's display name (may be empty). Sensitive PII — NEVER logged.
    let displayName: String
    /// All phone numbers, labeled. Sensitive PII — NEVER logged.
    let phones: [ContactFieldRow]
    /// All email addresses, labeled. Sensitive PII — NEVER logged.
    let emails: [ContactFieldRow]
    /// Organization / company (may be empty).
    let org: String
    /// Optional downscaled avatar JPEG (≤ the size budget), held in memory only. Empty for none.
    let avatarThumb: Data

    init(_ c: CompoteContact) {
        id = c.id
        displayName = c.displayName
        phones = c.phones.enumerated().map { ContactFieldRow(id: $0.offset, $0.element) }
        emails = c.emails.enumerated().map { ContactFieldRow(id: $0.offset, $0.element) }
        org = c.org
        avatarThumb = ContactRow.sanitizedAvatar(c.avatarThumb)
    }

    /// SECURITY (M-P1-2): the avatar JPEG is peer-controlled. `ContactsView` decodes `avatarThumb`
    /// straight into `NSImage(data:)` on the main actor, so a decompression bomb (a tiny JPEG declaring
    /// huge dimensions) would beachball/OOM the UI. We sanitize at ingestion (nonisolated — off the
    /// main actor when the wire init is called off-main): reject anything over the compressed cap, read
    /// the DECLARED dimensions and reject a bomb (> `SafeImageDecode.maxSourcePixels`/side) before any
    /// bitmap alloc, then re-encode a DOWNSCALED avatar. The stored bytes are therefore always a small,
    /// bounded image, making the view's later decode safe. Undecodable/bomb payloads become `Data()`
    /// (the monogram fallback renders).
    static func sanitizedAvatar(_ data: Data) -> Data {
        guard !data.isEmpty, data.count <= ContactRow.maxAvatarBytes else { return Data() }
        return SafeImageDecode.sanitizedJPEG(from: data, maxPixel: SafeImageDecode.avatarMaxPixel) ?? Data()
    }

    #if DEBUG
    init(id: String, displayName: String, phones: [ContactFieldRow] = [], emails: [ContactFieldRow] = [],
         org: String = "", avatarThumb: Data = Data()) {
        self.id = id; self.displayName = displayName; self.phones = phones; self.emails = emails
        self.org = org; self.avatarThumb = avatarThumb
    }
    #endif

    /// The title shown for the row: the display name, else the primary number/email, else a fallback.
    var title: String {
        if !displayName.isEmpty { return displayName }
        if let p = phones.first?.value, !p.isEmpty { return p }
        if let e = emails.first?.value, !e.isEmpty { return e }
        return "Unknown"
    }

    /// The one-line subtitle for the list row: the primary phone, else the primary email, else empty.
    var primaryDetail: String {
        if let p = phones.first?.value, !p.isEmpty { return p }
        if let e = emails.first?.value, !e.isEmpty { return e }
        return ""
    }

    /// The section key: the uppercased first letter of the title, or "#" for anything non-alphabetic.
    var sectionKey: String {
        guard let first = title.trimmingCharacters(in: .whitespaces).first else { return "#" }
        let up = String(first).uppercased()
        return up.first.map { $0.isLetter } == true ? up : "#"
    }

    /// Up to two monogram initials (from the display name; a "#" for a number-only contact).
    var monogram: String {
        let words = title.split(separator: " ").prefix(2)
        let letters = words.compactMap { $0.first.flatMap { $0.isLetter ? String($0) : nil } }.joined()
        if !letters.isEmpty { return letters.uppercased() }
        return "#"
    }
}

/// A rendered alphabetical section for the sectioned list (a letter header + its contacts).
struct ContactSection: Identifiable, Equatable, Sendable {
    var id: String { key }
    let key: String
    let contacts: [ContactRow]
}

/// The Mac Contacts screen's in-memory model (PROTOCOL.md §8.10), gated by the live `contacts`
/// capability. Owned by `OnboardingModel` (like `PhotoGalleryModel` / `MessagesModel`):
/// `attach`/`detach` bind it to the live session's outbound seam, `setEnabled` follows the phone's
/// `contacts` capability, inbound `ContactsList`/`ContactDetail` frames are fed via `apply*`, and the
/// view drives browsing (`requestContacts`, paging, `search`, `openDetail`).
///
/// PRIVACY: the contact book lives ONLY here, in memory — NEVER written to disk, NEVER logged.
/// Everything is cleared the instant the capability turns off / the session detaches, and on a fresh
/// browse/search. `@MainActor @Observable`: the list is UI-facing state; inbound frames are hopped to
/// the main actor at the `LiveSession` call site before they reach the `apply*` methods.
@MainActor
@Observable
final class ContactsModel {
    /// Contacts asked for per `ContactsRequest` (the phone clamps as it sees fit).
    static let pageLimit: Int32 = 100
    /// Prefetch the next page once a row within this many of the end appears.
    static let prefetchThreshold = 15
    /// Debounce a burst of keystrokes into one search `ContactsRequest`.
    static let searchDebounce: Duration = .milliseconds(300)

    /// Contacts loaded so far (alphabetical, as the phone sends them). In memory only.
    private(set) var contacts: [ContactRow] = []
    /// True while a page request is in flight (drives the list's loading footer).
    private(set) var isLoading = false
    /// The current search query (empty ⇒ full alphabetical browse). Sensitive — NEVER logged.
    private(set) var query = ""
    /// The contact currently open in the detail pane, or nil when showing the list. In memory only.
    private(set) var detail: ContactRow?
    /// The id whose detail is being requested (so a stale `ContactDetail` for a different id is dropped).
    private(set) var openContactID: String?
    /// Whether the phone currently shares contacts — the screen is inert (no requests, no state) off.
    private(set) var enabled = false

    /// The alphabetically-sectioned projection of `contacts` ("#" last), for the list UI. Computed so
    /// the self-test can assert sectioning directly.
    var sections: [ContactSection] {
        var buckets: [String: [ContactRow]] = [:]
        for c in contacts { buckets[c.sectionKey, default: []].append(c) }
        let keys = buckets.keys.sorted { a, b in
            if a == "#" { return false }
            if b == "#" { return true }
            return a < b
        }
        return keys.map { ContactSection(key: $0, contacts: buckets[$0] ?? []) }
    }

    // MARK: internals

    private var nextCursor = ""
    private var hasMore = false
    private var contactIDs: Set<String> = []
    private var searchTask: Task<Void, Never>?

    /// The live outbound seam while attached; weak — `LiveSession` owns its own lifetime.
    private weak var requester: ContactRequesting?

    init() {}

    // MARK: - Session binding (mirrors PhotoGalleryModel.attach/detach)

    /// Binds to a live session's outbound seam. Idempotent.
    func attach(requester: ContactRequesting) { self.requester = requester }

    /// Unbinds from the (dying) session and drops all in-memory state (privacy).
    func detach() { requester = nil; clearAll() }

    /// Follows the phone's live `contacts` capability. Turning it off clears every contact at once
    /// (privacy — nothing sensitive lingers for a disabled capability).
    func setEnabled(_ on: Bool) {
        enabled = on
        if !on { clearAll() }
    }

    // MARK: - Browse + search (Mac → phone)

    /// Opens / refreshes the Contacts screen: discard any prior state and request the first page of the
    /// current query (empty ⇒ full alphabetical browse). A no-op unless enabled + attached.
    func requestContacts() {
        guard enabled, let requester else { return }
        clearList()
        isLoading = true
        requester.sendContactRequest(contactsEnvelope(cursor: "", query: query))
    }

    /// Infinite scroll: when a near-the-end row appears and more pages remain, request the next one
    /// with the current `next_cursor` (preserving the active query). Idempotent while a page is in flight.
    func requestNextIfNeeded(reaching contact: ContactRow) {
        guard enabled, let requester, hasMore, !isLoading else { return }
        guard let idx = contacts.firstIndex(of: contact),
              idx >= contacts.count - Self.prefetchThreshold else { return }
        isLoading = true
        requester.sendContactRequest(contactsEnvelope(cursor: nextCursor, query: query))
    }

    /// Types into the search box: update the query and debounce a fresh (cursor-reset) `ContactsRequest`.
    /// An empty query returns to the full alphabetical browse. The query is NEVER logged.
    func search(_ text: String) {
        query = text
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: Self.searchDebounce)
            guard let self, !Task.isCancelled else { return }
            self.requestContacts()
        }
    }

    // MARK: - Detail (Mac → phone)

    /// Taps a contact → request its full detail (all phones/emails/org). Shows the tapped summary
    /// immediately so the pane isn't blank while the `ContactDetail` is in flight. A no-op unless
    /// enabled + attached.
    func openDetail(_ contact: ContactRow) {
        guard enabled, let requester else { return }
        openContactID = contact.id
        detail = contact
        var req = CompoteContactRequest()
        req.id = contact.id
        var env = CompoteEnvelope(); env.protocolVersion = 1; env.contactRequest = req
        requester.sendContactRequest(env)
    }

    /// Back to the list: forget the open detail.
    func closeDetail() {
        openContactID = nil
        detail = nil
    }

    // MARK: - Inbound (phone → Mac; hopped to the main actor by LiveSession)

    /// One page of contacts: append (de-duped, order-preserving) and advance the cursor. Names/numbers/
    /// emails are never logged.
    func applyContactsList(_ list: CompoteContactsList) {
        // Re-gate late frames: a list already in flight when the capability dropped (after `clearAll`)
        // must NOT repopulate `contacts` — drop it so nothing sensitive lingers while disabled.
        guard enabled else { return }
        isLoading = false
        for wire in list.contacts where !wire.id.isEmpty && !contactIDs.contains(wire.id) {
            contacts.append(ContactRow(wire))
            contactIDs.insert(wire.id)
        }
        nextCursor = list.nextCursor
        hasMore = !list.nextCursor.isEmpty
    }

    /// The full detail for a requested contact: replace the open detail if it still matches the open id
    /// (a stale answer for a since-closed / re-tapped contact is dropped). Never logged.
    func applyContactDetail(_ detail: CompoteContactDetail) {
        // Re-gate late frames: a detail in flight when the capability dropped must NOT resurrect state.
        guard enabled else { return }
        guard detail.hasContact else { return }
        let row = ContactRow(detail.contact)
        guard openContactID == row.id else { return }
        self.detail = row
    }

    // MARK: - internals

    private func contactsEnvelope(cursor: String, query: String) -> CompoteEnvelope {
        var req = CompoteContactsRequest()
        req.limit = Self.pageLimit
        req.cursor = cursor
        req.query = query
        var env = CompoteEnvelope(); env.protocolVersion = 1; env.contactsRequest = req
        return env
    }

    private func clearList() {
        contacts = []
        contactIDs = []
        nextCursor = ""
        hasMore = false
        isLoading = false
    }

    private func clearAll() {
        searchTask?.cancel(); searchTask = nil
        clearList()
        query = ""
        openContactID = nil
        detail = nil
    }

    #if DEBUG
    /// Populates a representative Contacts screen (a handful of contacts across sections, one with an
    /// avatar + multiple fields opened in detail) for snapshots / self-tests — no live phone required.
    /// `enabled` is left true so the screen renders.
    func setDemo() {
        enabled = true
        clearAll()
        enabled = true
        let fixtures: [(String, [(String, String)], [(String, String)], String)] = [
            ("Alex Rivera", [("mobile", "+1 (415) 555-0142"), ("work", "+1 (415) 555-0100")],
             [("home", "alex.rivera@example.com")], "Northwind Studio"),
            ("Bianca Cho", [("mobile", "+1 (628) 555-0110")], [("work", "bcho@example.com")], ""),
            ("Carlos Mendez", [("mobile", "+1 (312) 555-0173")], [], "Mendez & Co."),
            ("Dana Whitfield", [("home", "+1 (206) 555-0188")],
             [("home", "dana.w@example.com"), ("work", "d.whitfield@work.example.com")], ""),
            ("Mom", [("mobile", "+1 (415) 555-0199")], [], ""),
            ("Priya Nair", [("mobile", "+1 (917) 555-0155")], [("home", "priya.nair@example.com")], "Aperture Labs"),
            ("Sam Torres", [("mobile", "+1 (503) 555-0120")], [], ""),
            ("263-99 (Delivery)", [("short code", "263-99")], [], ""),
        ]
        contacts = fixtures.enumerated().map { idx, f in
            ContactRow(
                id: "c\(idx)",
                displayName: f.0,
                phones: f.1.enumerated().map { ContactFieldRow(id: $0.offset, label: $0.element.0, value: $0.element.1) },
                emails: f.2.enumerated().map { ContactFieldRow(id: $0.offset, label: $0.element.0, value: $0.element.1) },
                org: f.3,
                avatarThumb: idx == 0 ? Self.demoAvatar(.systemIndigo) : Data())
        }
        contactIDs = Set(contacts.map(\.id))
        hasMore = true
        openContactID = "c0"
        detail = contacts.first
    }

    /// A small solid-gradient JPEG so the demo exercises the real avatar decode path within budget.
    private static func demoAvatar(_ color: NSColor) -> Data {
        let size = NSSize(width: 128, height: 128)
        let image = NSImage(size: size)
        image.lockFocus()
        let gradient = NSGradient(starting: color.withAlphaComponent(0.95),
                                  ending: color.blended(withFraction: 0.5, of: .black) ?? color)
        gradient?.draw(in: NSRect(origin: .zero, size: size), angle: 45)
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
