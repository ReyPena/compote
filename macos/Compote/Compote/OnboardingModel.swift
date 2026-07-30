import Foundation
import Observation
import CompoteProtocol
import CompoteTransport

/// The three onboarding screens of the pairing displayer flow (Task 2):
/// M1 welcome → M2 Local-Network priming → M3 show-the-code.
enum OnboardingStep: Equatable {
    case welcome            // M1
    case localNetwork       // M2
    case showCode           // M3
    case pairing            // S1′ / M5 / M6 / M7 / MR2 / MR-mismatch (driven by PairingCoordinator)
    case doctor             // T′ connection doctor
}

/// UI model of the macOS Local-Network authorization, primed on M2. The real
/// `NWBrowser`/`NWListener` wiring (which surfaces the system prompt and can
/// later report `PolicyDenied` from `stateUpdateHandler`) lands in a subsequent
/// task; here it is a stub the flow can drive so the priming copy and the
/// `PolicyDenied` recovery banner (MR1) can be exercised.
enum LocalNetworkGrant: Equatable {
    case undetermined   // prompt not yet fired
    case granted        // user chose Allow → discovery can run
    case denied         // PolicyDenied → MR1 recovery banner + Open Settings
}

/// Onboarding-scoped observable state. Deliberately thin: it owns the flow step,
/// the Mac's own `DeviceIdentity`, and the QR/SAS/token material shown on M3.
/// All crypto/protocol lives in `CompoteTransport` (`QrToken`, `Sas`,
/// `DeviceIdentity`) — this class only orchestrates display + regeneration.
@MainActor
@Observable
final class OnboardingModel {
    var step: OnboardingStep = .welcome

    /// Local-Network authorization state for M2, now driven by the REAL listener's
    /// `stateUpdateHandler`: `.granted` once the listener binds + advertises, `.denied`
    /// on a policy denial (drives the MR1 recovery banner). A `#if DEBUG` control can
    /// still force it for verification.
    var localNetworkGrant: LocalNetworkGrant = .undetermined

    // MARK: M3 show-the-code material

    /// One-time token validity (`QR_TOKEN_TTL`, PROTOCOL.md §5.2 = 120 s). The
    /// design's "new code in 4:58" copy is illustrative; the protocol value is
    /// the source of truth, so the countdown starts at 2:00 and auto-refreshes.
    static let tokenTTL: TimeInterval = 120

    /// The Mac's own identity — the QR encodes this device's id + cert fingerprint,
    /// and the real listener presents it as its mutual-TLS `SecIdentity`.
    private(set) var identity: DeviceIdentity?

    /// The app's `CompoteIdentity` (capabilities + device_id) exchanged over the wire.
    private let compoteIdentity: CompoteIdentity
    /// Persistent TOFU pin store for real pairings (never the loopback's in-memory store).
    private let trustStore: TrustStore

    /// The real inbound network path: advertises `_compote._tcp`, accepts inbound peers,
    /// and feeds each into the responder pairing flow. Production, not DEBUG.
    let listener: ListenerService

    /// Friendly device name (for the M3 address block + "Waiting for …" copy).
    let deviceName: String
    /// Resolvable host for the QR `ep` and the shown address — the real advertised IP
    /// once the listener binds, this Mac's hostname until then.
    private(set) var host: String
    /// The real bound listener port, or 0 until the listener has advertised.
    private(set) var port: Int = 0

    /// Canonical `compote://pair?...` URI built by `QrToken.build`. Rendered as a
    /// real, scannable QR by `QRCodeView` (CoreImage).
    private(set) var qrURI: String = ""
    /// One-time token expiry; drives the M3 countdown + auto-refresh.
    private(set) var expiresAt: Date = .distantFuture

    /// The current one-time token bytes (single-use, TTL-bounded).
    private(set) var token: Data = Data()

    // MARK: Responder pairing (S1′ → M6)

    /// Drives the S1′/M5/M6/M7/MR2/MR-mismatch screens from the real protocol outcome.
    let pairing = PairingCoordinator()

    #if DEBUG
    /// In-process loopback initiator (the Swift analogue of Android's LoopbackPairing) — the debug
    /// scaffolding that lets the responder screens run against a real handshake with no phone.
    @ObservationIgnored
    private(set) lazy var loopback = LoopbackController(
        appDevice: identity ?? ((try? DeviceIdentity.generate()) ?? loopbackFallbackIdentity()))

    private func loopbackFallbackIdentity() -> DeviceIdentity {
        // Unreachable in practice (generate never fails on a supported OS); keeps `lazy` total.
        try! DeviceIdentity.generate()
    }
    #endif

    init() {
        self.deviceName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        self.host = ProcessInfo.processInfo.hostName
        let device = IdentityStore.loadOrCreate()   // stable across launches (Keychain / container)
        self.identity = device
        self.compoteIdentity = OnboardingModel.makeCompoteIdentity(deviceID: device.deviceID)
        self.trustStore = OnboardingModel.makeTrustStore()
        self.listener = ListenerService(device: device, identity: compoteIdentity,
                                        trustStore: trustStore, friendlyName: deviceName)
        regenerate()
        wireListener()
    }

