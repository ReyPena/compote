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
enum IdentityStore {
    /// Backend actually used by the most recent `loadOrCreate()` (diagnostic; drives the selftest
    /// log). Written only on the single-threaded launch/selftest path, so `nonisolated(unsafe)` is
    /// safe here.
    nonisolated(unsafe) static private(set) var lastBackend: String = "none"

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
        // Keychain unavailable (e.g. -34018 under ad-hoc signing): persist to the sandbox container.
        do {
            let url = fileURL()
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            lastBackend = "file"
        } catch {
            lastBackend = "none"
        }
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
