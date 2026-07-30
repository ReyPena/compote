import Foundation

/// Bridges USB-tether link detection to the pinned-mTLS dial, deciding WHEN to dial the phone over
/// the tether gateway and enforcing the two invariants that keep USB safe and stable:
///
///  1. **Pinned-only, edge-triggered.** A dial is attempted only when a USB link appears (or when the
///     app re-considers) AND a pinned peer is known AND the user has not disconnected. The dial itself
///     (`UsbDialing`) adopts NOTHING unless the peer is pinned (`.ready`) — no TOFU on USB, ever.
///  2. **Generation/cancel correctness.** Every dial captures a `generation`; a later link change or a
///     user Disconnect (`cancelInFlight`) bumps it, so a slow dial that finally resolves is DISCARDED
///     (its channel torn down) rather than resurrecting a session the user tore down — the exact
///     disconnect-vs-reconnect race fixed earlier, kept fixed here.
///
/// Prefer-USB: when both links are up the app switches to USB for throughput — the coordinator dials
/// USB even while a Wi-Fi session is live; adopting the USB channel cleanly replaces the Wi-Fi one
/// (`enterConnected` ends the old session first). Fallback on USB unplug is owner-driven: the coordinator
/// just publishes "link gone" and the still-running listener re-links Wi-Fi.
@MainActor
final class UsbConnectivityCoordinator {
    private let monitor: UsbLinkMonitoring
    private let dialer: UsbDialing

    /// The pinned peer's `device_id`, or nil/empty when nothing is paired. Queried (not stored) so the
    /// coordinator never holds stale trust state.
    var pinnedDeviceID: () -> String? = { nil }
    /// True after a user **Disconnect** — suppresses USB dialing until an explicit Reconnect, so a link
    /// change can never resurrect a session the user ended.
    var isUserDisconnected: () -> Bool = { false }
    /// The transport of the current live session, or nil when offline. Prevents a redundant re-dial
    /// when already on USB.
    var currentTransport: () -> ConnectionTransport? = { nil }
    /// The TCP port to dial on the gateway. Defaults to the documented USB direct-IP port.
    var resolvePort: () -> UInt16 = { UsbLink.defaultCompotePort }

    /// Fired whenever USB link availability changes (nil ⇒ tether gone) — the owner republishes it into
    /// `AppState` for the "over USB" affordance.
    var onLinkChanged: ((UsbLink?) -> Void)?
    /// Fired when a pinned peer is reached over USB — the owner adopts it via `enterConnected(_:transport: .usb)`.
    var onAdopt: ((PairedPeer) -> Void)?

    private(set) var currentLink: UsbLink?
    /// Bumped on every link change / explicit cancel; the guard that discards a stale in-flight adopt.
    private var generation = 0
    private var started = false

    init(monitor: UsbLinkMonitoring, dialer: UsbDialing) {
        self.monitor = monitor
        self.dialer = dialer
    }

    /// Begins link monitoring. Idempotent.
    func start() {
        guard !started else { return }
        started = true
        monitor.onChange = { [weak self] link in self?.handleLink(link) }
        monitor.start()
    }

    /// Stops monitoring and cancels any in-flight dial. Idempotent.
    func stop() {
        guard started else { return }
        started = false
        generation &+= 1        // invalidate any in-flight dial
        monitor.stop()
    }

    /// Re-evaluate whether to dial USB right now (call after a Wi-Fi session becomes live / after a
    /// Reconnect): if a USB link is up and we're not already on USB, prefer USB and dial.
    func reconsider() {
        guard let link = currentLink else { return }
        attemptDial(link)
    }

    /// Explicitly invalidate any in-flight dial WITHOUT stopping monitoring — called on a user
    /// Disconnect / Forget so a dial resolving afterwards can never resurrect the session.
    func cancelInFlight() {
        generation &+= 1
    }

    // MARK: - internals

    private func handleLink(_ link: UsbLink?) {
        currentLink = link
        generation &+= 1                 // any prior in-flight dial is now stale.
        onLinkChanged?(link)             // publish availability (appear/disappear) either way.
        guard let link else { return }   // tether gone: fallback to Wi-Fi is owner/listener-driven.
        attemptDial(link)
    }

    /// Attempts a pinned dial for `link` if the gates allow. Edge-triggered; never a busy loop.
    private func attemptDial(_ link: UsbLink) {
        guard let peerID = pinnedDeviceID(), !peerID.isEmpty else { return }  // no pinned peer → never dial.
        guard !isUserDisconnected() else { return }                          // never resurrect a Disconnect.
        guard currentTransport() != .usb else { return }                     // already on USB.

        let gen = generation
        let port = resolvePort()
        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.dialer.dial(host: link.gateway, port: port, pinnedDeviceID: peerID)
            // Discard if anything moved under us while the dial was in flight (link change, stop,
            // or a user Disconnect) — the generation/cancel guard against the reconnect race.
            guard gen == self.generation, !self.isUserDisconnected(), self.currentLink == link else {
                if case .adopted(let peer) = outcome { peer.channel?.connection?.cancel() }
                return
            }
            switch outcome {
            case .adopted(let peer): self.onAdopt?(peer)
            case .notPinned, .failed: break   // pinned-only: an unpinned/failed dial adopts nothing.
            }
        }
    }
}
