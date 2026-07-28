import Foundation
import CompoteProtocol

/// The outcome of a paired connection: who the peer is, what was negotiated, and how trusted.
public struct Session: Equatable, Sendable {
    public let peer: CompoteIdentity
    public let negotiated: Set<String>
    public let trust: Trust
    public init(peer: CompoteIdentity, negotiated: Set<String>, trust: Trust) {
        self.peer = peer
        self.negotiated = negotiated
        self.trust = trust
    }
}

public enum Negotiation {
    /// Capabilities usable in at least one direction (mirrors the JVM Handshake.negotiate).
    public static func negotiate(local: CompoteIdentity, peer: CompoteIdentity) -> Set<String> {
        let canSend = Set(local.outgoingCapabilities).intersection(peer.incomingCapabilities)
        let canReceive = Set(local.incomingCapabilities).intersection(peer.outgoingCapabilities)
        return canSend.union(canReceive)
    }
}
