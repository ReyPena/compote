import Foundation
import Observation
import CompoteProtocol
import CompoteTransport

/// The macOS responder pairing screens, as a UI phase machine (design M5–M7, S1′, MR2, MR-mismatch).
/// The phases map 1:1 onto the protocol's commit-then-reveal ordering (§5.1, §7.9): the Mac is the
/// *responder* and confirms **second**, so `Connection.establishOrPair` (responder role) does not
/// return a `PendingPairing` until the initiator has committed. That single fact drives S1′-a → S1′-b.
/// A trusted, live peer handed to the app the instant an attempt reaches a PINNED/`.ready` steady
/// state. Carries the display-only device metadata (from `Identity`), the negotiated capability set,
/// and the kept-open control `channel` (nil for the DEBUG loopback / reconnect-with-no-channel).
struct PairedPeer {
    /// Stable pinning key (`Identity.device_id`), for the Forget/unpin path.
    let deviceID: String
    let name: String
    let manufacturer: String
    let model: String
    let capabilities: Set<String>
    let channel: LiveChannel?
}

enum PairingPhase: Equatable {
    /// S1′-a — the responder establishment is running but the initiator has not committed yet, so
    /// there is no decision to present. Confirm/Reject are disabled + announced ("confirm on phone").
    case waitingForPeer(peer: String)
    /// S1′-b — the initiator committed; a real two-sided SAS is now derived. Confirm/Reject enable,
    /// an announcement fires, and focus moves to Confirm.
    case awaitingLocalConfirm(sas: String, peer: String)
    /// M5 — pairing in progress (our confirm sent; waiting on the final wire step / pin).
    case pairing(peer: String)
    /// M6 — paired. Carries whether FileVault is off (drives the follow-on M7 notice).
    case success(peer: String, fileVaultOff: Bool)
    /// MR-mismatch — codes didn't match, or one side rejected. Never pins.
    case mismatch
    /// MR2 — a pinned peer presented a different cert (identity changed). Never silently re-TOFU.
    case identityChanged(peer: String)
    /// A transport/protocol failure (timeout, dropped socket). Retry from M3.
    case failed(reason: String)
}

/// A single responder pairing attempt, abstracted so the coordinator is transport-agnostic and
/// shippable: it depends only on `Sendable` public protocol types, never on the (DEBUG-only)
/// in-process loopback that provides one today. A real phone↔Mac attempt would implement this too.
///
/// `run()` performs the blocking responder handshake **off the main actor** and returns when the
/// initiator has committed (SAS path) or the attempt has already resolved (QR / identity-changed /
/// peer-reject). `teardown()` MUST be idempotent and leak no sockets or threads.
protocol ResponderPairingSession: Sendable {
    /// Friendly peer name for the "Waiting for …" / "Paired with …" copy (the wire `device_id` is a UUID).
    var peerNameHint: String { get }
    /// Whether FileVault is currently off (drives the non-blocking M7 notice on success).
    var fileVaultOff: Bool { get }
    /// Runs `Connection.establishOrPair` in the responder role, blocking off-main; returns the
    /// `Established` (a Sendable value) once the initiator commits or the attempt resolves.
    func run() async throws -> Established
    /// Cancels every owned socket/listener and joins any background peer task. Idempotent.
    func teardown()
    /// After a PINNED/`.ready` success, detach and hand off the live control channel (the kept-open
    /// transport + socket), transferring ownership so a `LiveSession` — not this — owns the socket and
    /// `teardown()` will NOT cancel it. Returns nil for sessions with no persistent channel (the DEBUG
    /// loopback). Call exactly once, immediately on success.
    func detachLiveChannel() -> LiveChannel?
}

extension ResponderPairingSession {
    /// Default: no persistent channel (loopback / test sessions).
    func detachLiveChannel() -> LiveChannel? { nil }
}

/// Drives the responder pairing UI against a `ResponderPairingSession`. `@MainActor`-isolated UI
/// state; all blocking protocol work runs off-main and only Sendable results cross back.
///
/// Trust discipline: this type never pins. Pinning happens strictly inside `PendingPairing.confirm()`
/// (protocol layer) and only on a genuine two-sided PINNED — reject/timeout/identity-changed/cancel
/// leave the store untouched. `forgetAndPairAgain` is the only path that removes a pin (MR2).
@MainActor
@Observable
final class PairingCoordinator {
    private(set) var phase: PairingPhase

