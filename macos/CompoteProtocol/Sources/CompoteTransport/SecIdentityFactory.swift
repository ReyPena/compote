import Foundation
import Crypto
import Security
import SwiftASN1

public enum SecIdentityError: Error, CustomStringConvertible {
    case secKeyCreateFailed(String)
    case secCertificateCreateFailed
    case keychainCreateFailed(OSStatus)
    case keyImportFailed(OSStatus)
    case certImportFailed(OSStatus)
    case identityCreateFailed(OSStatus)

    public var description: String {
        switch self {
        case .secKeyCreateFailed(let msg):
            return "SecKeyCreateWithData failed: \(msg)"
        case .secCertificateCreateFailed:
            return "SecCertificateCreateWithData returned nil (invalid DER?)"
        case .keychainCreateFailed(let s):
            return "SecKeychainCreate failed: \(secErr(s))"
        case .keyImportFailed(let s):
            return "SecItemAdd(key) failed: \(secErr(s))"
        case .certImportFailed(let s):
            return "SecItemAdd(cert) failed: \(secErr(s))"
        case .identityCreateFailed(let s):
            return "SecIdentityCreateWithCertificate failed: \(secErr(s))"
        }
    }
}

private func secErr(_ status: OSStatus) -> String {
    let msg = SecCopyErrorMessageString(status, nil) as String? ?? "unknown"
    return "OSStatus \(status) (\(msg))"
}

/// Builds a `SecIdentity` (cert + matching private key) from a `DeviceIdentity`.
///
/// **Approach used: B — transient file-based keychain identity.**
///
/// Why not Approach A (PKCS#12 -> SecPKCS12Import): swift-certificates exposes no PKCS#12 writer,
/// and macOS provides no public API to export a separately-generated SecKey + SecCertificate to an
/// in-memory PKCS#12 without first placing them in a keychain, so there is no clean p12 path here.
///
/// Why a dedicated temp keychain rather than the default keychain: on modern macOS an unsigned /
/// ad-hoc-signed binary (like a `swift test` runner) that calls `SecItemAdd` against the default
/// data-protection OR default file-based keychain fails with `errSecMissingEntitlement (-34018)`
/// because it lacks the `keychain-access-groups` entitlement. Creating our own file-based
/// `SecKeychain` sidesteps the entitlement requirement entirely.
///
/// Flow: create a throwaway file-based keychain with a random password -> import the P-256 private
/// key (X9.63 form) and the cert DER into it -> `SecIdentityCreateWithCertificate` scoped to that
/// keychain -> delete the keychain (which removes the file and every item in it). No persistent
/// keychain state leaks. The returned `SecIdentity` remains valid for the connection lifetime.
public enum SecIdentityFactory {
    // Temp keychains kept alive for the process lifetime, deleted (file + all items) at exit.
    private static let registryLock = NSLock()
    private static var keychains: [SecKeychain] = []
    private static var atexitInstalled = false

    // CARRIED-FORWARD FIX (SecIdentity reuse): cache the built SecIdentity per DeviceIdentity so
    // repeated calls for the *same* identity (e.g. every `TlsEndpoint.listen`/`connect` for a
    // long-lived device identity) do not each write a fresh temp keychain — and a fresh on-disk
    // copy of the P-256 private key — to $TMPDIR. Keyed by deviceID with the cert DER as a
    // freshness check, so a genuinely different identity reusing a deviceID string still gets its
    // own build rather than silently reusing a stale entry. Guarded by its own lock (`cacheLock`,
    // distinct from `registryLock`) because building on a cache miss calls `registerForCleanup`,
    // which takes `registryLock` — sharing one lock across both would deadlock (NSLock is not
    // reentrant).
    private static let cacheLock = NSLock()
    private static var identityCache: [String: (der: [UInt8], identity: SecIdentity)] = [:]

    private static func registerForCleanup(_ keychain: SecKeychain) {
        registryLock.lock(); defer { registryLock.unlock() }
        keychains.append(keychain)
        if !atexitInstalled {
            atexitInstalled = true
            atexit { SecIdentityFactory.cleanupAll() }
        }
    }

