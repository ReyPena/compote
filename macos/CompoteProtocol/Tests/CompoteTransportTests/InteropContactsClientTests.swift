import XCTest
import Foundation
import Network
import Crypto
import ImageIO
import CoreGraphics
import CompoteProtocol
@testable import CompoteTransport

/// Cross-language interop rig, Phase G (`tools/interop/run-interop.sh`): the Swift side plays the
/// mutual-TLS **client** (the Mac) against the real JVM `:core:transport` contacts **server**
/// (`InteropContactsServerTest.kt`, the phone). Proves the contacts browse/search/detail flow
/// (PROTOCOL.md §8.10, ContactsRequest…ContactDetail) interoperates over the encrypted TLS session,
/// all on ONE connection:
///
///   G1 list   — send ContactsRequest{cursor:"",query:""}; receive a ContactsList and assert the
///               known fixed set arrives alphabetical by display_name with a non-empty next_cursor,
///               and byte-exact fields (display_name, >=1 phone ContactField label+value, org).
///   G2 search — send ContactsRequest{query:"clark"}; receive a filtered ContactsList and assert ONLY
///               matching contacts are returned (every returned display_name contains the query).
///   G3 detail — send ContactRequest{id}; receive a ContactDetail and assert all phones/emails/org
///               plus a small avatar_thumb JPEG that DECODES (ImageIO) and is within the <= 16 KiB budget.
///
/// Gated on `COMPOTE_INTEROP_DIR` (via `XCTSkip`) so it is inert under a normal `swift test`.
final class InteropContactsClientTests: XCTestCase {

    private let serverID = "jvm-contacts-server"
    private let clientID = "swift-contacts-client"
    private let avatarBudget = 16 * 1024

