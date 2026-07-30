import Foundation

/// The persisted "remembered device" record — the display-only facts needed to show a previously
/// paired peer *immediately* on relaunch, before any reconnect completes. NEVER a trust input: the
/// pin (leaf cert + `device_id`) lives in the `TrustStore`; this only carries what the Connected
/// screen renders (name / maker+model / negotiated capabilities). Cleared on Forget.
struct RememberedDevice: Codable, Equatable, Sendable {
    /// Stable pinning key (`Identity.device_id`) — matched against the `TrustStore` pin on reconnect.
    var deviceID: String
    var name: String
    var manufacturer: String
    var model: String
    /// Negotiated capability ids (drives the "What <phone> shares" summary before reconnect).
    var capabilities: [String]
}

/// Persists the single most-recently paired device so relaunch can skip onboarding and show it
/// straight away. Deliberately a narrow protocol so tests can substitute an in-memory store.
protocol RememberedDeviceStoring: AnyObject, Sendable {
    func load() -> RememberedDevice?
    func save(_ device: RememberedDevice)
    func clear()
}

/// The launch decision, as a *pure* function of what was persisted — the macOS analogue of Android's
/// `screenForResult`. Testable in isolation (no listener, no network): a remembered, non-empty
/// device id resumes to the Connected/Reconnecting screen; anything else runs onboarding.
enum LaunchRoute: Equatable {
    /// First run / no pinned device → run the M1→M3 onboarding flow.
    case onboarding
    /// A device was paired in a prior run → skip onboarding, show it, and auto-reconnect.
    case resume(RememberedDevice)

    static func decide(remembered: RememberedDevice?) -> LaunchRoute {
        guard let remembered, !remembered.deviceID.isEmpty else { return .onboarding }
        return .resume(remembered)
    }
}

/// File-backed remembered-device store: a single `remembered.json` under Application Support/Compote,
/// alongside the `trust/` pin directory. Fails soft (returns nil / silently no-ops) so a read-only or
/// missing container never crashes launch — the worst case is re-running onboarding.
final class FileRememberedDeviceStore: RememberedDeviceStoring, @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()

    init(url: URL) {
        self.url = url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
    }

    /// The default location: Application Support/Compote/remembered.json.
    static func makeDefault() -> RememberedDeviceStoring {
        let fm = FileManager.default
        if let base = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true) {
            let url = base.appendingPathComponent("Compote/remembered.json", isDirectory: false)
            return FileRememberedDeviceStore(url: url)
        }
        return InMemoryRememberedDeviceStore()
    }

    func load() -> RememberedDevice? {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(RememberedDevice.self, from: data)
    }

    func save(_ device: RememberedDevice) {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? JSONEncoder().encode(device) else { return }
        try? data.write(to: url, options: .atomic)
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url)
    }
}

/// In-memory remembered-device store for tests / the offscreen snapshot path.
final class InMemoryRememberedDeviceStore: RememberedDeviceStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: RememberedDevice?

    init(_ initial: RememberedDevice? = nil) { self.stored = initial }

    func load() -> RememberedDevice? { lock.lock(); defer { lock.unlock() }; return stored }
    func save(_ device: RememberedDevice) { lock.lock(); stored = device; lock.unlock() }
    func clear() { lock.lock(); stored = nil; lock.unlock() }
}
