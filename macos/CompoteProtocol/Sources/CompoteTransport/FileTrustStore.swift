import Foundation
import Crypto

/// File-backed TOFU store. Each pin is a `<sha256(deviceID)>.der`; `index.tsv` maps hash -> deviceID.
public final class FileTrustStore: TrustStore, @unchecked Sendable {
    private let dir: URL
    private let lock = NSLock()
    private var pins: [String: [UInt8]] = [:]      // deviceID -> DER
    private var hashes: [String: String] = [:]     // hash -> deviceID

    public init(directory: URL) throws {
        self.dir = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let indexURL = directory.appendingPathComponent("index.tsv")
        guard let text = try? String(contentsOf: indexURL, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]); let deviceID = String(parts[1])
            let derURL = directory.appendingPathComponent("\(hash).der")
            // skip corrupt/unreadable entries rather than crashing
            guard let data = try? Data(contentsOf: derURL) else { continue }
            pins[deviceID] = [UInt8](data)
            hashes[hash] = deviceID
        }
    }

    private func hash(_ deviceID: String) -> String {
        SHA256.hash(data: Data(deviceID.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func rewriteIndex() throws {
        let text = hashes.map { "\($0.key)\t\($0.value)" }.joined(separator: "\n")
        try text.write(to: dir.appendingPathComponent("index.tsv"), atomically: true, encoding: .utf8)
    }

    public func pin(deviceID: String, certificateDER: [UInt8]) throws {
        // Scalars, not Characters: "\r\n" is a single Character that equals neither "\r" nor "\n".
        if deviceID.isEmpty || deviceID.unicodeScalars.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" }) {
            throw TrustStoreError.invalidDeviceID
        }
        lock.lock(); defer { lock.unlock() }
        let h = hash(deviceID)
        // P2-11: atomic write (temp file + rename) so a crash mid-write can't leave a truncated/corrupt
        // `.der` that would be skipped on reload → a forced re-pair. The prior pin stays intact until
        // the new bytes are fully durable.
        let derURL = dir.appendingPathComponent("\(h).der")
        try Data(certificateDER).write(to: derURL, options: .atomic)
        if hashes[h] == nil {
            hashes[h] = deviceID
            do {
                try rewriteIndex()
            } catch {
                // A pin missing from the index is gone after a restart, so do not report it as saved.
                hashes.removeValue(forKey: h)
                try? FileManager.default.removeItem(at: derURL)
                throw error
            }
        }
        pins[deviceID] = certificateDER
    }

    public func pinned(deviceID: String) -> [UInt8]? {
        lock.lock(); defer { lock.unlock() }
        return pins[deviceID]
    }

    public func evaluate(deviceID: String, presentedDER: [UInt8]) -> Trust {
        lock.lock(); defer { lock.unlock() }
        guard let known = pins[deviceID] else { return .unknown }
        return known == presentedDER ? .trusted : .changed
    }

    public func unpin(deviceID: String) {
        lock.lock(); defer { lock.unlock() }
        let h = hash(deviceID)
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("\(h).der"))
        pins.removeValue(forKey: deviceID)
        hashes.removeValue(forKey: h)
        try? rewriteIndex()   // the `.der` is gone, so a stale index line is skipped on load
    }
}