    func testContactsListSearchDetail() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["COMPOTE_INTEROP_DIR"] else {
            throw XCTSkip("COMPOTE_INTEROP_DIR not set; interop test only runs under the harness")
        }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)

        // Publish our cert; pin the JVM's; obtain its port (readiness signal). Mirrors Phase F.
        let identity = try DeviceIdentity.generate(deviceID: clientID)
        try InteropIO.writeAtomic(dir.appendingPathComponent("swift-contacts-cert.der"), Data(identity.certificateDER))
        let jvmDER = [UInt8](try InteropIO.waitForFile(dir.appendingPathComponent("jvm-contacts-cert.der"), timeout: 120))
        let portData = try InteropIO.waitForFile(dir.appendingPathComponent("jvm-contacts-port.txt"), timeout: 120)
        guard let portStr = String(data: portData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let port = UInt16(portStr) else { return XCTFail("bad jvm-contacts-port.txt") }
        let store = InMemoryTrustStore()
        try store.pin(deviceID: serverID, certificateDER: jvmDER)

        let conn = TlsEndpoint.connect(identity: identity, trustStore: store,
                                       expectedDeviceID: serverID, host: "127.0.0.1", port: port)
        try interopStartAndAwaitReady(conn)
        defer { conn.cancel() }
        let t = BlockingNWFrameTransport(connection: conn)

        // --- G1: ContactsRequest{cursor:"",query:""} -> ContactsList (alphabetical) -------------
        var listReqEnv = CompoteEnvelope()
        listReqEnv.protocolVersion = 1
        var listReq = CompoteContactsRequest()
        listReq.limit = 50
        listReq.cursor = ""
        listReq.query = ""
        listReqEnv.body = .contactsRequest(listReq)
        try t.writeFrame(listReqEnv)

        guard let listEnv = try t.readFrame(), case .contactsList(let list)? = listEnv.body else {
            return XCTFail("expected ContactsList")
        }
        XCTAssertEqual(list.contacts.count, 3, "the fixed fake book has three contacts")
        XCTAssertFalse(list.nextCursor.isEmpty, "ContactsList must carry a next_cursor")
        // Alphabetical by display_name (ascending, case-insensitive).
        let names = list.contacts.map { $0.displayName }
        XCTAssertEqual(names, names.sorted { $0.lowercased() < $1.lowercased() },
                       "contacts must be alphabetical by display_name")
        XCTAssertEqual(names, ["Alice Anderson", "Bob Baker", "Carol Clark"], "known names, alphabetical")
        XCTAssertEqual(list.contacts.map { $0.id }, ["c-1", "c-2", "c-3"], "known ids, alphabetical order")
        // Byte-exact fields on the top contact: display_name, >=1 phone ContactField (label+value), org.
        let top = list.contacts[0]
        XCTAssertEqual(top.id, "c-1")
        XCTAssertEqual(top.displayName, "Alice Anderson")
        XCTAssertEqual(top.org, "Acme Corp")
        XCTAssertGreaterThanOrEqual(top.phones.count, 1, "top contact must carry at least one phone")
        let phone0 = top.phones[0]
        XCTAssertEqual(phone0.label, "mobile", "phone ContactField label must round-trip")
        XCTAssertEqual(phone0.value, "+15551110001", "phone ContactField value must round-trip")
        let listIDs = list.contacts.map { $0.id }

        // --- G2: ContactsRequest{query:"clark"} -> filtered ContactsList ------------------------
        let query = "clark"
        var searchReqEnv = CompoteEnvelope()
        searchReqEnv.protocolVersion = 1
        var searchReq = CompoteContactsRequest()
        searchReq.limit = 50
        searchReq.query = query
        searchReqEnv.body = .contactsRequest(searchReq)
        try t.writeFrame(searchReqEnv)

        guard let searchEnv = try t.readFrame(), case .contactsList(let filtered)? = searchEnv.body else {
            return XCTFail("expected filtered ContactsList")
        }
        XCTAssertFalse(filtered.contacts.isEmpty, "search must return the matching subset")
        // ONLY matching contacts: every returned display_name contains the query (case-insensitive).
        let allMatch = filtered.contacts.allSatisfy { $0.displayName.lowercased().contains(query) }
        XCTAssertTrue(allMatch, "search must return ONLY contacts whose display_name matches the query")
        XCTAssertEqual(filtered.contacts.map { $0.id }, ["c-3"], "only Carol Clark matches 'clark'")
        XCTAssertEqual(filtered.contacts.first?.displayName, "Carol Clark")
        let searchIDs = filtered.contacts.map { $0.id }

        // --- G3: ContactRequest{id} -> ContactDetail (all fields + avatar within budget) --------
        var detailReqEnv = CompoteEnvelope()
        detailReqEnv.protocolVersion = 1
        var detailReq = CompoteContactRequest()
        detailReq.id = "c-1"
        detailReqEnv.body = .contactRequest(detailReq)
        try t.writeFrame(detailReqEnv)

        guard let detailEnv = try t.readFrame(), case .contactDetail(let detail)? = detailEnv.body else {
            return XCTFail("expected ContactDetail")
        }
        XCTAssertTrue(detail.hasContact, "ContactDetail must carry a contact")
        let c = detail.contact
        XCTAssertEqual(c.id, "c-1", "ContactDetail must echo the requested id")
        XCTAssertEqual(c.displayName, "Alice Anderson")
        XCTAssertEqual(c.org, "Acme Corp", "detail carries the org")
        XCTAssertEqual(c.phones.count, 2, "Alice has two phones (mobile + home)")
        XCTAssertEqual(c.phones.map { $0.label }, ["mobile", "home"], "phone labels round-trip in order")
        XCTAssertEqual(c.phones.map { $0.value }, ["+15551110001", "+15551110002"], "phone values round-trip")
        XCTAssertEqual(c.emails.count, 1, "Alice has one email")
        XCTAssertEqual(c.emails[0].label, "work")
        XCTAssertEqual(c.emails[0].value, "alice@acme.example")
        // avatar_thumb: within the <= 16 KiB budget and a REAL decodable JPEG (not opaque bytes).
        XCTAssertGreaterThan(c.avatarThumb.count, 0, "detail must carry an avatar_thumb")
        XCTAssertLessThanOrEqual(c.avatarThumb.count, avatarBudget, "avatar_thumb over the 16 KiB budget")
        guard let src = CGImageSourceCreateWithData(c.avatarThumb as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return XCTFail("avatar_thumb did not decode as an image")
        }
        XCTAssertGreaterThan(img.width, 0)
        XCTAssertGreaterThan(img.height, 0)

        let resultText = """
        list-ids=\(listIDs.joined(separator: ","))
        list-next-cursor=\(list.nextCursor)
        list-order-ok=true
        search-query=\(query)
        search-ids=\(searchIDs.joined(separator: ","))
        search-only-matching=\(allMatch)
        detail-id=\(c.id)
        detail-phones=\(c.phones.count)
        detail-emails=\(c.emails.count)
        detail-org=\(c.org)
        avatar-bytes=\(c.avatarThumb.count)
        avatar-ok=true

        """
        try InteropIO.writeAtomic(dir.appendingPathComponent("swift-contacts-result.txt"), Data(resultText.utf8))
    }
}
