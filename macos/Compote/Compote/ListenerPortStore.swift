import Foundation

/// Persists the TCP port the Mac's mutual-TLS `NWListener` binds, so it is STABLE across launches.
///
/// Why this exists (architect H3 / P-level): the listener used to bind an ephemeral port (`0`/`.any`)
/// picked fresh each launch and advertised ONLY over mDNS. On an mDNS-blocked Wi-Fi network the phone
/// can't rediscover the new port, so the `host:port` it stored at pairing / for the direct-dial
/// reconnect goes stale the moment the Mac restarts and reconnect becomes impossible. Persisting the
/// chosen port and reusing it next launch keeps that stored address valid.
///
/// Backed by a single `listener-port.json` under Application Support/Compote, alongside
/// `identity.json` / `remembered.json` / the `trust/` pin directory. Fails soft (returns nil / silently
/// no-ops) so a read-only or missing container never crashes launch — the worst case is a fresh
/// ephemeral port (the pre-fix behavior) plus a re-pair.
protocol ListenerPortStoring: AnyObject, Sendable {
    /// The persisted port, or nil on first launch / unreadable store.
    func load() -> UInt16?
    /// Persists `port` as the port to reuse next launch.
    func save(_ port: UInt16)
}

/// File-backed listener-port store: `listener-port.json` under Application Support/Compote.
final class FileListenerPortStore: ListenerPortStoring, @unchecked Sendable {
    /// The on-disk shape (a versioned object rather than a bare integer, so the record can grow).
    private struct Record: Codable { var port: UInt16 }

    private let url: URL
    private let lock = NSLock()

    init(url: URL) {
        self.url = url
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
    }

    /// The default location: Application Support/Compote/listener-port.json (falls back to an
    /// in-memory store if the container is unavailable, matching the identity/remembered stores).
    static func makeDefault() -> ListenerPortStoring {
        let fm = FileManager.default
        if let base = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                  appropriateFor: nil, create: true) {
            let url = base.appendingPathComponent("Compote/listener-port.json", isDirectory: false)
            return FileListenerPortStore(url: url)
        }
        return InMemoryListenerPortStore()
    }

    func load() -> UInt16? {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.port != 0 else { return nil }
        return record.port
    }

    func save(_ port: UInt16) {
        guard port != 0 else { return }   // never persist the ephemeral sentinel
        lock.lock(); defer { lock.unlock() }
        guard let data = try? JSONEncoder().encode(Record(port: port)) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

/// In-memory listener-port store for tests / the offscreen snapshot path.
final class InMemoryListenerPortStore: ListenerPortStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: UInt16?

    init(_ initial: UInt16? = nil) { self.stored = initial }

    func load() -> UInt16? { lock.lock(); defer { lock.unlock() }; return stored }
    func save(_ port: UInt16) {
        guard port != 0 else { return }
        lock.lock(); stored = port; lock.unlock()
    }
}
