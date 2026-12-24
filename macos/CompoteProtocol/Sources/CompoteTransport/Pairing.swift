import Foundation
import CompoteProtocol

/// Final outcome of a pairing attempt (PROTOCOL.md §5). Only `.pinned` writes the trust store.
/// Mirrors the JVM `PairingResult` enum name-for-name (semantically).
public enum PairingResult: Sendable, Equatable {
    case pinned
    case rejectedLocally
    case rejectedByPeer
    case identityChanged
    case fingerprintMismatch
    case invalidToken
    case commitFailed
    case rateLimited
    case protocolError
    case timeout
}

/// Validates a QR one-time token: exists, unexpired (`QR_TOKEN_TTL`), unused; marks it used.
/// (JVM `TokenPolicy` fun-interface analogue.)
public protocol TokenPolicy: Sendable {
    func consume(_ presented: Data) -> Bool
}

/// Injectable per-peer pairing rate limit (`PAIRING_RATE_LIMIT`). Return `false` to reject.
/// (JVM `RateLimiter` fun-interface analogue.)
public protocol RateLimiter: Sendable {
    func allow(_ deviceID: String) -> Bool
}

/// A closure-backed `RateLimiter` (convenience for tests / simple call sites).
public struct ClosureRateLimiter: RateLimiter {
    private let block: @Sendable (String) -> Bool
    public init(_ block: @escaping @Sendable (String) -> Bool) { self.block = block }
    public func allow(_ deviceID: String) -> Bool { block(deviceID) }
}

/// A pairing attempt paused for the human decision (SAS path) or already resolved (QR path / early
/// reject). `sasCode` is the grouped 6-digit code to display, or `nil` on the QR path / early
/// resolution. `confirm()` pins the peer's leaf cert iff the peer also accepts; `reject()` tears
/// down without pinning. Both are idempotent and return the stored `result` when already resolved.
public final class PendingPairing: @unchecked Sendable {
    public let sasCode: String?
    public let result: PairingResult?
    private let finish: (@Sendable (Bool) -> PairingResult)?
    private let lock = NSLock()
    private var cached: PairingResult?

    init(sasCode: String?, result: PairingResult?, finish: (@Sendable (Bool) -> PairingResult)?) {
        self.sasCode = sasCode
        self.result = result
        self.finish = finish
    }

    public var isResolved: Bool { result != nil }

    public func confirm() -> PairingResult { resolve(true) }
    public func reject() -> PairingResult { resolve(false) }

    private func resolve(_ accept: Bool) -> PairingResult {
        if let result { return result }
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let r = finish!(accept)
        cached = r
        return r
    }
}

/// The §5.1 commit-then-reveal pairing state machine over a `FrameTransport`, both roles.
///
/// Pairing runs after the TLS handshake + `Identity` exchange over an unpinned (or half-open
/// re-pairing) peer. The initiator is the dialer / TLS client; the responder is the accepter.
/// A side pins the peer's presented leaf cert under its `device_id` iff its own decision is ACCEPT
/// and it received the peer's `PairingConfirm{ACCEPT}` (responder additionally after the commit
/// verified). Any reject / commit-fail / drop → no pin. Pinning is strictly two-sided.
public enum Pairing {
    public static let nonceLen = Sas.nonceLen
    public static let pairingTimeout: TimeInterval = 120