    /// Fired when an attempt reaches a *trusted* steady state — a genuine two-sided PINNED, or a
    /// pinned peer taking the reconnect path. Carries the peer's device info, negotiated capabilities,
    /// and the live control `channel`, so the app can drive the Connected screen + start a
    /// `LiveSession`. Never fires on reject/timeout/identity-changed (no false "connected"). Set by
    /// the app; the coordinator itself stays transport- and AppState-agnostic.
    var onConnected: ((PairedPeer) -> Void)?
    /// Fired when a peer is forgotten (MR2 unpin) — the indicator returns to not-paired.
    var onForgotten: (() -> Void)?

    /// A VoiceOver live-region string; the view announces it on change and then clears it.
    var announcement: String = ""
    /// Bumped when focus should move onto the (now-enabled) Confirm button — the S1′-b rescue (§7.9).
    private(set) var focusConfirmToken = 0

    private var pending: PendingPairing?
    private var session: ResponderPairingSession?
    private var runTask: Task<Void, Never>?
    /// The peer's exchanged `Identity` (display-only metadata) + the negotiated capability set,
    /// captured from `Established` so `succeed` can publish the full `PairedPeer`.
    private(set) var peerIdentity: CompoteIdentity?
    private var negotiated: Set<String> = []

    init(phase: PairingPhase = .waitingForPeer(peer: "your phone")) {
        self.phase = phase
    }

    /// Begins a responder pairing attempt. Enters S1′-a immediately, then awaits the blocking
    /// responder handshake off-main; the initiator's commit (or an early resolution) advances it.
    func start(_ session: ResponderPairingSession) {
        cancel()                    // idempotent: tear down any prior attempt first.
        self.session = session
        self.pending = nil
        phase = .waitingForPeer(peer: session.peerNameHint)
        announcement = "Confirm on your phone first. Waiting for \(session.peerNameHint)."

        runTask = Task { [weak self] in
            do {
                let established = try await session.run()
                guard !Task.isCancelled else { return }   // replaced or cancelled while it ran
                self?.handle(established, peer: session.peerNameHint,
                             fileVaultOff: session.fileVaultOff)
            } catch {
                // A cancelled attempt ends in some socket error. It must not touch the UI or the
                // session, which may already belong to the next attempt.
                guard !Task.isCancelled else { return }
                self?.phase = .failed(reason: "The connection to the phone was lost. Show a new code and try again.")
                self?.teardownSession()
            }
        }
    }

    private func handle(_ established: Established, peer: String, fileVaultOff: Bool) {
        switch established {
        case .ready(let s):
            // A pinned, matching peer took the reconnect path — already trusted, no confirm.
            peerIdentity = s.peer
            negotiated = s.negotiated
            succeed(peer: peer, fileVaultOff: fileVaultOff)
            teardownSession()
        case .needsPairing(let peerID, let neg, let pending):
            peerIdentity = peerID
            negotiated = neg
            if let result = pending.result {
                // Already resolved before any local decision: QR auto-pin, identity-changed, or a
                // peer reject / invalid token. None of these present a Confirm/Reject to the user.
                if result == .pinned {
                    succeed(peer: peer, fileVaultOff: fileVaultOff)   // QR auto-pin
                } else {
                    phase = mapResolved(result, peer: peer, fileVaultOff: fileVaultOff)
                }
                teardownSession()
            } else if let sas = pending.sasCode {
                // S1′-b: the initiator committed and a real two-sided SAS is derived. Enable + announce
                // + move focus to Confirm — the moment that rescues the two-screen low-vision user.
                // The session stays live: PendingPairing.confirm()/reject() still needs its transport.
                self.pending = pending
                phase = .awaitingLocalConfirm(sas: sas, peer: peer)
                announcement = "Your phone confirmed. Do the codes match? Confirm or reject. \(spoken(sas))"
                focusConfirmToken += 1
            } else {
                phase = .failed(reason: "pairing produced neither a code nor a result")
                teardownSession()
            }
        }
    }

