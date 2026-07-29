import Foundation
import Observation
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

    /// Stubbed grant state for M2. Toggled by a `#if DEBUG` control so the
    /// `PolicyDenied` recovery banner (MR1) can be shown without a real deny.
    var localNetworkGrant: LocalNetworkGrant = .undetermined

    // MARK: M3 show-the-code material

    /// One-time token validity (`QR_TOKEN_TTL`, PROTOCOL.md §5.2 = 120 s). The
    /// design's "new code in 4:58" copy is illustrative; the protocol value is
    /// the source of truth, so the countdown starts at 2:00 and auto-refreshes.
    static let tokenTTL: TimeInterval = 120

    /// A stubbed, well-known listener port. Real resolution (the mDNS-advertised
    /// port + a resolved IP) lands with discovery wiring; the QR `ep` and the
    /// displayed add-by-IP address use this same value so they always agree.
    static let stubbedPort = 5220

    /// The Mac's own identity — the QR encodes this device's id + cert fingerprint.
    private(set) var identity: DeviceIdentity?

    /// Friendly device name (for the M3 address block + "Waiting for …" copy).
    let deviceName: String
    /// Resolvable host used for the QR `ep` and the shown address (stubbed:
    /// this Mac's `.local` hostname until real IP resolution exists).
    let host: String
    var port: Int { Self.stubbedPort }

    /// Canonical `compote://pair?...` URI built by `QrToken.build`. Rendered as a
    /// real, scannable QR by `QRCodeView` (CoreImage).
    private(set) var qrURI: String = ""
    /// Grouped 6-digit SAS ("NNN NNN") — the no-camera fallback code (§5.3).
    private(set) var sasCode: String = "— — —"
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
        self.identity = try? DeviceIdentity.generate()
        regenerate()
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

    /// M2 Continue: in a real run this fires the first browse/advertise, which
    /// surfaces the macOS Local-Network prompt. Here we model the Allow outcome
    /// (the denied path is reachable via the debug toggle) and proceed to M3.
    func continueFromPriming() {
        if localNetworkGrant != .denied {
            localNetworkGrant = .granted
            advance(to: .showCode)
        }
        // If already denied, the MR1 banner stays up until access is restored.
    }

    // MARK: Token / QR / SAS regeneration ("Show a new code")

    /// Regenerates the one-time token and rebuilds the QR URI + SAS code, resetting
    /// the expiry countdown. Called on entry to M3, on manual refresh, and on TTL
    /// expiry auto-refresh.
    func regenerate() {
        let fresh = Data((0..<QrToken.tokenLen).map { _ in UInt8.random(in: 0...255) })
        token = fresh
        if let identity {
            let certDER = Data(identity.certificateDER)
            qrURI = (try? QrToken.build(
                host: host, port: port, deviceID: identity.deviceID,
                certDER: certDER, token: fresh)) ?? ""
            sasCode = Self.demonstrativeSas(selfCertDER: certDER)
        }
        expiresAt = Date().addingTimeInterval(Self.tokenTTL)
    }

    /// A representative SAS for M3, computed by the REAL `Sas.derive`. A true SAS
    /// needs both parties' (cert, nonce) pairs, which only exist once a phone
    /// connects (the S1′ handshake in a later task). Until then we stand in an
    /// ephemeral peer identity + fresh nonces so the displayed code is a valid,
    /// protocol-shaped grouped code that changes on every refresh. The real
    /// two-sided derivation replaces this when the responder handshake lands.
    private static func demonstrativeSas(selfCertDER: Data) -> String {
        guard let peer = try? DeviceIdentity.generate() else { return "— — —" }
        let nonceSelf = Data((0..<Sas.nonceLen).map { _ in UInt8.random(in: 0...255) })
        let noncePeer = Data((0..<Sas.nonceLen).map { _ in UInt8.random(in: 0...255) })
        return (try? Sas.derive(
            certI: Data(peer.certificateDER), nonceI: noncePeer,
            certR: selfCertDER, nonceR: nonceSelf)) ?? "— — —"
    }

    /// Digit-by-digit accessibility label for the SAS per §7.9: spoken
    /// "eight, two, two … six, four, six" rather than as one large number.
    var sasAccessibilityLabel: String {
        let groups = sasCode.split(separator: " ")
        let spoken = groups
            .map { $0.map(String.init).joined(separator: ", ") }
            .joined(separator: ",   ")   // longer pause between groups
        return spoken.isEmpty ? sasCode : spoken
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