    /// Initiator role (dialer / TLS client). Sends the commitment, reveals its nonce, and drives the
    /// human decision. `token` present → QR path (auto-ACCEPT, no SAS shown); the QR path additionally
    /// REQUIRES `expectedFingerprint` (the `fp` from the scanned QR, §5.2) — the presented leaf cert's
    /// fingerprint must match it, checked constant-time before any auto-pin. A token without a
    /// fingerprint, or a mismatch, fails closed (`.fingerprintMismatch`, no pin).
    public static func initiator(
        transport: FrameTransport,
        localDevice: DeviceIdentity,
        peerLeafDER: [UInt8],
        peerDeviceID: String,
        trustStore: TrustStore,
        token: Data? = nil,
        expectedFingerprint: String? = nil,
        randomNonce: @escaping @Sendable () -> Data = { Pairing.randomBytes(Pairing.nonceLen) }
    ) -> PendingPairing {
        let localCertDER = Data(localDevice.certificateDER)
        let peerDER = Data(peerLeafDER)
        let qrPath = token != nil

        // Fail closed: never silently re-TOFU a changed identity (mirrors the responder guard, and
        // is defense-in-depth over the TLS-layer pinning rejection). No wire traffic.
        if trustStore.evaluate(deviceID: peerDeviceID, presentedDER: peerLeafDER) == .changed {
            return resolved(.identityChanged)
        }
        // QR path has no human SAS fallback, so bind the auto-pin to the scanned fingerprint here —
        // don't rely on the caller having checked. Missing fp (misuse) or a mismatch → no pin.
        if qrPath, expectedFingerprint == nil || !QrToken.verifyPresentedCert(peerDER, expectedFingerprint!) {
            return resolved(.fingerprintMismatch)
        }

        let nonceI = randomNonce()

        do {
            // Step 1: commit.
            var req = CompotePairingRequest()
            req.nonceCommit = Sas.commit(nonceI)
            if let token { req.pairingToken = token }
            try write(transport) { $0.pairingRequest = req }

            // Step 2: read the responder's reveal / decline.
            guard let env = try transport.readFrame() else { return resolved(.protocolError) }
            guard case .pairingResponse(let resp)? = env.body else { return resolved(.protocolError) }
            guard resp.outcome == .accept else { return resolved(mapReject(resp.rejectReason)) }
            let nonceR = resp.pairingNonce
            guard nonceR.count == nonceLen else {
                try? writeConfirmReject(transport, .protocolIncompatible)
                return resolved(.protocolError)
            }

            let sas = try Sas.derive(certI: localCertDER, nonceI: nonceI, certR: peerDER, nonceR: nonceR)

            let finish: @Sendable (Bool) -> PairingResult = { accept in
                do {
                    // Step 3: reveal nonce_i + final decision.
                    var confirm = CompotePairingConfirm()
                    confirm.outcome = accept ? .accept : .reject
                    confirm.nonceReveal = nonceI
                    if !accept { confirm.rejectReason = .userRejected }
                    try write(transport) { $0.pairingConfirm = confirm }
                    if !accept { return .rejectedLocally }

                    // Step 4: responder's final decision.
                    guard let e2 = try transport.readFrame(),
                          case .pairingConfirm(let rc)? = e2.body else { return .protocolError }
                    guard rc.outcome == .accept else { return mapReject(rc.rejectReason) }
                    try trustStore.pin(deviceID: peerDeviceID, certificateDER: peerLeafDER)
                    return .pinned
                } catch {
                    return .protocolError
                }
            }

            return qrPath ? resolved(finish(true)) : PendingPairing(sasCode: sas, result: nil, finish: finish)
        } catch {
            return resolved(.protocolError)
        }
    }