    /// Mac user taps **Codes match — Confirm** (S1′-b). Sends the responder's ACCEPT and pins iff the
    /// exchange completes as PINNED. Runs the blocking wire step off-main.
    func confirm() {
        guard let pending, case .awaitingLocalConfirm(_, let peer) = phase else { return }
        phase = .pairing(peer: peer)
        let fileVaultOff = session?.fileVaultOff ?? false
        Task { [weak self] in
            let result = await Task.detached { pending.confirm() }.value
            guard let self, self.pending === pending else { return }   // cancelled or replaced meanwhile
            self.finishLocalDecision(result, peer: peer, fileVaultOff: fileVaultOff)
        }
    }

    /// Mac user taps **Don't match — Reject** (S1′-b). Declines; never pins.
    func reject() {
        guard let pending, case .awaitingLocalConfirm = phase else { return }
        Task { [weak self] in
            _ = await Task.detached { pending.reject() }.value
            guard let self, self.pending === pending else { return }
            self.phase = .mismatch
            self.teardownSession()
        }
    }

    private func finishLocalDecision(_ result: PairingResult, peer: String, fileVaultOff: Bool) {
        if result == .pinned {
            succeed(peer: peer, fileVaultOff: fileVaultOff)
            announcement = "Paired with \(peer)."
        } else {
            phase = mapResolved(result, peer: peer, fileVaultOff: fileVaultOff)
        }
        teardownSession()
    }

    /// Single place a pinned/trusted outcome becomes success: sets the M6 phase and
    /// signals the app-level indicator. Only ever called on a real PINNED / reconnect.
    private func succeed(peer: String, fileVaultOff: Bool) {
        phase = .success(peer: peer, fileVaultOff: fileVaultOff)
        // Detach the live channel BEFORE the imminent teardownSession() so the socket is transferred
        // to the LiveSession rather than cancelled. nil for the loopback (no persistent channel).
        let channel = session?.detachLiveChannel()
        onConnected?(PairedPeer(
            deviceID: peerIdentity?.deviceID ?? "",
            name: displayName(fallback: peer),
            manufacturer: peerIdentity?.manufacturer ?? "",
            model: peerIdentity?.model ?? "",
            capabilities: negotiated,
            channel: channel))
    }

    /// Prefers the peer's `display_name`, then "manufacturer model", then the wire hint. Display-only.
    private func displayName(fallback: String) -> String {
        if let id = peerIdentity {
            if !id.displayName.isEmpty { return id.displayName }
            let makerModel = [id.manufacturer, id.model].filter { !$0.isEmpty }.joined(separator: " ")
            if !makerModel.isEmpty { return makerModel }
        }
        return fallback
    }

    /// MR2 recovery: clear the stale pin, then start a fresh attempt. Never a silent re-TOFU — the
    /// unpin + re-pair only happens on this explicit user action. The concrete re-pair (which stands
    /// up a new attempt) is supplied by the caller so this stays transport-agnostic.
    func forgetAndPairAgain(unpin: () -> Void, repair: () -> Void) {
        onForgotten?()      // indicator flips to not-paired the instant we unpin…
        unpin()
        repair()            // …then a fresh attempt begins; onPaired fires again on PINNED.
    }

    /// Idempotent teardown of the current attempt (sockets, background peer task, run task).
    func cancel() {
        runTask?.cancel()
        runTask = nil
        teardownSession()
        pending = nil
    }

    private func teardownSession() {
        session?.teardown()
        session = nil
    }

    // MARK: - helpers

    private func mapResolved(_ result: PairingResult, peer: String, fileVaultOff: Bool) -> PairingPhase {
        switch result {
        case .pinned:            return .success(peer: peer, fileVaultOff: fileVaultOff)
        case .identityChanged:   return .identityChanged(peer: peer)
        case .rejectedLocally,
             .rejectedByPeer:    return .mismatch
        case .fingerprintMismatch: return .mismatch
        case .invalidToken:      return .failed(reason: "The pairing code expired. Show a new code.")
        case .rateLimited:       return .failed(reason: "Too many attempts. Wait a few minutes and try again.")
        case .timeout:           return .failed(reason: "The phone didn't respond in time.")
        case .commitFailed,
             .protocolError:     return .failed(reason: "Pairing failed. Show a new code and try again.")
        }
    }

    /// Digit-by-digit spoken form of a grouped SAS (§7.9): "8, 2, 2,   6, 4, 6".
    private func spoken(_ sas: String) -> String {
        sas.split(separator: " ")
            .map { $0.map(String.init).joined(separator: ", ") }
            .joined(separator: ",   ")
    }
}
