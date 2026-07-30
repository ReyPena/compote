import Foundation
import Network
import CompoteProtocol
import CompoteTransport

/// The outcome of a USB-path dial. `.adopted` carries a fully-established, PINNED live session the app
/// can hand to `enterConnected`; every other outcome adopts NOTHING (the socket is already torn down).
///
/// PINNED-ONLY discipline: USB is a transport addition, never a new trust path. A dial that reaches an
/// UNPINNED / identity-changed peer resolves to `.notPinned` — the dialer NEVER drives `PendingPairing`
/// / TOFU on USB, so a stranger on the tether subnet can never be adopted or re-paired.
enum UsbDialOutcome: Sendable {
    /// A pinned, matching peer answered — reuse the existing session over this USB channel.
    case adopted(PairedPeer)
    /// The dial connected but the peer is not the pinned one (unpinned or identity-changed). Rejected;
    /// never paired. This is the pinned-only enforcement made explicit.
    case notPinned
    /// The dial failed (no server on the gateway, TLS/handshake error, timeout). Nothing adopted.
    case failed
}

/// Dials the phone over the USB-tether gateway using the EXISTING pinned mutual-TLS path — the same
/// `TlsEndpoint` + `Connection.establishOrPair` the Wi-Fi reconnect uses. Abstract so the connectivity
/// coordinator can be exercised by a fake dialer in the self-test with no real socket.
protocol UsbDialing: Sendable {
    /// Dials `host:port` for the pinned peer `pinnedDeviceID`. MUST return `.adopted` only on a pinned
    /// `.ready`; `.notPinned` for any `.needsPairing`; `.failed` otherwise. Never pairs/TOFUs.
    func dial(host: String, port: UInt16, pinnedDeviceID: String) async -> UsbDialOutcome
}

/// Shipping `UsbDialing`: opens a mutual-TLS `NWConnection` to the gateway that pins on the peer's
/// `device_id` (via `TlsEndpoint.connect(expectedDeviceID:)`), runs the initiator handshake, and
/// adopts the peer ONLY when `Connection.establishOrPair` returns `.ready` (pinned & cert matches).
/// A `.needsPairing` result → `.notPinned` (torn down, never confirmed).
///
/// `@unchecked Sendable`: the only mutable state is a local `NWConnection` confined to one dial.
final class NetworkUsbDialer: UsbDialing, @unchecked Sendable {
    private let localDevice: DeviceIdentity
    private let localIdentity: CompoteIdentity
    private let trustStore: TrustStore
    /// Friendly name to seed the `PairedPeer` when the peer's `Identity` omits a display name.
    private let peerNameHint: String
    /// Bounds a single dial so a dead gateway never wedges the coordinator.
    private let connectTimeout: TimeInterval

    init(localDevice: DeviceIdentity,
         localIdentity: CompoteIdentity,
         trustStore: TrustStore,
         peerNameHint: String,
         connectTimeout: TimeInterval = 6) {
        self.localDevice = localDevice
        self.localIdentity = localIdentity
        self.trustStore = trustStore
        self.peerNameHint = peerNameHint
        self.connectTimeout = connectTimeout
    }

    func dial(host: String, port: UInt16, pinnedDeviceID: String) async -> UsbDialOutcome {
        // 1) Open the pinned mutual-TLS connection (pin enforced in the TLS verify block on device_id).
        let connection = TlsEndpoint.connect(
            identity: localDevice, trustStore: trustStore,
            expectedDeviceID: pinnedDeviceID, host: host, port: port)
        guard await waitReady(connection) else { connection.cancel(); return .failed }

        // 2) Pull the peer's presented leaf cert DER, then run the initiator handshake off-main.
        guard let leafDER = ListenerService.presentedLeafDER(connection) else {
            connection.cancel(); return .failed
        }
        let transport = BlockingNWFrameTransport(connection: connection)
        let established: Established
        do {
            established = try await runHandshake(transport: transport, leafDER: leafDER)
        } catch {
            connection.cancel(); return .failed
        }

        switch established {
        case .ready(let session):
            // PINNED & matching — the reconnect path. Hand off the live channel (do NOT cancel it).
            let peer = PairedPeer(
                deviceID: session.peer.deviceID,
                name: displayName(session.peer),
                manufacturer: session.peer.manufacturer,
                model: session.peer.model,
                capabilities: session.negotiated,
                channel: LiveChannel(transport: transport, connection: connection))
            return .adopted(peer)
        case .needsPairing:
            // UNPINNED or identity-changed: USB never pairs/TOFUs. Reject + tear down.
            connection.cancel()
            return .notPinned
        }
    }

    /// Runs `establishOrPair` as the INITIATOR off the main actor (it blocks on the transport).
    private func runHandshake(transport: BlockingNWFrameTransport, leafDER: [UInt8]) async throws -> Established {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global().async {
                do {
                    let result = try Connection.establishOrPair(
                        transport: transport,
                        localDevice: self.localDevice,
                        localIdentity: self.localIdentity,
                        presentedLeafDER: leafDER,
                        trustStore: self.trustStore,
                        isInitiator: true)
                    cont.resume(returning: result)
                } catch { cont.resume(throwing: error) }
            }
        }
    }

    /// Awaits the connection reaching `.ready` (or failing/timing out). `Once` guards a single resume.
    private func waitReady(_ connection: NWConnection) async -> Bool {
        await withCheckedContinuation { cont in
            let once = Once()
            let finish: @Sendable (Bool) -> Void = { ok in
                if once.fire() { cont.resume(returning: ok) }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:                 finish(true)
                case .failed, .cancelled:    finish(false)
                default:                     break
                }
            }
            connection.start(queue: DispatchQueue(label: "app.compote.usb.dial"))
            DispatchQueue.global().asyncAfter(deadline: .now() + connectTimeout) { finish(false) }
        }
    }

    private func displayName(_ id: CompoteIdentity) -> String {
        if !id.displayName.isEmpty { return id.displayName }
        let makerModel = [id.manufacturer, id.model].filter { !$0.isEmpty }.joined(separator: " ")
        return makerModel.isEmpty ? peerNameHint : makerModel
    }
}

/// A once-only latch: `fire()` returns true exactly once, guarding a single continuation resume.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func fire() -> Bool { lock.lock(); defer { lock.unlock() }; if fired { return false }; fired = true; return true }
}