    /// Deletes every temp keychain created this process (file + contained key/cert items).
    static func cleanupAll() {
        registryLock.lock(); defer { registryLock.unlock() }
        for keychain in keychains { SecKeychainDelete(keychain) }
        keychains.removeAll()
    }

    /// Best-effort removal of stale `compote-*.keychain` files left behind in $TMPDIR by a
    /// *previous* process instance that never reached its `atexit` handler (crash, SIGKILL, a
    /// `swift test` runner that got torn down mid-run, etc. — `atexit` is not crash-safe). Runs
    /// once per process, before this process ever creates its own temp keychain (see
    /// `startupSweepOnce`), so it can only ever remove leftovers, never a file this process just
    /// created for itself.
    ///
    /// Deliberately `internal` (not `private`) so it is directly testable via `@testable import`
    /// without depending on the lazy once-per-process timing of `startupSweepOnce`.
    ///
    /// NOTE: if another live process instance is *also* using $TMPDIR concurrently and happens to
    /// be mid-way through creating one of these files, this sweep could race it. This mirrors the
    /// accepted risk already inherent in using $TMPDIR for transient keychains; the sweep only
    /// ever targets the `compote-*.keychain*` naming convention this factory itself uses.
    static func sweepStaleTempKeychains() {
        let fm = FileManager.default
        let tmp = NSTemporaryDirectory()
        guard let entries = try? fm.contentsOfDirectory(atPath: tmp) else { return }
        for name in entries where name.hasPrefix("compote-") && name.contains(".keychain") {
            let path = (tmp as NSString).appendingPathComponent(name)
            try? fm.removeItem(atPath: path) // best-effort: never throw, never block identity creation
        }
    }

    private static let startupSweepOnce: Void = { sweepStaleTempKeychains() }()

    public static func makeSecIdentity(from identity: DeviceIdentity) throws -> SecIdentity {
        _ = startupSweepOnce // best-effort stale-keychain sweep, exactly once per process

        let der = identity.certificateDER

        cacheLock.lock()
        if let cached = identityCache[identity.deviceID], cached.der == der {
            cacheLock.unlock()
            return cached.identity
        }
        cacheLock.unlock()

        let built = try buildSecIdentity(from: identity, der: der)

        cacheLock.lock()
        identityCache[identity.deviceID] = (der, built)
        cacheLock.unlock()

        return built
    }