    /// Wires the real listener's outcomes into the flow: a bound endpoint updates the QR + shown
    /// address (and marks Local-Network granted), a policy denial drives MR1, and a real inbound
    /// peer starts the responder pairing screens.
    private func wireListener() {
        listener.onAdvertising = { [weak self] host, port in
            guard let self else { return }
            self.host = host
            self.port = Int(port)
            self.localNetworkGrant = .granted
            self.regenerate()      // rebuild the QR + address against the REAL endpoint
        }
        listener.onDenied = { [weak self] in
            guard let self else { return }
            self.localNetworkGrant = .denied
            if self.step == .showCode { self.step = .localNetwork }   // surface the MR1 banner (M2)
        }
        listener.onInboundSession = { [weak self] session in
            guard let self else { session.teardown(); return }
            // Only service a real inbound peer while showing the code; never hijack an in-flight
            // attempt or a terminal screen.
            guard self.step == .showCode else { session.teardown(); return }
            self.step = .pairing
            self.pairing.start(session)
        }
    }

    /// Builds the app's `CompoteIdentity` (capabilities + device_id) for the wire handshake.
    private static func makeCompoteIdentity(deviceID: String) -> CompoteIdentity {
        var id = CompoteIdentity()
        id.deviceID = deviceID
        id.deviceType = .desktop
        id.protocolVersion = 1
        id.incomingCapabilities = ["compote.ping"]
        id.outgoingCapabilities = ["compote.ping"]
        return id
    }

    /// Persistent TOFU store under Application Support; falls back to in-memory if unavailable.
    private static func makeTrustStore() -> TrustStore {
        let fm = FileManager.default
        if let base = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true) {
            let dir = base.appendingPathComponent("Compote/trust", isDirectory: true)
            if let store = try? FileTrustStore(directory: dir) { return store }
        }
        return InMemoryTrustStore()
    }

    // MARK: Pairing navigation

    #if DEBUG
    /// Debug scenario entry (mirrors Android's): drive the loopback into PIN / REJECT /
    /// IDENTITY_CHANGED / QR so every responder screen is reachable for verification.
    func startLoopbackPairing(_ scenario: LoopbackPairingSession.Scenario) {
        step = .pairing
        pairing.start(loopback.session(scenario))
    }
    #endif

    /// MR2 "Forget & pair again": clear the stale pin, then re-pair fresh (never a silent re-TOFU).
    func forgetAndPairAgain() {
        #if DEBUG
        pairing.forgetAndPairAgain(unpin: { self.loopback.unpinPeer() },
                                   repair: { self.startLoopbackPairing(.pin) })
        #else
        step = .showCode
        #endif
    }

    /// Retry after MR-mismatch / failure: cancel and go back to M3 for a fresh code.
    func retryPairing() {
        pairing.cancel()
        advance(to: .showCode)
    }

    /// "Not now" from MR2 — abandon the attempt and return to M3.
    func dismissPairing() {
        pairing.cancel()
        step = .showCode
    }

    func openDoctor() { step = .doctor }

    // MARK: Navigation

    func advance(to next: OnboardingStep) {
        // Land on M3 with a fresh token so the countdown is honest.
        if next == .showCode { regenerate() }
        step = next
    }

    /// M2 Continue: starts the real listener/advertiser, which fires the macOS Local-Network prompt
    /// on first use. Advances to M3 optimistically; the listener's real callbacks then refine the
    /// shown endpoint (`onAdvertising`) or bounce back here with the MR1 banner (`onDenied`).
    func continueFromPriming() {
        guard localNetworkGrant != .denied else { return }   // MR1 stays up until access is restored
        listener.start()
        advance(to: .showCode)
    }

    // MARK: Token / QR / SAS regeneration ("Show a new code")

    /// Regenerates the one-time token and rebuilds the QR URI + SAS code, resetting
    /// the expiry countdown. Called on entry to M3, on manual refresh, and on TTL
    /// expiry auto-refresh.
    ///
    /// The real SAS is NOT shown here — it can only be derived AFTER a peer connects and the
    /// commit-reveal completes (PROTOCOL.md §5.1/§7.9). It appears on the S1′ confirm screen once a
    /// real phone connects; M3 shows only the QR + the Mac's real address + the token countdown.
    func regenerate() {
        let fresh = Data((0..<QrToken.tokenLen).map { _ in UInt8.random(in: 0...255) })
        token = fresh
        if let identity {
            let certDER = Data(identity.certificateDER)
            qrURI = (try? QrToken.build(
                host: host, port: port, deviceID: identity.deviceID,
                certDER: certDER, token: fresh)) ?? ""
        }
        let expiry = Date().addingTimeInterval(Self.tokenTTL)
        expiresAt = expiry
        // Register this QR's one-time token with the listener so a phone that SCANS this QR can pair
        // via the token auto-pin path (single-use + TTL). No-QR add-by-address dials still use SAS.
        listener.registerToken(fresh, expiresAt: expiry)
    }

    /// `mm:ss` remaining until the current token expires (clamped at 0).
    func countdownString(now: Date) -> String {
        let remaining = max(0, Int(expiresAt.timeIntervalSince(now).rounded(.up)))
        return String(format: "%d:%02d", remaining / 60, remaining % 60)
    }

    func secondsRemaining(now: Date) -> TimeInterval {
        expiresAt.timeIntervalSince(now)
    }

    /// The stubbed address a phone would use for the add-by-IP rung (§6-F).
    var addressString: String { "\(host):\(port)" }
}