    /// Responder role (accepter). Enforces trust (`IDENTITY_CHANGED`), token validity, commit
    /// verification, and rate limiting before deriving the SAS or pinning.
    ///
    /// `tokenPolicy` non-nil → a QR is currently displayed, so a token-bearing request takes the QR
    /// auto-pin path (the token must be valid: single-use + unexpired). `tokenPolicy` nil → SAS mode.
    ///
    /// `allowSasFallback` governs a *token-absent* request while a QR is displayed:
    /// - `false` (default, strict/interop): reject it (`INVALID_TOKEN`) — the historic QR→SAS
    ///   downgrade block, kept for JVM parity and the token-only interop rig.
    /// - `true` (the macOS show-code screen): fall through to the SAS compare path. The Mac shows a
    ///   QR *and* a type-in address simultaneously, so a phone may legitimately scan the QR (token →
    ///   auto-pin) OR add-by-address (no token → SAS). The SAS path still requires the human to
    ///   compare the 6 digits on both screens, so this is not an attacker-exploitable downgrade.
    public static func responder(
        transport: FrameTransport,
        localDevice: DeviceIdentity,
        peerLeafDER: [UInt8],
        peerDeviceID: String,
        trustStore: TrustStore,
        tokenPolicy: TokenPolicy? = nil,
        rateLimiter: RateLimiter? = nil,
        allowSasFallback: Bool = false,
        randomNonce: @escaping @Sendable () -> Data = { Pairing.randomBytes(Pairing.nonceLen) }
    ) -> PendingPairing {
        let localCertDER = Data(localDevice.certificateDER)
        let peerDER = Data(peerLeafDER)

        do {
            // Step 1: read the commitment.
            guard let env = try transport.readFrame() else { return resolved(.protocolError) }
            guard case .pairingRequest(let req)? = env.body else { return resolved(.protocolError) }
            let commit = req.nonceCommit
            guard commit.count == nonceLen else {
                try? writeResponseReject(transport, .protocolIncompatible)
                return resolved(.protocolError)
            }

            // Trust: pinned+different DER is identity-changed; pinned+matching DER is a re-pair; unknown pairs.
            if trustStore.evaluate(deviceID: peerDeviceID, presentedDER: peerLeafDER) == .changed {
                try? writeResponseReject(transport, .identityChanged)
                return resolved(.identityChanged)
            }

            // Counted only once a PairingRequest arrives: a phone that still has our pin after we
            // forgot it reconnects on its own, and that must not use up its owner's attempts.
            if let rateLimiter, !rateLimiter.allow(peerDeviceID) {
                try? writeResponseReject(transport, .rateLimited)
                return resolved(.rateLimited)
            }

            // Token validation + (optional) SAS fallback.
            let presentedToken = req.pairingToken
            let hasToken = !presentedToken.isEmpty
            let qrPath: Bool
            if let tokenPolicy {
                if hasToken {
                    // A QR is displayed and this dial carries a token → QR auto-pin path; the token
                    // must be valid (single-use + unexpired) or we fail closed.
                    guard tokenPolicy.consume(presentedToken) else {
                        try? writeResponseReject(transport, .invalidToken)
                        return resolved(.invalidToken)
                    }
                    qrPath = true
                } else if allowSasFallback {
                    // A QR is displayed but this dial carries no token (add-by-address): the human
                    // still compares the SAS, so serve the SAS path rather than rejecting.
                    qrPath = false
                } else {
                    // Strict/interop: a token was required and none was presented.
                    try? writeResponseReject(transport, .invalidToken)
                    return resolved(.invalidToken)
                }
            } else {
                if hasToken {
                    // No QR displayed, so a token cannot be validated → reject rather than silently ignore.
                    try? writeResponseReject(transport, .invalidToken)
                    return resolved(.invalidToken)
                }
                qrPath = false
            }

            // Step 2: reveal nonce_r.
            let nonceR = randomNonce()
            var resp = CompotePairingResponse()
            resp.outcome = .accept
            resp.pairingNonce = nonceR
            try write(transport) { $0.pairingResponse = resp }

            // Step 3: read the initiator's reveal and verify the commitment BEFORE deriving/pinning.
            guard let e3 = try transport.readFrame() else { return resolved(.protocolError) }
            guard case .pairingConfirm(let ic)? = e3.body else { return resolved(.protocolError) }
            let nonceI = ic.nonceReveal
            guard nonceI.count == nonceLen, Sas.commit(nonceI) == commit else {
                try? writeConfirmReject(transport, .protocolIncompatible)
                return resolved(.commitFailed)
            }
            guard ic.outcome == .accept else { return resolved(.rejectedByPeer) }

            let sas = try Sas.derive(certI: peerDER, nonceI: nonceI, certR: localCertDER, nonceR: nonceR)

            let finish: @Sendable (Bool) -> PairingResult = { accept in
                do {
                    // Step 4: responder's final decision.
                    var confirm = CompotePairingConfirm()
                    confirm.outcome = accept ? .accept : .reject
                    if !accept { confirm.rejectReason = .userRejected }
                    try write(transport) { $0.pairingConfirm = confirm }
                    if accept {
                        try trustStore.pin(deviceID: peerDeviceID, certificateDER: peerLeafDER)
                        return .pinned
                    }
                    return .rejectedLocally
                } catch {
                    return .protocolError
                }
            }

            return qrPath ? resolved(finish(true)) : PendingPairing(sasCode: sas, result: nil, finish: finish)
        } catch {
            return resolved(.protocolError)
        }
    }

    // MARK: - helpers

    /// Cryptographically-strong random bytes (default nonce source).
    public static func randomBytes(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        var d = Data(count: n)
        for i in 0..<n { d[i] = UInt8.random(in: 0...255, using: &g) }
        return d
    }

    private static func resolved(_ result: PairingResult) -> PendingPairing {
        PendingPairing(sasCode: nil, result: result, finish: nil)
    }

    private static func mapReject(_ reason: CompotePairingRejectReason) -> PairingResult {
        switch reason {
        case .identityChanged: return .identityChanged
        case .invalidToken: return .invalidToken
        case .rateLimited: return .rateLimited
        case .timeout: return .timeout
        case .userRejected: return .rejectedByPeer
        case .protocolIncompatible: return .protocolError
        default: return .rejectedByPeer
        }
    }

    private static func write(_ transport: FrameTransport, _ configure: (inout CompoteEnvelope) -> Void) throws {
        var env = CompoteEnvelope()
        env.protocolVersion = 1
        configure(&env)
        try transport.writeFrame(env)
    }

    private static func writeResponseReject(_ transport: FrameTransport, _ reason: CompotePairingRejectReason) throws {
        try write(transport) {
            var resp = CompotePairingResponse()
            resp.outcome = .reject
            resp.rejectReason = reason
            $0.pairingResponse = resp
        }
    }

    private static func writeConfirmReject(_ transport: FrameTransport, _ reason: CompotePairingRejectReason) throws {
        try write(transport) {
            var confirm = CompotePairingConfirm()
            confirm.outcome = .reject
            confirm.rejectReason = reason
            $0.pairingConfirm = confirm
        }
    }
}