    /// Builds a fresh `SecIdentity` (cert + matching private key) for `identity`. Only reached on
    /// a cache miss in `makeSecIdentity` — every other caller must go through the cache.
    private static func buildSecIdentity(from identity: DeviceIdentity, der: [UInt8]) throws -> SecIdentity {
        // 1. SecCertificate from the exact on-wire DER.
        guard let cert = SecCertificateCreateWithData(nil, Data(der) as CFData) else {
            throw SecIdentityError.secCertificateCreateFailed
        }

        // 2. Create a throwaway file-based keychain (avoids the -34018 entitlement requirement).
        let keychainPath = NSTemporaryDirectory() + "compote-\(UUID().uuidString).keychain"
        let password = Array(UUID().uuidString.utf8)
        var keychain: SecKeychain?
        let kcStatus = SecKeychainCreate(keychainPath, UInt32(password.count), password, false, nil, &keychain)
        guard kcStatus == errSecSuccess, let tempKeychain = keychain else {
            throw SecIdentityError.keychainCreateFailed(kcStatus)
        }
        // NOTE: the keychain must outlive the SecIdentity (the private key lives in it and is used
        // for signing during the TLS handshake), so it cannot be deleted eagerly here. It is
        // registered for deletion at process exit (see `registerForCleanup`), which reliably runs
        // after all connections that use the identity have finished. No persistent keychain state
        // survives the process.
        registerForCleanup(tempKeychain)

        // 3. Import the private key into the temp keychain via SecItemImport.
        //    SecItemAdd(kSecValueRef:) for a SecKeyCreateWithData key rejects a file keychain with
        //    errSecParam, and SecItemImport rejects swift-crypto's PKCS#8 PEM ("BEGIN PRIVATE KEY")
        //    with errSecUnknownFormat. SecItemImport DOES accept the traditional OpenSSL SEC1 form
        //    ("BEGIN EC PRIVATE KEY"), so we re-encode the key as SEC1 DER and PEM-wrap it.
        let sec1DER = try Self.sec1PrivateKeyDER(from: identity.privateKey)
        let keyPEM = Data(Self.pem(sec1DER, label: "EC PRIVATE KEY").utf8)
        var keyFormat: SecExternalFormat = .formatOpenSSL
        var keyItemType: SecExternalItemType = .itemTypePrivateKey
        var keyParams = SecItemImportExportKeyParameters()
        let keyStatus = SecItemImport(keyPEM as CFData, "key.pem" as CFString,
                                      &keyFormat, &keyItemType, [],
                                      &keyParams, tempKeychain, nil)
        guard keyStatus == errSecSuccess || keyStatus == errSecDuplicateItem else {
            throw SecIdentityError.keyImportFailed(keyStatus)
        }

        // 4. Import the certificate (X.509 DER) into the temp keychain.
        var certFormat: SecExternalFormat = .formatX509Cert
        var certItemType: SecExternalItemType = .itemTypeCertificate
        var certParams = SecItemImportExportKeyParameters()
        let certStatus = SecItemImport(Data(der) as CFData, "cert.der" as CFString,
                                       &certFormat, &certItemType, [],
                                       &certParams, tempKeychain, nil)
        guard certStatus == errSecSuccess || certStatus == errSecDuplicateItem else {
            throw SecIdentityError.certImportFailed(certStatus)
        }

        // 5. Materialise the identity binding cert -> matching key, scoped to the temp keychain.
        var identityRef: SecIdentity?
        let idStatus = SecIdentityCreateWithCertificate(tempKeychain, cert, &identityRef)
        guard idStatus == errSecSuccess, let result = identityRef else {
            throw SecIdentityError.identityCreateFailed(idStatus)
        }
        return result
    }

    /// Encodes a P-256 private key as SEC1 `ECPrivateKey` DER (the traditional OpenSSL form that
    /// `SecItemImport` accepts). swift-crypto only offers PKCS#8, which SecItemImport rejects.
    ///
    ///     ECPrivateKey ::= SEQUENCE {
    ///       version        INTEGER { ecPrivkeyVer1(1) },
    ///       privateKey     OCTET STRING,           -- the 32-byte scalar
    ///       parameters [0] ECParameters,           -- namedCurve OID (P-256)
    ///       publicKey  [1] BIT STRING              -- 04 || X || Y
    ///     }
    static func sec1PrivateKeyDER(from key: P256.Signing.PrivateKey) throws -> [UInt8] {
        let scalar = [UInt8](key.rawRepresentation)                    // 32 bytes
        let publicPoint = [UInt8](key.publicKey.x963Representation)    // 65 bytes (04||X||Y)
        let p256Curve: ASN1ObjectIdentifier = "1.2.840.10045.3.1.7"

        var serializer = DER.Serializer()
        try serializer.appendConstructedNode(identifier: .sequence) { coder in
            try coder.serialize(1)                                     // version = 1
            try coder.serialize(ASN1OctetString(contentBytes: scalar[...]))
            try coder.serialize(p256Curve, explicitlyTaggedWithTagNumber: 0, tagClass: .contextSpecific)
            let bitString = ASN1BitString(bytes: publicPoint[...])
            try coder.serialize(bitString, explicitlyTaggedWithTagNumber: 1, tagClass: .contextSpecific)
        }
        return serializer.serializedBytes
    }

    /// Wraps DER bytes in a PEM block with the given label and 64-char base64 lines.
    static func pem(_ der: [UInt8], label: String) -> String {
        let b64 = Data(der).base64EncodedString()
        var lines: [String] = []
        var i = b64.startIndex
        while i < b64.endIndex {
            let end = b64.index(i, offsetBy: 64, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[i..<end]))
            i = end
        }
        return "-----BEGIN \(label)-----\n" + lines.joined(separator: "\n") + "\n-----END \(label)-----\n"
    }
}
