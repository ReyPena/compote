import Foundation
import Security
import CompoteTransport

/// Persists the Mac's OWN `DeviceIdentity` (P-256 key + self-signed cert + stable `deviceID`) so its
/// certificate DER is byte-identical across launches. Without this the app minted a fresh identity
/// every launch, so a paired phone saw a changed cert on every reconnect (`IDENTITY_CHANGED`) and
/// pinning never survived a restart.
///
/// Primary backend: the Keychain (a single generic-password item holding a small JSON blob of the
/// deviceID + raw private key + cert DER — the same material `SecIdentityFactory` rebuilds a
/// `SecIdentity` from for `TlsEndpoint.listen`). Because this app is sandboxed and typically only
/// ad-hoc-signed (no team), `SecItemAdd` can fail with `errSecMissingEntitlement (-34018)`; in that
/// case we fall back to a sandbox-container file (readable only by this app). Either way the
/// identity is stable across launches. `lastBackend` records which path was used (for the selftest).
///
/// SECURITY (M-P2-3): the container-file fallback stores the raw P-256 private key as base64 JSON with
/// only `.completeFileProtection` (largely inert on macOS without FileVault). This is acceptable ONLY
/// for ad-hoc/dev builds, where the keychain legitimately rejects the write with -34018. A
/// notarized / Developer-ID (team-signed) build MUST use the keychain, so we:
///   • refuse to write the plaintext fallback under a real signing identity (`allowsPlaintextFallback`)
///     — better to mint a fresh identity next launch than leak the long-lived pinning key to disk; and
///   • expose `isReleaseBlocking` / `usingInsecureFallback` so CI and the identity self-test treat a
///     team-signed build that landed on any non-keychain backend as a release blocker.
enum IdentityStore {
    /// Backend actually used by the most recent `loadOrCreate()` (diagnostic; drives the selftest
    /// log). Written only on the single-threaded launch/selftest path, so `nonisolated(unsafe)` is
    /// safe here.
    nonisolated(unsafe) static private(set) var lastBackend: String = "none"

    /// True when the identity landed on the insecure plaintext container file (the raw private key is
    /// on disk). Legitimate for ad-hoc/dev; a release blocker for a team-signed build.
    static var usingInsecureFallback: Bool { lastBackend == "file" }

    /// Whether writing the plaintext container-file fallback is permitted. Only for non-team-signed
    /// (ad-hoc/dev) builds; under a real signing identity the keychain is expected to work, so a
    /// keychain failure must NOT silently degrade to a plaintext key on disk. Pure ⇒ unit-testable.
    static func allowsPlaintextFallback(hasSigningTeam: Bool) -> Bool { !hasSigningTeam }

    /// Release-blocker signal for CI / the identity self-test: a team-signed build that ended up on any
    /// backend other than the keychain is misconfigured and must not ship. Pure ⇒ unit-testable.
    static func isReleaseBlocking(lastBackend: String, hasSigningTeam: Bool) -> Bool {
        hasSigningTeam && lastBackend != "keychain"
    }

    private static let keychainService = "com.compote.macos.identity"
    private static let keychainAccount = "device-identity"

    /// Serialized identity material (base64 so it survives JSON/plist round-trips).
    private struct Record: Codable {
        let deviceID: String
        let keyRaw: Data       // 32-byte P-256 scalar
        let certDER: Data      // exact self-signed cert DER
    }

    /// Loads the persisted identity, or generates + persists a fresh one on first launch.
    static func loadOrCreate() -> DeviceIdentity {
        if let record = loadRecord(), let restored = restore(record) {
            return restored
        }
        // First launch (or unreadable/rotated store): mint once and persist.
        let fresh = (try? DeviceIdentity.generate()) ?? { try! DeviceIdentity.generate() }()
        let record = Record(deviceID: fresh.deviceID,
                            keyRaw: fresh.privateKeyRaw,
                            certDER: Data(fresh.certificateDER))
        store(record)
        return fresh
    }

    // MARK: - Restore

    private static func restore(_ record: Record) -> DeviceIdentity? {
        try? DeviceIdentity.restore(deviceID: record.deviceID,
                                    privateKeyRaw: record.keyRaw,
                                    certificateDER: record.certDER)
    }

    // MARK: - Load (Keychain first, then container file)

    private static func loadRecord() -> Record? {
        if let data = keychainLoad(), let record = try? JSONDecoder().decode(Record.self, from: data) {
            lastBackend = "keychain"
            return record
        }
        if let data = try? Data(contentsOf: fileURL()),
           let record = try? JSONDecoder().decode(Record.self, from: data) {
            lastBackend = "file"
            return record
        }
        return nil
    }

    // MARK: - Store (try Keychain; fall back to container file)

    private static func store(_ record: Record) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        if keychainStore(data) {
            lastBackend = "keychain"
            return
        }
        // Keychain unavailable (e.g. -34018 under ad-hoc signing). SECURITY (M-P2-3): only persist the
        // plaintext container-file fallback for non-team-signed (ad-hoc/dev) builds. Under a real
        // signing identity the keychain is expected to work, so we refuse to leak the raw private key
        // to disk — the identity is simply re-minted next launch (and `isReleaseBlocking` flags it).
        guard allowsPlaintextFallback(hasSigningTeam: currentSigningTeam() != nil) else {
            NSLog("COMPOTE_IDENTITY SECURITY: keychain unavailable under a team-signed build; refusing "
                  + "plaintext fallback (identity not persisted). This build must not ship.")
            lastBackend = "none"
            return
        }
        do {
            let url = fileURL()
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            lastBackend = "file"
            NSLog("COMPOTE_IDENTITY SECURITY: identity persisted to the PLAINTEXT container file "
                  + "(keychain unavailable). Acceptable for ad-hoc/dev only; release builds must use the keychain.")
        } catch {
            lastBackend = "none"
        }
    }

    /// The running app's signing team identifier, or `nil` for an ad-hoc/unsigned build. Used to decide
    /// whether the plaintext fallback is permitted (team-signed ⇒ keychain is expected, so no fallback).
    private static func currentSigningTeam() -> String? {
        var codeRef: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &codeRef) == errSecSuccess, let code = codeRef else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess,
              let sc = staticCode else { return nil }
        var infoRef: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(sc, flags, &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any] else { return nil }
        let team = info[kSecCodeInfoTeamIdentifier as String] as? String
        return (team?.isEmpty == false) ? team : nil
    }

    // MARK: - Keychain primitives (data-protection keychain, this app's access group)

    private static func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    private static func keychainLoad() -> Data? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess else { return nil }
        return out as? Data
    }

    /// Adds (or replaces) the identity item. Returns `false` on any Keychain failure so the caller
    /// can fall back to the container file.
    private static func keychainStore(_ data: Data) -> Bool {
        SecItemDelete(baseQuery() as CFDictionary)   // idempotent replace
        var add = baseQuery()
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        return status == errSecSuccess
    }

    // MARK: - Container-file fallback

    private static func fileURL() -> URL {
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                 in: .userDomainMask, appropriateFor: nil, create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Compote/identity.json", isDirectory: false)
    }
}
