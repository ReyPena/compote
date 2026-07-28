import XCTest
import CompoteProtocol
@testable import CompoteTransport

final class NegotiationTests: XCTestCase {
    private func identity(_ id: String, incoming: [String], outgoing: [String]) -> CompoteIdentity {
        var i = CompoteIdentity()
        i.deviceID = id
        i.deviceType = .desktop
        i.protocolVersion = 1
        i.incomingCapabilities = incoming
        i.outgoingCapabilities = outgoing
        return i
    }

    func testNegotiatesBidirectionalCapabilities() {
        let local = identity("l", incoming: ["sms", "clipboard"], outgoing: ["battery"])
        let peer = identity("p", incoming: ["battery"], outgoing: ["sms"])
        // local can send battery (peer receives); local can receive sms (peer sends)
        XCTAssertEqual(Negotiation.negotiate(local: local, peer: peer), Set(["battery", "sms"]))
    }

    func testSessionHoldsPeerNegotiatedAndTrust() {
        let peer = identity("p", incoming: [], outgoing: [])
        let s = Session(peer: peer, negotiated: Set(["battery"]), trust: .trusted)
        XCTAssertEqual(s.peer.deviceID, "p")
        XCTAssertEqual(s.negotiated, Set(["battery"]))
        XCTAssertEqual(s.trust, .trusted)
    }
}
