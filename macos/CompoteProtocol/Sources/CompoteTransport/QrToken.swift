import Foundation
import Crypto

/// Errors from QR pairing-URI parsing/building (PROTOCOL.md §5.2).
public enum QrTokenError: Error, Equatable, Sendable {
    case notACompoteURI
    case malformedQuery(String)
    case missingField(String)
    case unsupportedVersion(Int)
    case malformedEndpoint(String)
    case wrongTokenLength(Int)
    case malformedToken
}

/// The QR pairing URI (PROTOCOL.md §5.2):
///
/// `compote://pair?v=1&ep=<host>:<port>&id=<device_id>&fp=<cert_fingerprint>&tk=<token_b64url>`
///
/// The displaying device builds it; the scanning device parses it, dials `ep`, and — after mutual
/// TLS — verifies the presented leaf cert DER against `fp`.
public struct QrToken: Equatable, Sendable {
    public static let version = 1
    public static let tokenLen = 16
    private static let schemePrefix = "compote://pair?"

    public let version: Int
    public let host: String
    public let port: Int
    public let deviceID: String
    public let fingerprint: String
    public let token: Data

    public init(version: Int, host: String, port: Int, deviceID: String, fingerprint: String, token: Data) {
        self.version = version
        self.host = host
        self.port = port
        self.deviceID = deviceID
        self.fingerprint = fingerprint
        self.token = token
    }

    /// Lowercase hex `SHA-256(leaf cert DER)`, exactly 64 chars.
    public static func fingerprint(_ certDER: Data) -> String {
        SHA256.hash(data: certDER).map { String(format: "%02x", $0) }.joined()
    }

    /// Constant-time compare of `SHA-256(presentedDER)` (lowercase hex) against `fp`.
    public static func verifyPresentedCert(_ presentedDER: Data, _ fp: String) -> Bool {
        let computed = Array(fingerprint(presentedDER).utf8)
        let expected = Array(fp.lowercased().utf8)
        guard computed.count == expected.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<computed.count { diff |= computed[i] ^ expected[i] }
        return diff == 0
    }

    /// Builds the canonical pairing URI. `token` MUST be exactly `tokenLen` bytes.
    public static func build(host: String, port: Int, deviceID: String, certDER: Data, token: Data) throws -> String {
        guard token.count == tokenLen else { throw QrTokenError.wrongTokenLength(token.count) }
        let ep = host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
        let tk = base64urlEncode(token)
        return schemePrefix
            + "v=\(version)"
            + "&ep=\(percentEncode(ep))"
            + "&id=\(percentEncode(deviceID))"
            + "&fp=\(fingerprint(certDER))"
            + "&tk=\(tk)"
    }

    /// Parses a canonical pairing URI, reversing `build`.
    public static func parse(_ uri: String) throws -> QrToken {
        guard uri.hasPrefix(schemePrefix) else { throw QrTokenError.notACompoteURI }
        let query = String(uri.dropFirst(schemePrefix.count))
        var params: [String: String] = [:]
        for segment in query.split(separator: "&", omittingEmptySubsequences: false) {
            let seg = String(segment)
            guard let eq = seg.firstIndex(of: "=") else { throw QrTokenError.malformedQuery(seg) }
            let key = String(seg[seg.startIndex..<eq])
            let value = String(seg[seg.index(after: eq)...])
            params[key] = try percentDecode(value)
        }
        guard let vStr = params["v"], let v = Int(vStr) else { throw QrTokenError.missingField("v") }
        guard v == version else { throw QrTokenError.unsupportedVersion(v) }
        guard let ep = params["ep"] else { throw QrTokenError.missingField("ep") }
        let (host, port) = try parseEndpoint(ep)
        guard let deviceID = params["id"] else { throw QrTokenError.missingField("id") }
        guard let fp = params["fp"] else { throw QrTokenError.missingField("fp") }
        guard let tkStr = params["tk"] else { throw QrTokenError.missingField("tk") }
        guard let token = base64urlDecode(tkStr) else { throw QrTokenError.malformedToken }
        return QrToken(version: v, host: host, port: port, deviceID: deviceID, fingerprint: fp, token: token)
    }

