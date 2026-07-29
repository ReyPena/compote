import Foundation
import Crypto

/// Errors from SAS derivation (PROTOCOL.md §5.3).
public enum SasError: Error, Equatable, Sendable {
    /// A revealed nonce was not exactly `Sas.nonceLen` bytes.
    case wrongNonceLength(Int)
    /// `cert_i` and `cert_r` were byte-identical (collision / attack).
    case identicalCerts
}

/// Short Authentication String derivation (PROTOCOL.md §5.3) and the commit-then-reveal
/// commitment (§5.1). Byte-exact and language-agnostic so the Swift and Kotlin stacks derive the
/// identical grouped 6-digit code; the shared known-answer vectors live in
/// `proto/fixtures/pairing-kat.json`.
public enum Sas {
    /// Exact length of a raw pairing nonce (`PAIRING_NONCE_LEN`).
    public static let nonceLen = 32

    private static let label = Array("compote-sas-v1".utf8) // 14 ASCII bytes, no NUL

    /// The commitment to a nonce: `SHA-256(nonce)` (exactly 32 bytes).
    public static func commit(_ nonce: Data) -> Data {
        Data(SHA256.hash(data: nonce))
    }

    /// Derives the grouped 6-digit SAS ("NNN NNN") from both leaf cert DERs and both nonces.
    /// `certI`/`nonceI` and `certR`/`nonceR` are the initiator's and responder's (cert, nonce)
    /// pairs exactly as observed on this TLS connection; the nonce travels with its owner's cert.
    public static func derive(certI: Data, nonceI: Data, certR: Data, nonceR: Data) throws -> String {
        guard nonceI.count == nonceLen else { throw SasError.wrongNonceLength(nonceI.count) }
        guard nonceR.count == nonceLen else { throw SasError.wrongNonceLength(nonceR.count) }
        let order = compareUnsigned(certI, certR)
        guard order != 0 else { throw SasError.identicalCerts }

        let certLo: Data, nonceLo: Data, certHi: Data, nonceHi: Data
        if order < 0 {
            certLo = certI; nonceLo = nonceI; certHi = certR; nonceHi = nonceR
        } else {
            certLo = certR; nonceLo = nonceR; certHi = certI; nonceHi = nonceI
        }

        var pre = Data()
        pre.append(contentsOf: label)
        appendLengthPrefixed(&pre, certLo)
        appendLengthPrefixed(&pre, nonceLo)
        appendLengthPrefixed(&pre, certHi)
        appendLengthPrefixed(&pre, nonceHi)

        let digest = Array(SHA256.hash(data: pre))
        let x = (UInt32(digest[0]) << 24)
            | (UInt32(digest[1]) << 16)
            | (UInt32(digest[2]) << 8)
            | UInt32(digest[3])
        let code = Int(x % 1_000_000)
        let s = String(format: "%06d", code)
        let mid = s.index(s.startIndex, offsetBy: 3)
        return "\(s[s.startIndex..<mid]) \(s[mid...])"
    }

    /// `LP(b) = uint32_be(len(b)) || b`.
    private static func appendLengthPrefixed(_ out: inout Data, _ b: Data) {
        let len = UInt32(b.count)
        out.append(UInt8((len >> 24) & 0xFF))
        out.append(UInt8((len >> 16) & 0xFF))
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        out.append(b)
    }

    /// Unsigned byte-string lexicographic compare; a prefix sorts before the longer string.
    /// (`Data`'s element type is `UInt8`, so per-byte compares are already unsigned.)
    private static func compareUnsigned(_ a: Data, _ b: Data) -> Int {
        let n = min(a.count, b.count)
        let ab = Array(a), bb = Array(b)
        for i in 0..<n {
            let d = Int(ab[i]) - Int(bb[i])
            if d != 0 { return d }
        }
        return a.count - b.count
    }
}