    private static func parseEndpoint(_ ep: String) throws -> (String, Int) {
        if ep.hasPrefix("[") {
            guard let close = ep.firstIndex(of: "]") else { throw QrTokenError.malformedEndpoint(ep) }
            let afterClose = ep.index(after: close)
            guard afterClose < ep.endIndex, ep[afterClose] == ":" else { throw QrTokenError.malformedEndpoint(ep) }
            let host = String(ep[ep.index(after: ep.startIndex)..<close])
            guard let port = Int(ep[ep.index(after: afterClose)...]) else { throw QrTokenError.malformedEndpoint(ep) }
            return (host, port)
        }
        guard let colon = ep.lastIndex(of: ":") else { throw QrTokenError.malformedEndpoint(ep) }
        let host = String(ep[ep.startIndex..<colon])
        guard !host.isEmpty, let port = Int(ep[ep.index(after: colon)...]) else {
            throw QrTokenError.malformedEndpoint(ep)
        }
        return (host, port)
    }

    // RFC 3986 unreserved set.
    private static let unreserved = Set(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~".utf8
    )

    private static func percentEncode(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            if unreserved.contains(b) {
                out.append(Character(UnicodeScalar(b)))
            } else {
                out.append("%")
                out.append(String(format: "%02X", b))
            }
        }
        return out
    }

    private static func percentDecode(_ s: String) throws -> String {
        var bytes = [UInt8]()
        let chars = Array(s.utf8)
        var i = 0
        while i < chars.count {
            if chars[i] == UInt8(ascii: "%") {
                guard i + 2 < chars.count,
                      let hi = hexValue(chars[i + 1]), let lo = hexValue(chars[i + 2]) else {
                    throw QrTokenError.malformedQuery(s)
                }
                bytes.append(hi << 4 | lo)
                i += 3
            } else {
                bytes.append(chars[i])
                i += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func hexValue(_ c: UInt8) -> UInt8? {
        switch c {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return c - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return c - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return c - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    private static func base64urlEncode(_ data: Data) -> String {
        var s = data.base64EncodedString()
        s = s.replacingOccurrences(of: "+", with: "-")
        s = s.replacingOccurrences(of: "/", with: "_")
        while s.hasSuffix("=") { s.removeLast() }
        return s
    }

    private static func base64urlDecode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+")
        t = t.replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t.append("=") }
        return Data(base64Encoded: t)
    }
}

/// A single-use, TTL-bounded QR token validator (`QR_TOKEN_TTL`). Constructed by the displaying
/// side when it renders a QR; consumed once by the matching `PairingRequest`.
public final class QrTokenPolicy: TokenPolicy, @unchecked Sendable {
    private let token: Data
    private let expiresAt: Date
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var used = false

    public init(token: Data, expiresAt: Date, now: @escaping @Sendable () -> Date = { Date() }) {
        self.token = token
        self.expiresAt = expiresAt
        self.now = now
    }

    public func consume(_ presented: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if used || now() > expiresAt { return false }
        // Constant-time compare.
        guard presented.count == token.count else { return false }
        let p = Array(presented), t = Array(token)
        var diff: UInt8 = 0
        for i in 0..<p.count { diff |= p[i] ^ t[i] }
        if diff != 0 { return false }
        used = true
        return true
    }
}

/// A thread-safe registry of currently-valid one-time QR tokens, as a single `TokenPolicy` the
/// responder can consult for the whole life of a listener. The show-code screen calls `register`
/// each time it renders a new QR (on entry, manual refresh, and TTL auto-refresh); an inbound
/// token-bearing `PairingRequest` is accepted iff it matches a registered token that is unexpired
/// and unused, and that token is then burned (single-use). Expired entries are swept lazily.
///
/// This exists (vs. the single-token `QrTokenPolicy`) because the Mac keeps listening across QR
/// refreshes and brief overlaps: a phone may scan a QR that was shown moments before the countdown
/// rolled it over, and both the old and new token can legitimately be live at once.
public final class QrTokenRegistry: TokenPolicy, @unchecked Sendable {
    private struct Entry { let token: Data; let expiresAt: Date }
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var entries: [Entry] = []

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Registers `token` as valid until `expiresAt` (single-use). Sweeps expired entries.
    public func register(_ token: Data, expiresAt: Date) {
        lock.lock(); defer { lock.unlock() }
        let t = now()
        entries.removeAll { $0.expiresAt <= t }
        entries.append(Entry(token: token, expiresAt: expiresAt))
    }

    public func consume(_ presented: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let t = now()
        entries.removeAll { $0.expiresAt <= t }
        guard let idx = entries.firstIndex(where: { Self.constantTimeEqual($0.token, presented) }) else {
            return false
        }
        entries.remove(at: idx)   // burn on use
        return true
    }

    private static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        let x = Array(a), y = Array(b)
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}
